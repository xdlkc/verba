import AVFoundation
import Foundation
import Accelerate

struct ImportProgress: Equatable {
    let sessionId: String?
    let fileName: String
    let fraction: Double
    let status: String
    let error: String?
}

enum FileImportError: LocalizedError {
    case unreadableAsset
    case noAudioTrack
    case speechNotAuthorized
    case recognizerUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unreadableAsset: return "无法读取音视频文件"
        case .noAudioTrack: return "文件中未找到音频轨道"
        case .speechNotAuthorized: return "未授予语音识别权限，请在系统设置中允许 Verba"
        case .recognizerUnavailable(let lang): return "当前系统暂不支持离线识别语言：\(lang)"
        }
    }
}

enum FileImporter {
    static func importMedia(
        url: URL,
        sourceLang: String,
        backend: BackendClient,
        onProgress: @escaping @MainActor (ImportProgress) -> Void
    ) async throws -> SessionDetail? {
        let granted = await SpeechPermission.ensureAuthorized()
        guard granted else { throw FileImportError.speechNotAuthorized }

        let asset = AVURLAsset(url: url)
        let durationCM = try await asset.load(.duration)
        let durationSecs = max(CMTimeGetSeconds(durationCM), 0.1)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw FileImportError.noAudioTrack }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let createdAt = attrs?[.creationDate] as? Date

        await onProgress(ImportProgress(
            sessionId: nil,
            fileName: url.lastPathComponent,
            fraction: 0.04,
            status: "正在准备会话…",
            error: nil
        ))

        let begin = try await backend.beginImport(
            fileName: url.lastPathComponent,
            sourcePath: url.path,
            recordedAt: createdAt,
            durationSeconds: durationSecs
        )
        let sessionID = begin.session.id

        // Copy lightweight playable audio copy for synced playback inside Verba session folder if possible
        await copyPlayableAudioIfPossible(asset: asset, toFolder: URL(fileURLWithPath: begin.audioFolder))

        do {
            try await transcribeAudio(asset: asset, tracks: tracks, fileName: url.lastPathComponent, durationSecs: durationSecs,
                                      sessionID: sessionID, sourceLang: sourceLang, backend: backend, onProgress: onProgress)
        } catch {
            // Preserve completed utterances and make a partial import available for review.
            _ = try? await backend.finishImport(sessionId: sessionID, generateNotes: false, translateAll: false)
            throw error
        }

        await onProgress(ImportProgress(
            sessionId: sessionID,
            fileName: url.lastPathComponent,
            fraction: 0.82,
            status: "正在调用本地 Loom 批量翻译并生成纪要…",
            error: nil
        ))

        let finished = try await backend.finishImport(
            sessionId: sessionID,
            generateNotes: true,
            translateAll: true
        )

        await onProgress(ImportProgress(
            sessionId: sessionID,
            fileName: url.lastPathComponent,
            fraction: 1.0,
            status: "导入完成",
            error: nil
        ))

        return finished.session
    }

    private static func transcribeAudio(asset: AVAsset, tracks: [AVAssetTrack], fileName: String, durationSecs: Double,
                                        sessionID: String, sourceLang: String, backend: BackendClient,
                                        onProgress: @escaping @MainActor (ImportProgress) -> Void) async throws {
        let (reader, output) = try pcmReader(asset: asset, tracks: tracks)
        defer { reader.cancelReading() }
        var segmenter = PauseSegmenter()
        let diarizer = SpeakerDiarizer()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        var resolvedLang: String? = sourceLang == "auto" ? nil : sourceLang

        func transcribe(_ segment: MediaSegment) async throws {
            let start = Double(segment.startFrame) / 16_000
            await onProgress(ImportProgress(sessionId: sessionID, fileName: fileName,
                fraction: 0.08 + 0.68 * min(1, start / durationSecs), status: "正在本地转写…", error: nil))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(segment.samples.count)),
                  let ch = buffer.floatChannelData?[0] else { throw FileImportError.unreadableAsset }
            buffer.frameLength = buffer.frameCapacity
            diarizer.beginSegment(at: start)
            segment.samples.withUnsafeBufferPointer { samples in
                ch.update(from: samples.baseAddress!, count: samples.count)
                for (index, pan) in segment.pan.enumerated() {
                    let lo = index * PauseSegmenter.frameLength
                    let hi = min(lo + PauseSegmenter.frameLength, samples.count)
                    if lo < hi { diarizer.consume(UnsafeBufferPointer(rebasing: samples[lo..<hi]), pan: pan) }
                }
            }
            let voice = diarizer.finishSegment(from: start) ?? 1
            let lang: String
            let text: String
            if let resolvedLang {
                lang = resolvedLang
                text = try await OnDeviceSpeechStream.transcribeBuffers([buffer], langCode: lang)
            } else {
                var best: (lang: String, text: String, score: Double)?
                var lastError: Error?
                for code in LanguageProbe.candidates {
                    do {
                        let trial = try await OnDeviceSpeechStream.transcribeBuffers([buffer], langCode: code)
                        let score = LanguageProbe.score(trial, language: code)
                        if best == nil || score > best!.score { best = (code, trial, score) }
                    } catch { lastError = error }
                }
                guard let best else { throw lastError ?? FileImportError.unreadableAsset }
                (lang, text) = (best.lang, best.text)
                if best.score >= 1.6 { resolvedLang = lang }
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await backend.postImportPiece(sessionId: sessionID, text: text, t: start, lang: lang, voice: voice)
            }
        }

        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw FileImportError.unreadableAsset }
            let bytes = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
            guard bytes > 0, bytes % MemoryLayout<Float>.size == 0 else { continue }
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            guard status == noErr else { throw FileImportError.unreadableAsset }
            let pts = sample.presentationTimeStamp.seconds
            guard pts.isFinite, abs(pts) < Double(Int.max / 16_000) else { throw FileImportError.unreadableAsset }
            guard samples.count == sample.numSamples * 2, sample.numSamples > 0 else { throw FileImportError.unreadableAsset }
            var mono = [Float](repeating: 0, count: sample.numSamples)
            var left: Float = 0, right: Float = 0
            samples.withUnsafeBufferPointer { stereo in
                let l = stereo.baseAddress!, r = l + 1
                let frames = vDSP_Length(mono.count)
                vDSP_rmsqv(l, 2, &left, frames)
                vDSP_rmsqv(r, 2, &right, frames)
                for i in mono.indices { mono[i] = (l[2 * i] + r[2 * i]) * 0.5 }
            }
            let pan = (left - right) / (left + right + 1e-6)
            for segment in segmenter.append(mono, at: Int((pts * 16_000).rounded()), pan: pan) {
                try await transcribe(segment)
            }
        }
        guard reader.status == .completed else { throw reader.error ?? FileImportError.unreadableAsset }
        if let tail = segmenter.finish() { try await transcribe(tail) }
    }

    private static func copyPlayableAudioIfPossible(asset: AVURLAsset, toFolder folder: URL) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dst = folder.appendingPathComponent("system.m4a")
        guard !FileManager.default.fileExists(atPath: dst.path),
              let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            return
        }
        exporter.outputURL = dst
        exporter.outputFileType = .m4a
        await exporter.export()
    }

    private static func pcmReader(asset: AVAsset, tracks: [AVAssetTrack]) throws -> (AVAssetReader, AVAssetReaderAudioMixOutput) {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw FileImportError.unreadableAsset }
        reader.add(output)
        guard reader.startReading() else { throw FileImportError.unreadableAsset }

        return (reader, output)
    }
}

