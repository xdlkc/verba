import AVFoundation
import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    let backend = BackendClient()

    // Backend-mirrored state
    @Published var engineReady = false
    @Published var dataDir = ""
    @Published var listening = false
    @Published var roomMicEnabled = false
    @Published var selectedRoomMicID: UInt32?
    @Published var liveSession: SessionDetail?
    @Published var draft: DraftSubtitle?
    @Published var loomStatus: LoomStatus?
    @Published var recentCalls: [LoomCallRecord] = []
    @Published var settings = AppSettings(
        loomUrl: "http://127.0.0.1:4319/v1",
        loomDataDir: "",
        translateModel: "",
        notesModel: "",
        sourceLang: "auto",
        targetLang: "zh-CN",
        notesLang: "Simplified Chinese",
        loomOnly: true,
        draftTranslate: true,
        liveFixEnabled: true,
        overlayMode: "auto",
        overlayHideAfter: 4.0,
        notesCapturable: false,
        exportEnabled: false,
        exportFolder: "",
        vocabulary: []
    )
    @Published var sessions: [SessionSummary] = []
    @Published var obsidianVaults: [ObsidianVault] = []

    // UI selection & status
    @Published var selectedSessionId: String?
    @Published var selectedSession: SessionDetail?
    @Published var notesLoading = false
    @Published var notesError: String?
    @Published var lastError: String?
    @Published var systemAudioDenied = false
    @Published var audioLevel: Float = 0
    @Published var importProgress: ImportProgress?

    // Overlay visibility & mode
    @Published var overlayVisible = false
    @Published var overlayLastSpeechAt = Date.distantPast
    @Published var notesOnTop = true

    // Synchronized audio playback
    @Published var playingSessionId: String?
    @Published var isPlaying = false
    @Published var playbackTime: Double = 0
    @Published var playbackDuration: Double = 0
    @Published var playbackRate: Float = 1.0

    // Audio & speech capture pipeline
    private let router = AudioRouter()
    private let systemTap = SystemAudioTap()
    private let roomMic = RoomMic()
    private var sysSpeech: OnDeviceSpeechStream?
    private var roomSpeech: OnDeviceSpeechStream?
    private var pieceSender: LivePieceSender?
    private var captureID: String?
    private var changingCapture = false
    private var tapRestart: Task<Void, Never>?
    private var roomStartOffset = 0.0

    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?

    private var bootStarted = false

    // Window callbacks wired by VerbaApp
    var onOpenNotesWindow: (() -> Void)?
    var onOpenMainWindow: (() -> Void)?
    var onOpenSettingsWindow: (() -> Void)?
    var onOverlayUpdated: (() -> Void)?
    var onToggleOverlayManual: (() -> Void)?
    var onEditOverlay: (() -> Void)?

    func bootstrap() {
        guard !bootStarted else { return }
        bootStarted = true
        systemAudioDenied = SystemAudioPermission.status() == .denied
        Task { [self] in
            let ok = await backend.ensureRunning()
            engineReady = ok
            guard ok else {
                lastError = "无法启动本地 Verba 引擎（verba-engine）"
                return
            }
            backend.startSSE { [weak self] ev in
                self?.handleServerEvent(ev)
            }
            await refreshState()
            if let vaults = try? await backend.obsidianVaults() {
                obsidianVaults = vaults
            }
            _ = await checkLoom()
        }
    }

    func shutdown() {
        stopPlayback()
        if listening {
            Task { await stopListening() }
        }
        backend.shutdownOwnedEngine()
    }

    func refreshState() async {
        do {
            let state = try await backend.getState()
            dataDir = state.dataDir
            listening = state.listening
            liveSession = state.liveSession
            if captureID == nil { draft = state.draft }
            loomStatus = state.loom
            recentCalls = state.recentCalls
            settings = state.settings
            sessions = state.sessions
            if selectedSessionId == nil {
                selectedSessionId = state.liveSessionId ?? state.sessions.first?.id
            }
            if let sid = selectedSessionId {
                await selectSession(sid)
            }
            onOverlayUpdated?()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handleServerEvent(_ ev: ServerEvent) {
        switch ev {
        case .stateChanged:
            Task { await refreshState() }
        case .loomStatus(let status):
            loomStatus = status
        case .settingsUpdated(let updated):
            settings = updated
            onOverlayUpdated?()
        case .draftUpdated(let d):
            if captureID != nil {
                if let d, let current = draft, current.utteranceId == d.utteranceId,
                   current.voice == d.voice, current.srcLang == d.srcLang, current.src.hasPrefix(d.src), let translation = d.dst {
                    draft?.dst = translation
                }
            } else {
                draft = d
            }
            onOverlayUpdated?()
        case .lineUpdated(let sid, let line, let summary):
            if let summary, let idx = sessions.firstIndex(where: { $0.id == sid }) { sessions[idx] = summary }
            if liveSession?.id == sid {
                markSpeechActivity()
                if let idx = liveSession?.lines.firstIndex(where: { $0.id == line.id }) {
                    liveSession?.lines[idx] = line
                } else {
                    liveSession?.lines.append(line)
                }
            }
            if selectedSession?.id == sid {
                if let idx = selectedSession?.lines.firstIndex(where: { $0.id == line.id }) {
                    selectedSession?.lines[idx] = line
                } else {
                    selectedSession?.lines.append(line)
                }
            }
            onOverlayUpdated?()
        case .notesUpdated(let sid, let notes):
            if liveSession?.id == sid { liveSession?.notes = notes }
            if selectedSession?.id == sid { selectedSession?.notes = notes }
        case .sessionUpdated(let sid, let s):
            if liveSession?.id == sid { liveSession = s }
            if selectedSession?.id == sid { selectedSession = s }
            if let idx = sessions.firstIndex(where: { $0.id == sid }) {
                sessions[idx] = SessionSummary(
                    id: s.id,
                    title: s.title,
                    displayTitle: s.displayTitle,
                    startedAt: s.startedAt,
                    endedAt: s.endedAt,
                    durationSeconds: s.durationSeconds,
                    lineCount: s.lines.count,
                    hasAudio: s.hasAudio,
                    hasNotes: s.notes.map { !$0.isEmpty } ?? false,
                    importing: s.importing == true,
                    sourceFile: s.sourceFile,
                    room: s.room == true,
                    languagePair: sessions[idx].languagePair
                )
            }
            onOverlayUpdated?()
        case .sessionsChanged:
            Task {
                if let state = try? await backend.getState() {
                    sessions = state.sessions
                    liveSession = state.liveSession
                    listening = state.listening
                    if let sid = selectedSessionId, let refreshed = try? await backend.getSession(id: sid),
                       selectedSessionId == sid {
                        selectedSession = refreshed
                    } else if selectedSessionId == nil, let first = sessions.first?.id {
                        await selectSession(first)
                    }
                }
            }
        }
    }

    // MARK: - Live Listening

    func toggleListening() {
        Task {
            if listening {
                await stopListening()
            } else {
                await startListening()
            }
        }
    }

    func startListening() async {
        guard !changingCapture, !listening else { return }
        changingCapture = true
        defer { changingCapture = false }
        lastError = nil
        if !engineReady {
            engineReady = await backend.ensureRunning()
        }
        guard engineReady else {
            lastError = "本地引擎未就绪"
            return
        }

        let speechOK = await SpeechPermission.ensureAuthorized()
        guard speechOK else {
            lastError = "未授予语音识别权限，请在「系统设置 → 隐私与安全性 → 语音识别」中允许 Verba。"
            return
        }

        systemAudioDenied = SystemAudioPermission.status() == .denied
        if systemAudioDenied {
            lastError = "「仅系统音频录制」权限未开启，请点击「打开系统设置」授权后重启 Verba。"
            return
        }

        do {
            let started = try await backend.startListening(room: roomMicEnabled)
            listening = true
            liveSession = started.session
            selectedSessionId = started.session.id
            selectedSession = started.session
            let sid = started.session.id
            captureID = sid
            latestLocal.removeAll()
            pieceSender = LivePieceSender { [weak self] piece, final, cut in
                guard let self else { return }
                do {
                    let lines = try await backend.postPiece(piece, sessionId: sid, isFinal: final, cut: cut)
                    for line in lines {
                        // SSE can beat the HTTP response with a corrected or translated version.
                        if let current = liveSession?.lines.first(where: { $0.id == line.id }),
                           current.src == line.src || !line.src.hasPrefix(current.src) { continue }
                        handleServerEvent(.lineUpdated(sessionId: sid, line: line, summary: nil))
                    }
                } catch { lastError = error.localizedDescription }
                if final && draft?.utteranceId == piece.utteranceId { draft = nil; onOverlayUpdated?() }
            }
            let initialLang = settings.sourceLang

            router.beginSession(folder: URL(fileURLWithPath: started.audioFolder))
            let stream = OnDeviceSpeechStream(langCode: initialLang)
            sysSpeech = stream

            router.onLevel = { [weak self] lvl in
                Task { @MainActor [weak self] in
                    self?.audioLevel = lvl
                }
            }
            router.onSystemPCM = { [weak stream] pcm in
                stream?.append(pcm)
            }

            stream.start(
                onResult: { [weak self] seg in
                    Task { @MainActor [weak self] in
                        guard let self, self.captureID == started.session.id else { return }
                        self.handleRecognizedSegment(seg, speaker: "them", via: "system", voice: self.router.voice(for: seg.range) ?? 1)
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        self?.lastError = errMsg
                    }
                }
            )

            try startTap()
            if roomMicEnabled { setRoomMicEnabled(true) }

            if settings.overlayMode != "off" {
                overlayVisible = true
                overlayLastSpeechAt = Date()
            }
            onOverlayUpdated?()
        } catch {
            lastError = error.localizedDescription
            systemTap.stop()
            roomMic.stop()
            sysSpeech?.stop()
            roomSpeech?.stop()
            sysSpeech = nil
            roomSpeech = nil
            captureID = nil
            listening = false
            _ = try? await backend.stopListening(keepEmptyWithAudio: false, generateFinalNotes: false)
        }
    }

    private func startTap() throws {
        try systemTap.start(onBuffer: { [router] pcm, pan in router.pushSystem(pcm, pan: pan) },
                            onRateChange: { [weak self] in
            Task { @MainActor in self?.scheduleTapRestart() }
        })
    }

    private func scheduleTapRestart() {
        tapRestart?.cancel()
        tapRestart = Task {
            for delay in [150, 350, 800, 1600] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, captureID != nil else { return }
                do { try startTap(); return }
                catch { if delay == 1600 { lastError = error.localizedDescription } }
            }
        }
    }

    func setRoomMicEnabled(_ enabled: Bool) {
        roomMic.stop()
        router.setRoomSink(nil)
        for seg in roomSpeech?.stop() ?? [] {
            handleRecognizedSegment(seg, speaker: "me", via: "room", voice: nil)
        }
        roomSpeech = nil
        if let current = latestLocal["me"] { finishLocalDraft(current) }
        roomMicEnabled = enabled
        defer { onOverlayUpdated?() }
        guard enabled, let sid = captureID else { return }
        let stream = OnDeviceSpeechStream(langCode: settings.sourceLang)
        roomSpeech = stream
        roomStartOffset = liveSession.map { max(0, Date().timeIntervalSince($0.startedAt)) } ?? 0
        stream.start(onResult: { [weak self, weak stream] seg in
            Task { @MainActor in
                guard let self, let stream, self.captureID == sid, self.roomSpeech === stream else { return }
                self.handleRecognizedSegment(seg, speaker: "me", via: "room", voice: nil)
            }
        }, onError: { [weak self] message in Task { @MainActor in self?.lastError = message } })
        router.setRoomSink { [weak stream] in stream?.append($0) }
        do {
            try roomMic.start(deviceID: selectedRoomMicID) { [router] in router.pushRoom($0) }
        } catch {
            setRoomMicEnabled(false)
            lastError = error.localizedDescription
        }
    }

    func setRoomMicDevice(_ id: UInt32) {
        guard selectedRoomMicID != id else { return }
        selectedRoomMicID = id
        if roomMicEnabled && captureID != nil { setRoomMicEnabled(true) }
    }

    func stopListening() async {
        guard listening, !changingCapture else { return }
        changingCapture = true
        defer { changingCapture = false }
        listening = false

        systemTap.stop()
        roomMic.stop()
        for seg in sysSpeech?.stop() ?? [] {
            handleRecognizedSegment(seg, speaker: "them", via: "system", voice: router.voice(for: seg.range) ?? 1)
        }
        for seg in roomSpeech?.stop() ?? [] {
            handleRecognizedSegment(seg, speaker: "me", via: "room", voice: nil)
        }
        sysSpeech = nil
        roomSpeech = nil
        audioLevel = 0

        tapRestart?.cancel()
        router.setRoomSink(nil)
        for piece in Array(latestLocal.values) { finishLocalDraft(piece) }
        captureID = nil
        await pieceSender?.drain()
        pieceSender = nil
        let activeId = liveSession?.id
        let hadAudio = await router.finishSession()
        if let activeId, hadAudio {
            _ = try? await backend.setHasAudio(id: activeId, hasAudio: true)
        } else if let activeId, sessionAudioURL(id: activeId)?.pathExtension == "caf" {
            lastError = "录音合成失败。已保留原始音轨，请查看会议文件夹。"
        }

        do {
            let res = try await backend.stopListening(keepEmptyWithAudio: true, generateFinalNotes: true)
            liveSession = nil
            draft = nil
            if let ended = res.session {
                selectedSessionId = ended.id
                selectedSession = ended
            }
            if settings.overlayMode != "always" {
                overlayVisible = false
            }
            onOverlayUpdated?()
            await refreshState()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private var latestLocal: [String: DraftSubtitle] = [:]

    private func handleRecognizedSegment(_ seg: RecognizedSegment, speaker: String, via: String, voice: Int?) {
        guard captureID != nil else { return }
        let prev = latestLocal[speaker]
        let utterance = prev?.utteranceId ?? UUID().uuidString
        let dst = draft.flatMap { current in
            current.utteranceId == utterance && current.voice == voice && current.srcLang == seg.lang && seg.text.hasPrefix(current.src) ? current.dst : nil
        }
        let piece = DraftSubtitle(utteranceId: utterance, speaker: speaker, src: seg.text, dst: dst,
                                  srcLang: seg.lang, dstLang: settings.targetLang,
                                  t: prev?.t ?? (seg.range.lowerBound + (speaker == "me" ? roomStartOffset : 0)),
                                  voice: voice, via: via)
        markSpeechActivity()
        draft = piece
        latestLocal[speaker] = piece
        onOverlayUpdated?()
        if seg.isFinal {
            finishLocalDraft(piece, cut: seg.cut)
        } else {
            pieceSender?.submit(piece, final: false)
        }
    }

    private func finishLocalDraft(_ piece: DraftSubtitle, cut: Bool = false) {
        guard latestLocal.removeValue(forKey: piece.speaker) != nil else { return }
        pieceSender?.submit(piece, final: true, cut: cut)
    }

    private func markSpeechActivity() {
        overlayLastSpeechAt = Date()
        if settings.overlayMode != "off" {
            overlayVisible = true
        }
    }

    func toggleOverlayManually() {
        if let onToggleOverlayManual {
            onToggleOverlayManual()
        } else {
            overlayVisible.toggle()
            onOverlayUpdated?()
        }
    }

    // MARK: - Sessions, Notes, Fixes, Settings & Loom

    @discardableResult
    func selectSession(_ id: String) async -> SessionDetail? {
        selectedSessionId = id
        do {
            let s = try await backend.getSession(id: id)
            guard selectedSessionId == id else { return nil }
            selectedSession = s
            return s
        } catch {
            guard selectedSessionId == id else { return nil }
            selectedSessionId = selectedSession?.id
            lastError = error.localizedDescription
            return nil
        }
    }

    func renameSession(id: String, title: String) async {
        if let s = try? await backend.renameSession(id: id, title: title) {
            if selectedSession?.id == id { selectedSession = s }
            await refreshState()
        }
    }

    func deleteSession(id: String) async {
        do {
            try await backend.deleteSession(id: id)
        } catch {
            lastError = "删除失败，请重试。\(error.localizedDescription)"
            return
        }
        if playingSessionId == id { stopPlayback() }
        if selectedSessionId == id {
            selectedSessionId = nil
            selectedSession = nil
        }
        await refreshState()
    }

    func generateNotes(sessionId: String, fresh: Bool, isFinal: Bool? = nil) async {
        guard !notesLoading else { return }
        notesLoading = true
        notesError = nil
        defer { notesLoading = false }
        do {
            let notes = try await backend.generateNotes(sessionId: sessionId, fresh: fresh, isFinal: isFinal)
            if liveSession?.id == sessionId { liveSession?.notes = notes }
            if selectedSession?.id == sessionId { selectedSession?.notes = notes }
        } catch {
            notesError = error.localizedDescription
        }
    }

    func acceptAsk(sessionId: String, lineId: String, from: String, to: String) async {
        try? await backend.fixLineAction(sessionId: sessionId, lineId: lineId, action: "accept", from: from, to: to)
    }

    func rejectAsk(sessionId: String, lineId: String, from: String, to: String) async {
        try? await backend.fixLineAction(sessionId: sessionId, lineId: lineId, action: "reject", from: from, to: to)
    }

    func editLineText(sessionId: String, lineId: String, editedText: String, applyAll: Bool) async {
        try? await backend.editLineText(sessionId: sessionId, lineId: lineId, editedText: editedText, applyAll: applyAll)
    }

    func retranslateSession(id: String) async {
        try? await backend.retranslateSession(id: id)
    }

    @discardableResult
    func checkLoom() async -> LoomStatus? {
        do {
            let res = try await backend.checkLoom(loomUrl: settings.loomUrl, loomDataDir: settings.loomDataDir)
            loomStatus = res.status
            recentCalls = res.recentCalls
            return res.status
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func testLoom() async -> LoomTestResponse {
        do {
            return try await backend.testLoom()
        } catch {
            return LoomTestResponse(ok: false, translation: nil, model: nil, latencyMs: nil, error: error.localizedDescription)
        }
    }

    func updateSettings(_ patch: [String: Any]) async {
        do {
            settings = try await backend.saveSettings(patch)
            onOverlayUpdated?()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func importVocab(text: String) async -> Int {
        do {
            let res = try await backend.importVocab(text: text)
            settings = res.settings
            return res.imported
        } catch {
            lastError = error.localizedDescription
            return 0
        }
    }

    func syncExportFolder() async throws -> ExportIndex {
        try await backend.syncExport(folder: settings.exportFolder)
    }

    // MARK: - File Import

    func pickAndImportFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .mp3, .wav, .aiff]
        panel.message = "选择本地音频或视频文件，Verba 将通过本地 Apple 语音识别与 Loom 生成双语文字记录和会议纪要"
        if panel.runModal() == .OK, let url = panel.url {
            importMediaURL(url)
        }
    }

    func importMediaURL(_ url: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let imported = try await FileImporter.importMedia(
                    url: url,
                    sourceLang: settings.sourceLang,
                    backend: backend,
                    onProgress: { [weak self] prog in
                        self?.importProgress = prog
                    }
                )
                if let imported {
                    await refreshState()
                    await selectSession(imported.id)
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if importProgress?.error == nil {
                    importProgress = nil
                }
            } catch {
                importProgress = ImportProgress(
                    sessionId: nil,
                    fileName: url.lastPathComponent,
                    fraction: 0,
                    status: "导入失败",
                    error: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Synced Audio Playback

    func sessionAudioURL(id: String) -> URL? {
        guard !dataDir.isEmpty else { return nil }
        let base = URL(fileURLWithPath: dataDir).appendingPathComponent("Sessions/\(id)")
        return AudioFileWriter.playbackURL(in: base)
    }

    func playOrSeek(sessionId: String, at seconds: Double? = nil) {
        guard let url = sessionAudioURL(id: sessionId) else { return }
        if playingSessionId != sessionId || player == nil {
            stopPlayback()
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.delegate = self
                p.enableRate = true
                p.rate = playbackRate
                p.prepareToPlay()
                player = p
                playingSessionId = sessionId
                playbackDuration = p.duration
            } catch {
                lastError = "无法播放音频：\(error.localizedDescription)"
                return
            }
        }
        guard let p = player else { return }
        if let s = seconds {
            p.currentTime = max(0, min(s, p.duration))
            playbackTime = p.currentTime
        }
        p.rate = playbackRate
        guard p.play() else {
            stopPlayback()
            lastError = "无法开始播放录音。请检查文件和音频输出设备。"
            return
        }
        isPlaying = true
        startPlaybackTimer()
    }

    func togglePlayPause(sessionId: String) {
        if playingSessionId == sessionId, let p = player {
            if p.isPlaying {
                p.pause()
                isPlaying = false
                playbackTimer?.invalidate()
            } else {
                playOrSeek(sessionId: sessionId)
            }
        } else {
            playOrSeek(sessionId: sessionId, at: 0)
        }
    }

    func seekAudio(to seconds: Double) {
        guard let p = player else { return }
        p.currentTime = max(0, min(seconds, p.duration))
        playbackTime = p.currentTime
    }

    func cyclePlaybackRate() {
        let rates: [Float] = [1.0, 1.25, 1.5, 2.0]
        let idx = rates.firstIndex(of: playbackRate) ?? 0
        playbackRate = rates[(idx + 1) % rates.count]
        player?.rate = playbackRate
    }

    func stopPlayback() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        player?.stop()
        player = nil
        isPlaying = false
        playingSessionId = nil
        playbackTime = 0
        playbackDuration = 0
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.playbackTime = p.currentTime
                self.playbackDuration = p.duration
                if !p.isPlaying {
                    self.isPlaying = false
                    self.playbackTimer?.invalidate()
                }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopPlayback()
            if !flag { self.lastError = "录音播放中断。请检查音频文件。" }
        }
    }

    // MARK: - Formatting Helpers

    static func formatClock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
