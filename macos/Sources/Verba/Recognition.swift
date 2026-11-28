import AVFoundation
import CoreMedia
import Foundation
import Speech

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let name: String
    let localeIdentifier: String

    var id: String { code }
}

enum Languages {
    static let all: [LanguageOption] = [
        LanguageOption(code: "auto", name: "自动识别", localeIdentifier: "en-US"),
        LanguageOption(code: "en", name: "英语", localeIdentifier: "en-US"),
        LanguageOption(code: "zh-CN", name: "中文（简体）", localeIdentifier: "zh-CN"),
        LanguageOption(code: "zh-TW", name: "中文（繁體）", localeIdentifier: "zh-TW"),
        LanguageOption(code: "ja", name: "日语", localeIdentifier: "ja-JP"),
        LanguageOption(code: "ko", name: "韩语", localeIdentifier: "ko-KR"),
        LanguageOption(code: "es", name: "西班牙语", localeIdentifier: "es-ES"),
        LanguageOption(code: "fr", name: "法语", localeIdentifier: "fr-FR"),
        LanguageOption(code: "de", name: "德语", localeIdentifier: "de-DE"),
        LanguageOption(code: "pt", name: "葡萄牙语", localeIdentifier: "pt-PT"),
    ]

    static let targets: [LanguageOption] = all.filter { $0.code != "auto" }

    static let notesLanguages: [(value: String, label: String)] = [
        ("Simplified Chinese", "简体中文"),
        ("Traditional Chinese", "繁體中文"),
        ("English", "English"),
        ("Japanese", "日本語"),
        ("Korean", "한국어"),
    ]

    static func locale(for code: String) -> Locale {
        if let match = all.first(where: { $0.code == code }) {
            return Locale(identifier: match.localeIdentifier)
        }
        return Locale(identifier: code == "auto" ? "en-US" : code)
    }

    static func displayName(for code: String) -> String {
        all.first(where: { $0.code == code })?.name ?? code
    }
}

struct RecognizedSegment {
    let text: String
    let isFinal: Bool
    let lang: String
    let cut: Bool
    let range: Range<Double>
}

enum SpeechPermission {
    static var usesSpeechAnalyzer: Bool {
        if #available(macOS 26, *) {
            return SpeechTranscriber.isAvailable
        }
        return false
    }

    static func ensureAuthorized() async -> Bool {
        // macOS 26 SpeechTranscriber / SpeechAnalyzer does not require legacy Siri/Dictation TCC or Settings
        if usesSpeechAnalyzer { return true }
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { return true }
        if current == .denied || current == .restricted { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    static func isDictationBlockedError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "kLSRErrorDomain" && ns.code == 201
    }
}

// MARK: - Unified On-Device Speech Stream (macOS 26 SpeechAnalyzer + Legacy Fallback)

protocol LocaleSpeechStream: AnyObject {
    var ready: Bool { get }
    func append(_ buffer: AVAudioPCMBuffer)
    func stop()
}