struct MediaSegment {
    let startFrame: Int
    let samples: [Float]
    let pan: [Float]
}

/// Streaming 20 ms energy scan. Only the unfinished utterance and one partial frame are retained.
struct PauseSegmenter {
    static let frameLength = 320
    private let hop = Self.frameLength
    private var balance: [Float] = []
    private var remainderPan: Float = 0
    private var audio: [Float] = []
    private var remainder: [Float] = []
    private var cursor = 0
    private var nextInput: Int?
    private var start = 0
    private var quiet = 0
    private var floor: Float = 0.001
    private var valley = 0
    private var valleyLevel = Float.infinity

    mutating func append(_ samples: [Float], at position: Int, pan: Float = 0) -> [MediaSegment] {
        var complete: [MediaSegment] = []
        if let nextInput, abs(nextInput - position) > hop {
            if let tail = finish() { complete.append(tail) }
            cursor = position
        } else if nextInput == nil { cursor = position }
        nextInput = position + samples.count
        let carried = remainder.count
        remainder.append(contentsOf: samples)
        var pos = 0
        while pos + hop <= remainder.count {
            let frame = remainder[pos..<(pos + hop)]
            var level: Float = 0
            frame.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &level, vDSP_Length(hop)) }
            let silent = level < max(0.003, floor * 2.5)
            if silent { floor += (level - floor) * 0.04 }
            if !audio.isEmpty || !silent {
                if audio.isEmpty { start = cursor }
                audio.append(contentsOf: frame)
                let carriedFraction = pos == 0 ? Float(carried) / Float(hop) : 0
                balance.append(pan + (remainderPan - pan) * carriedFraction)
                quiet = silent ? quiet + hop : 0
                if audio.count >= 20 * 16_000 && level < valleyLevel {
                    valley = audio.count
                    valleyLevel = level
                }
                if quiet >= 5_760 && (audio.count >= 40_000 || quiet >= 9_600) {
                    complete.append(prefix(audio.count - quiet + hop))
                    clear()
                } else if audio.count >= 28 * 16_000 {
                    let split = valley
                    complete.append(prefix(split))
                    let tail = Array(audio.dropFirst(split))
                    let tailPan = Array(balance.dropFirst(split / hop))
                    clear()
                    start += split
                    audio = tail
                    balance = tailPan
                }
            }
            cursor += hop
            pos += hop
        }
        remainder.removeFirst(pos)
        remainderPan = pan
        return complete
    }

    mutating func finish() -> MediaSegment? {
        defer { clear(); remainder.removeAll(keepingCapacity: true) }
        guard !audio.isEmpty || remainder.contains(where: { abs($0) >= 0.003 }) else { return nil }
        return MediaSegment(startFrame: audio.isEmpty ? cursor : start, samples: audio + remainder,
                            pan: balance + (remainder.isEmpty ? [] : [remainderPan]))
    }

    private func prefix(_ frames: Int) -> MediaSegment {
        MediaSegment(startFrame: start, samples: Array(audio.prefix(frames)), pan: Array(balance.prefix(frames / hop)))
    }

    private mutating func clear() {
        balance.removeAll(keepingCapacity: true)
        audio.removeAll(keepingCapacity: true)
        quiet = 0
        valley = 0
        valleyLevel = .infinity
    }
}