extension OnDeviceSpeechStream {
    /// Offline chunk transcription helper used by FileImporter (supports macOS 26 without Siri/Dictation)
    static func transcribeBuffers(_ buffers: [AVAudioPCMBuffer], langCode: String) async throws -> String {
        let resolved = langCode
        if #available(macOS 26, *), SpeechTranscriber.isAvailable {
            return try await transcribeModern(buffers: buffers, langCode: resolved)
        }
        return try await transcribeLegacy(buffers: buffers, langCode: resolved)
    }

    @available(macOS 26, *)
    private static func transcribeModern(buffers: [AVAudioPCMBuffer], langCode: String) async throws -> String {
        let locale = Languages.locale(for: langCode)
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        if await AssetInventory.status(forModules: [transcriber]) != .installed {
            if let req = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await req.downloadAndInstall()
            }
        }
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: targetFormat)

        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        let collector = Task { () -> String in
            var parts: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let s = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { parts.append(s) }
            }
            return parts.joined(separator: " ")
        }
        try await analyzer.start(inputSequence: stream)

        var converter: AVAudioConverter?
        for buf in buffers {
            if let converted = convertBuffer(buf, to: targetFormat, converter: &converter) {
                input.yield(AnalyzerInput(buffer: converted))
            }
        }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collector.value
    }

    private static func transcribeLegacy(buffers: [AVAudioPCMBuffer], langCode: String) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: Languages.locale(for: langCode)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw FileImportError.recognizerUnavailable(langCode)
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = false
        req.addsPunctuation = true
        req.requiresOnDeviceRecognition = true
        for b in buffers { req.append(b) }
        req.endAudio()

        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            recognizer.recognitionTask(with: req) { result, error in
                if resumed { return }
                if let result, result.isFinal {
                    resumed = true
                    cont.resume(returning: result.bestTranscription.formattedString)
                } else if let error {
                    resumed = true
                    let nsErr = error as NSError
                    if nsErr.domain == "kAFAssistantErrorDomain" || nsErr.code == 1110 {
                        cont.resume(returning: "")
                    } else {
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }
}

private func convertBuffer(
    _ input: AVAudioPCMBuffer,
    to format: AVAudioFormat,
    converter: inout AVAudioConverter?
) -> AVAudioPCMBuffer? {
    if input.format == format { return input }
    if converter == nil || converter!.inputFormat != input.format || converter!.outputFormat != format {
        converter = AVAudioConverter(from: input.format, to: format)
    }
    guard let conv = converter else { return nil }
    let ratio = format.sampleRate / max(input.format.sampleRate, 1)
    let cap = max(AVAudioFrameCount(Double(input.frameLength) * ratio) + 64, 64)
    guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return nil }
    var fed = false
    var err: NSError?
    let status = conv.convert(to: out, error: &err) { _, st in
        if fed { st.pointee = .noDataNow; return nil }
        fed = true
        st.pointee = .haveData
        return input
    }
    if status == .error || err != nil || out.frameLength == 0 { return nil }
    return out
}

/// Startup can include a model download. Keep a short prefix in RAM and spill
/// subsequent 16 kHz mono samples to an anonymous local file until the decoder opens.
final class SpeechPreroll {
    private var prefix: [AVAudioPCMBuffer] = []
    private var frames = 0
    private var spill: UnsafeMutablePointer<FILE>?
    private var format: AVAudioFormat?
    private let limit: Int

    init(memoryFrames: Int = 240_000) { limit = memoryFrames }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        format = buffer.format
        if frames + Int(buffer.frameLength) <= limit && spill == nil {
            // AudioRouter owns these converted buffers and never reuses their storage.
            prefix.append(buffer)
        } else {
            if spill == nil { spill = tmpfile() }
            guard let spill, let ch = buffer.floatChannelData?[0],
                  fwrite(ch, MemoryLayout<Float>.size, Int(buffer.frameLength), spill) == Int(buffer.frameLength)
            else { throw CocoaError(.fileWriteUnknown) }
        }
        frames += Int(buffer.frameLength)
    }

    func drain(_ feed: (AVAudioPCMBuffer) -> Void) throws {
        defer { clear() }
        for buffer in prefix { feed(buffer) }
        guard let spill, let format else { return }
        guard fseek(spill, 0, SEEK_SET) == 0 else { throw CocoaError(.fileReadUnknown) }
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
                  let ch = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadUnknown) }
            let n = fread(ch, MemoryLayout<Float>.size, 4096, spill)
            if n == 0 {
                if ferror(spill) != 0 { throw CocoaError(.fileReadUnknown) }
                return
            }
            buffer.frameLength = AVAudioFrameCount(n)
            feed(buffer)
        }
    }

    func clear() {
        prefix.removeAll()
        frames = 0
        if let spill { fclose(spill); self.spill = nil }
    }

    deinit { clear() }
}

// MARK: - macOS 26 SpeechAnalyzer Implementation

@available(macOS 26, *)
private final class ModernAnalyzerStream: LocaleSpeechStream {
    private let lock = NSLock()
    private var langCode: String
    private var generation = 0
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var readerTask: Task<Void, Never>?
    private var cutTask: Task<Void, Never>?
    private let preroll = SpeechPreroll()
    var ready: Bool { lock.withLock { () -> Bool in input != nil } }
    private var fedSeconds: Double = 0
    private var lastCutThrough: Double = 0
    private var lastResultEnd: Double = 0
    private var lastVolatile = ""
    private var lastVolatileAt = Date.distantPast
    private var lastCutDraft = ""
    private var lastCutAt = Date.distantPast
    private var cutting = false
    private var stopped = false

    private let onResult: (RecognizedSegment) -> Void
    private let onError: (String) -> Void

    init(
        langCode: String,
        onResult: @escaping (RecognizedSegment) -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.langCode = langCode
        self.onResult = onResult
        self.onError = onError
    }

    func start() {
        let gen = lock.withLock { () -> Int in
            stopped = false
            generation += 1
            return generation
        }
        let targetLang = lock.withLock { () -> String in langCode }
        Task { [weak self] in
            await self?.openSession(
                generation: gen,
                langCode: targetLang
            )
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { () -> Void in
            guard !stopped else { return }
            guard let fmt = targetFormat, let cont = input else {
                do { try preroll.append(buffer) }
                catch {
                    stopped = true
                    onError(error.localizedDescription)
                }
                return
            }
            if let converted = convertBuffer(buffer, to: fmt, converter: &converter) {
                fedSeconds += Double(converted.frameLength) / fmt.sampleRate
                cont.yield(AnalyzerInput(buffer: converted))
            }
        }
    }

    func stop() {
        lock.withLock { () -> Void in
            stopped = true
            generation += 1
            preroll.clear()
        }
        Task { await teardownCurrent() }
    }

    private func teardownCurrent() async {
        let (curAnalyzer, curInput, curReader, curCut) = lock.withLock { () -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?, Task<Void, Never>?) in
            let a = analyzer
            let i = input
            let r = readerTask
            let c = cutTask
            analyzer = nil
            input = nil
            readerTask = nil
            cutTask = nil
            targetFormat = nil
            converter = nil
            preroll.clear()
            lastVolatile = ""
            lastCutDraft = ""
            return (a, i, r, c)
        }
        curCut?.cancel()
        curInput?.finish()
        if let curAnalyzer {
            await curAnalyzer.cancelAndFinishNow()
        }
        _ = await curReader?.value
    }

    private func openSession(
        generation gen: Int,
        langCode: String
    ) async {
        do {
            let locale = Languages.locale(for: langCode)
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange]
            )
            let assetStatus = await AssetInventory.status(forModules: [transcriber])
            if assetStatus != .installed {
                if let req = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await req.downloadAndInstall()
                }
            }
            let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
                ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!

            let stillValid = lock.withLock { () -> Bool in !stopped && gen == generation }
            guard stillValid else { return }

            let newAnalyzer = SpeechAnalyzer(modules: [transcriber])
            try await newAnalyzer.prepareToAnalyze(in: fmt)

            let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
            try await newAnalyzer.start(inputSequence: stream)

            let installed = try lock.withLock { () throws -> Bool in
                guard !stopped && gen == generation else { return false }
                analyzer = newAnalyzer
                input = cont
                targetFormat = fmt
                converter = nil
                fedSeconds = 0
                lastCutThrough = 0
                lastResultEnd = 0
                lastVolatile = ""
                lastCutDraft = ""
                lastCutAt = .distantPast
                cutting = false

                try preroll.drain { buf in
                    if let converted = convertBuffer(buf, to: fmt, converter: &converter) {
                        fedSeconds += Double(converted.frameLength) / fmt.sampleRate
                        cont.yield(AnalyzerInput(buffer: converted))
                    }
                }
                return true
            }
            guard installed else {
                cont.finish()
                await newAnalyzer.cancelAndFinishNow()
                return
            }

            let reader = Task { [weak self] in
                do {
                    for try await r in transcriber.results {
                        guard let self else { break }
                        let valid = self.lock.withLock { () -> Bool in !self.stopped && gen == self.generation }
                        if !valid { break }
                        let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let endSec = CMTimeGetSeconds(r.range.end)
                        let startSec = r.range.start.seconds
                        guard startSec.isFinite, endSec.isFinite, endSec >= startSec else { continue }
                        self.lock.withLock { () -> Void in
                            if r.isFinal {
                                self.lastVolatile = ""
                                self.lastCutDraft = ""
                                if endSec.isFinite {
                                    self.lastCutThrough = max(self.lastCutThrough, endSec)
                                    self.lastResultEnd = max(self.lastResultEnd, endSec)
                                }
                            } else {
                                if text != self.lastVolatile {
                                    self.lastVolatileAt = Date()
                                }
                                self.lastVolatile = text
                                if endSec.isFinite {
                                    self.lastResultEnd = max(self.lastResultEnd, endSec)
                                }
                            }
                        }
                        self.onResult(RecognizedSegment(
                            text: text,
                            isFinal: r.isFinal,
                            lang: langCode,
                            cut: false,
                            range: max(0, startSec)..<max(0, endSec)
                        ))
                    }
                } catch {
                    guard let self else { return }
                    let valid = self.lock.withLock { () -> Bool in !self.stopped && gen == self.generation }
                    if valid {
                        self.onError("语音识别异常：\(error.localizedDescription)")
                    }
                }
            }

            // Conservative emergency valve only for very long run-on drafts; let SpeechTranscriber finalize normal pauses naturally.
            let cutter = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self else { break }
                    let cutPoint: Double? = self.lock.withLock { () -> Double? in
                        guard !self.stopped && gen == self.generation && !self.cutting else { return nil }
                        let draft = self.lastVolatile
                        guard !draft.isEmpty,
                              draft != self.lastCutDraft,
                              Date().timeIntervalSince(self.lastCutAt) >= 4.0 else { return nil }
                        let age = Date().timeIntervalSince(self.lastVolatileAt)
                        let hasCJK = draft.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                        let size = hasCJK ? draft.count : draft.split(separator: " ").count
                        guard size >= (hasCJK ? 55 : 36),
                              age >= 1.5,
                              self.lastResultEnd > self.lastCutThrough + 3.0 else { return nil }
                        self.cutting = true
                        self.lastCutDraft = draft
                        self.lastCutAt = Date()
                        return self.lastResultEnd
                    }
                    if let through = cutPoint {
                        try? await newAnalyzer.finalize(through: CMTime(seconds: through, preferredTimescale: 1000))
                        self.lock.withLock { () -> Void in
                            self.lastCutThrough = max(self.lastCutThrough, through)
                            self.cutting = false
                        }
                    }
                }
            }

            lock.withLock { () -> Void in
                if stopped { reader.cancel(); cutter.cancel() }
                else { readerTask = reader; cutTask = cutter }
            }
        } catch {
            let valid = lock.withLock { () -> Bool in !stopped && gen == generation }
            if valid {
                onError("无法启动设备端语音模型（\(langCode)）：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Legacy macOS 14.4–15 SFSpeechRecognizer Fallback

private final class LegacySpeechStream: LocaleSpeechStream {
    var ready: Bool { true }
    private let queue = DispatchQueue(label: "com.verba.speechstream.legacy")
    private var langCode: String
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var fedSeconds: Double = 0
    private var sessionOffset: Double = 0
    private var lastRange = 0.0..<0.0
    private var sessionGeneration = 0
    private var sessionStartedAt = Date()
    private var lastTranscript = ""
    private var committedPrefix = ""
    private var running = false
    private var rotating = false
    private var onResult: ((RecognizedSegment) -> Void)?
    private var onError: ((String) -> Void)?

    init(langCode: String) {
        self.langCode = langCode
    }

    func start(onResult: @escaping (RecognizedSegment) -> Void, onError: @escaping (String) -> Void) {
        queue.sync { () -> Void in
            self.onResult = onResult
            self.onError = onError
            self.running = true
            self.openSessionLocked()
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if !self.rotating && Date().timeIntervalSince(self.sessionStartedAt) >= 50 {
                self.rotateSessionLocked()
            }
            self.fedSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
            self.request?.append(buffer)
        }
    }

    func stop() {
        queue.sync { () -> Void in
            self.running = false
            self.flushFinalLocked(cut: true)
            self.teardownLocked()
            self.onResult = nil
            self.onError = nil
        }
    }

    private func teardownLocked() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        recognizer = nil
        lastTranscript = ""
        committedPrefix = ""
    }

    private func flushFinalLocked(cut: Bool) {
        let trimmed = remainingTailLocked()
        if !trimmed.isEmpty {
            onResult?(RecognizedSegment(text: trimmed, isFinal: true, lang: langCode, cut: cut, range: lastRange))
        }
        lastTranscript = ""
        committedPrefix = ""
    }

    private func remainingTailLocked() -> String {
        let raw = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if !committedPrefix.isEmpty, raw.hasPrefix(committedPrefix) {
            return String(raw.dropFirst(committedPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    private func rotateSessionLocked() {
        rotating = true
        flushFinalLocked(cut: false)
        openSessionLocked()
        rotating = false
    }

    private func openSessionLocked() {
        sessionGeneration += 1
        let generation = sessionGeneration
        sessionOffset = fedSeconds
        teardownLocked()
        let locale = Languages.locale(for: langCode)
        let rec = SFSpeechRecognizer(locale: locale)
        guard let rec, rec.isAvailable, rec.supportsOnDeviceRecognition else {
            onError?(FileImportError.recognizerUnavailable(langCode).localizedDescription)
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.requiresOnDeviceRecognition = true

        recognizer = rec
        request = req
        sessionStartedAt = Date()
        let genLanguage = langCode

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            self.queue.async {
                guard self.running && self.sessionGeneration == generation else { return }
                if let result {
                    let formatted = result.bestTranscription.formattedString
                    let segments = result.bestTranscription.segments
                    let start = segments.first?.timestamp ?? 0
                    let end = segments.last.map { $0.timestamp + $0.duration } ?? start
                    self.lastRange = (self.sessionOffset + start)..<(self.sessionOffset + max(start, end))
                    self.lastTranscript = formatted
                    let delta = self.remainingTailLocked()
                    if !delta.isEmpty {
                        self.onResult?(RecognizedSegment(
                            text: delta,
                            isFinal: result.isFinal,
                            lang: genLanguage,
                            cut: false, range: self.lastRange
                        ))
                        if result.isFinal {
                            self.committedPrefix = formatted
                        }
                    }
                    if result.isFinal {
                        self.openSessionLocked()
                    }
                } else if let error {
                    if SpeechPermission.isDictationBlockedError(error) {
                        self.running = false
                        self.onError?("旧版语音识别需要在「系统设置 → 键盘」中打开听写或 Siri。")
                        return
                    }
                    self.flushFinalLocked(cut: true)
                    self.openSessionLocked()
                }
            }
        }
    }
}

enum LanguageProbe {
    static var candidates: [String] {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? ["zh-CN", "en"] : ["en", "zh-CN"]
    }

    private static let functionWords: Set<String> = [
        "a", "an", "the", "we", "are", "and", "but", "for", "have", "has", "i", "in", "is", "it", "of",
        "on", "our", "that", "this", "to", "with", "will", "would", "you", "your", "they", "can", "at"
    ]
    private static let connectors = ["我们", "今天", "因为", "如果", "然后", "这个", "但是", "所以", "可以", "的", "了", "是", "在", "和", "要"]

    static func score(_ text: String, language: String) -> Double {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        let han = text.unicodeScalars.filter { (0x3400...0x9fff).contains($0.value) }.count
        if language.hasPrefix("zh") {
            guard han > 0 else { return -1 }
            let hits = connectors.filter { text.contains($0) }.count
            return min(1.2, Double(han) / 12) + min(3, Double(hits) * 0.8)
        }
        let latin = words.filter { $0.utf8.allSatisfy { (97...122).contains($0) } }
        guard !latin.isEmpty else { return -1 }
        let hits = Set(latin).intersection(functionWords).count
        let fragments = latin.filter { $0.count < 3 && !functionWords.contains($0) }.count
        return min(1.2, Double(Set(latin).count) / 6) + min(3, Double(hits) * 0.85)
            - Double(fragments) / Double(latin.count)
    }
}

/// Both local decoders hear the same startup samples. Commit only the winner's buffered results.
final class OnDeviceSpeechStream {
    private final class Candidate {
        let offset: Double
        var stream: LocaleSpeechStream?
        var finals: [RecognizedSegment] = []
        var draft: RecognizedSegment?
        var score: Double {
            let results = finals.suffix(2) + [draft].compactMap { $0 }
            return results.map { LanguageProbe.score($0.text, language: $0.lang) }.max() ?? -.infinity
        }
        init(offset: Double) { self.offset = offset }
    }

    private let queue = DispatchQueue(label: "com.verba.recognizer")
    private let code: String
    private let energy = VoiceActivity()
    private var candidates: [String: Candidate] = [:]
    private var locked: String?
    private var frames = 0
    private var lastVoice: Double?
    private var lastVoiceAt: Double?
    private var committedThrough = 0.0
    private var nextProbeAfter = 0.0
    private var replay: [AVAudioPCMBuffer] = []
    private var replayFrames = 0
    private var deadline: DispatchWorkItem?
    private var result: ((RecognizedSegment) -> Void)?
    private var error: ((String) -> Void)?

    typealias OpenLocale = (String, @escaping (RecognizedSegment) -> Void, @escaping (String) -> Void) -> LocaleSpeechStream
    private let openLocale: OpenLocale

    init(langCode: String, openLocale: @escaping OpenLocale = OnDeviceSpeechStream.startLocale) {
        code = langCode
        self.openLocale = openLocale
    }

    func start(onResult: @escaping (RecognizedSegment) -> Void, onError: @escaping (String) -> Void) {
        queue.sync { () -> Void in
            result = onResult
            error = onError
            locked = code == "auto" ? nil : code
            for lang in code == "auto" ? LanguageProbe.candidates : [code] { open(lang, offset: 0) }
        }
    }

    private func open(_ lang: String, offset: Double) {
        let candidate = Candidate(offset: offset)
        candidates[lang] = candidate
        let receive: (RecognizedSegment) -> Void = { [weak self, weak candidate] segment in
            guard let self, let candidate else { return }
            self.queue.async {
                guard self.candidates[lang] === candidate else { return }
                self.receive(segment, candidate)
            }
        }
        let failed: (String) -> Void = { [weak self, weak candidate] message in
            guard let self, let candidate else { return }
            self.queue.async {
                guard self.candidates[lang] === candidate else { return }
                self.candidates.removeValue(forKey: lang)?.stream?.stop()
                if let remaining = self.candidates.keys.first { self.select(remaining) }
                else { self.error?(message) }
            }
        }
        candidate.stream = openLocale(lang, receive, failed)
    }

    static func startLocale(_ lang: String, receive: @escaping (RecognizedSegment) -> Void,
                            failed: @escaping (String) -> Void) -> LocaleSpeechStream {
        if #available(macOS 26, *), SpeechTranscriber.isAvailable {
            let stream = ModernAnalyzerStream(langCode: lang, onResult: receive, onError: failed)
            stream.start()
            return stream
        }
        let stream = LegacySpeechStream(langCode: lang)
        stream.start(onResult: receive, onError: failed)
        return stream
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async {
            guard !self.candidates.isEmpty else { return }
            if self.code == "auto" {
                let now = Double(self.frames) / 16_000
                if self.energy.hasSpeech(buffer) {
                    let wall = ProcessInfo.processInfo.systemUptime
                    if let last = self.lastVoice, let lastAt = self.lastVoiceAt, max(now - last, wall - lastAt) >= 8 {
                        self.probe(replaying: false)
                    }
                    self.lastVoice = now
                    self.lastVoiceAt = wall
                }
                self.replay.append(buffer)
                self.replayFrames += Int(buffer.frameLength)
                while self.replayFrames > 128_000, let first = self.replay.first {
                    self.replayFrames -= Int(first.frameLength)
                    self.replay.removeFirst()
                }
            }
            self.frames += Int(buffer.frameLength)
            for candidate in self.candidates.values { candidate.stream?.append(buffer) }
        }
    }

    private func probe(replaying: Bool) {
        guard let locked, code == "auto" else { return }
        self.locked = nil
        let other = locked == "en" ? "zh-CN" : "en"
        var offset = Double(frames - replayFrames) / 16_000
        let buffers = replay.filter { buffer in
            let start = offset
            offset += Double(buffer.frameLength) / 16_000
            return replaying && start >= committedThrough - 0.001
        }
        let length = buffers.reduce(0) { $0 + Int($1.frameLength) }
        open(other, offset: Double(frames - length) / 16_000)
        for buffer in buffers { candidates[other]?.stream?.append(buffer) }
    }

    private func receive(_ raw: RecognizedSegment, _ candidate: Candidate) {
        let range = (raw.range.lowerBound + candidate.offset)..<(raw.range.upperBound + candidate.offset)
        guard range.upperBound > committedThrough || range.isEmpty else { return }
        let seg = RecognizedSegment(text: raw.text, isFinal: raw.isFinal, lang: raw.lang, cut: raw.cut, range: range)
        if locked == seg.lang {
            if code == "auto", Double(frames) / 16_000 >= nextProbeAfter,
               seg.text.count >= 8, LanguageProbe.score(seg.text, language: seg.lang) < 1.1 {
                probe(replaying: true)
            } else {
                deliver(seg)
                return
            }
        }
        if seg.isFinal { candidate.finals.append(seg); candidate.draft = nil }
        else { candidate.draft = seg }
        if candidates.values.contains(where: { $0.stream?.ready == false }), candidate.finals.count <= 1,
           candidate.score >= 1.6 {
            let preview = candidate.finals.first ?? seg
            result?(RecognizedSegment(text: preview.text, isFinal: false, lang: preview.lang, cut: false, range: preview.range))
        }
        let scores = candidates.values.map(\.score).sorted(by: >)
        if scores.count == 2 && scores[1].isFinite && scores[0] >= 1.8 && scores[0] - scores[1] > 0.55 {
            choose()
        } else if deadline == nil {
            scheduleDecision(in: (scores.first ?? 0) < 1.6 ? 5 : 2)

        }
    }

    private func scheduleDecision(in seconds: Double) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.candidates.values.contains(where: { $0.stream?.ready == false }) {
                // Keep both decoders alive until the slower language asset is ready.
                self.scheduleDecision(in: 2)
            } else {
                self.choose()
            }
        }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func choose() {
        let order = LanguageProbe.candidates
        if let winner = order.filter({ candidates[$0] != nil }).max(by: {
            candidates[$0]!.score < candidates[$1]!.score
        }) { select(winner) }
    }

    private func select(_ lang: String) {
        deadline?.cancel()
        deadline = nil
        locked = lang
        nextProbeAfter = Double(frames) / 16_000 + 3
        for other in Array(candidates.keys) where other != lang {
            candidates.removeValue(forKey: other)?.stream?.stop()
        }
        guard let candidate = candidates[lang] else { return }
        for seg in candidate.finals { deliver(seg) }
        if let draft = candidate.draft { deliver(draft) }
        candidate.finals.removeAll()
        candidate.draft = nil
    }

    private func deliver(_ seg: RecognizedSegment) {
        if seg.isFinal { committedThrough = max(committedThrough, seg.range.upperBound) }
        result?(seg)
    }

    @discardableResult
    func stop() -> [RecognizedSegment] {
        queue.sync { () -> [RecognizedSegment] in
            var buffered: [RecognizedSegment] = []
            result = { buffered.append($0) }
            deadline?.cancel()
            if locked == nil { choose() }
            for candidate in candidates.values { candidate.stream?.stop() }
            candidates.removeAll()
            replay.removeAll()
            result = nil
            error = nil
            return buffered
        }
    }
}
