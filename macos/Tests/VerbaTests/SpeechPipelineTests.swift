import AVFoundation
import Foundation
import Testing
@testable import Verba

private func vowel(f0: Double, formant: Double, gain: Double, seconds: Double) -> [Float] {
    (0..<Int(16_000 * seconds)).map { sample in
        let phase = 2 * Double.pi * f0 * Double(sample) / 16_000
        let harmonic = (formant / f0).rounded()
        return Float(gain * (sin(phase) + 0.65 * sin(harmonic * phase) + 0.3 * sin(phase * 2)))
    }
}

@Test func speakerIdentitySurvivesGainChangesAndReturnsAfterAnotherVoice() {
    let diarizer = SpeakerDiarizer()
    let first = vowel(f0: 115, formant: 680, gain: 0.1, seconds: 1.5)
    let second = vowel(f0: 245, formant: 1800, gain: 0.04, seconds: 1.5)
    func classify(_ samples: [Float], at start: Double) -> Int? {
        diarizer.beginSegment(at: start)
        samples.withUnsafeBufferPointer { diarizer.consume($0) }
        return diarizer.finishSegment(from: start)
    }
    #expect(classify(first, at: 0) == 1)
    #expect(classify(first.map { $0 * 0.22 }, at: 2) == 1)
    #expect(classify(Array(second.prefix(4_800)), at: 4) == 1)
    #expect(classify(second, at: 5) == 2)
    #expect(classify(first, at: 8) == 1)
}

@Test func lateRecognitionUsesAcousticsAtOriginalTime() {
    let diarizer = SpeakerDiarizer()
    for signal in [vowel(f0: 112, formant: 550, gain: 0.12, seconds: 2),
                   Array(repeating: Float.zero, count: 24_000),
                   vowel(f0: 240, formant: 1700, gain: 0.10, seconds: 2)] {
        signal.withUnsafeBufferPointer { diarizer.consume($0) }
    }
    #expect(diarizer.voice(from: 0, through: 1.8) == 1)
    #expect(diarizer.voice(from: 3.5, through: 5.4) == 2)
}

@Test func echoTailAndBargeInUseIndependentThresholdAndHold() {
    let gate = EchoGate()
    gate.noteSystemLevel(0.1, at: 2)
    #expect(!gate.shouldAcceptRoom(rms: 0.04, at: 2.27))
    #expect(!gate.shouldAcceptRoom(rms: 0.035, at: 2.30))
    #expect(!gate.shouldAcceptRoom(rms: 0.12, at: 2.32))
    #expect(gate.shouldAcceptRoom(rms: 0.13, at: 2.34))
    #expect(gate.shouldAcceptRoom(rms: 0.002, at: 2.44))
    #expect(!gate.shouldAcceptRoom(rms: 0.002, at: 2.65))
}

@Test func streamingPauseCutsPreserveFileOffsetsAndFinalTail() {
    var vad = PauseSegmenter()
    let speech = [Float](repeating: 0.05, count: 48_000)
    let audio = speech + Array(repeating: 0, count: 8_000) + speech
    var segments: [MediaSegment] = []
    for pos in stride(from: 0, to: audio.count, by: 777) {
        segments += vad.append(Array(audio[pos..<min(pos + 777, audio.count)]), at: 16_000 + pos)
    }
    if let last = vad.finish() { segments.append(last) }
    #expect(segments.map(\.startFrame) == [16_000, 72_000])
    #expect(segments.last?.samples == speech)
}

@Test func continuousSpeechCutsAtQuietValleyWithoutLosingSamples() {
    var vad = PauseSegmenter()
    var audio = [Float](repeating: 0.05, count: 30 * 16_000)
    audio.replaceSubrange((22 * 16_000)..<(22 * 16_000 + 320), with: repeatElement(0.01, count: 320))
    let pieces = vad.append(audio, at: 0)
    #expect(pieces.map(\.samples.count) == [22 * 16_000 + 320])
    #expect((pieces.first?.samples ?? []) + (vad.finish()?.samples ?? []) == audio)
}

@Test func languageProbePrefersConnectedSpeechInEitherLanguage() {
    #expect(LanguageProbe.score("我们今天要讨论这个问题", language: "zh-CN") > LanguageProbe.score("wo men gin tee", language: "en"))
    #expect(LanguageProbe.score("we have a plan for the meeting", language: "en") > LanguageProbe.score("威哈普兰", language: "zh-CN"))
}

private final class ProbeDecoder: LocaleSpeechStream {
    var ready: Bool { true }
    let language: String
    let publish: (RecognizedSegment) -> Void
    init(_ language: String, publish: @escaping (RecognizedSegment) -> Void) {
        self.language = language
        self.publish = publish
    }
    func append(_ buffer: AVAudioPCMBuffer) {}
    func stop() {}
    func final(_ text: String, start: Double = 0) {
        publish(RecognizedSegment(text: text, isFinal: true, lang: language, cut: false, range: start..<(start + 0.5)))
    }
}

@Test(.timeLimit(.minutes(1))) func firstSentenceAndPostSilenceSwitchCommitOnlyTheWinningDecoder() async throws {
    let (opened, decoders) = AsyncStream.makeStream(of: ProbeDecoder.self)
    let (results, output) = AsyncStream.makeStream(of: RecognizedSegment.self)
    let speech = OnDeviceSpeechStream(langCode: "auto") { lang, publish, _ in
        let decoder = ProbeDecoder(lang, publish: publish)
        decoders.yield(decoder)
        return decoder
    }
    speech.start(onResult: { output.yield($0) }, onError: { _ in })
    defer { speech.stop() }
    var locales = opened.makeAsyncIterator()
    var recognized = results.makeAsyncIterator()
    let a = try #require(await locales.next())
    let b = try #require(await locales.next())
    let zh = a.language == "zh-CN" ? a : b
    let en = a.language == "en" ? a : b
    let fmt = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    func pcm(_ frames: UInt32, value: Float) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames))
        buffer.frameLength = frames
        buffer.floatChannelData![0].initialize(repeating: value, count: Int(frames))
        return buffer
    }
    speech.append(try pcm(16_000, value: 0.06))
    en.final("wo men gin tee")
    zh.final("我们今天要讨论这个问题")
    let first = try #require(await recognized.next())
    #expect(first.lang == "zh-CN")
    speech.append(try pcm(8 * 16_000, value: 0))
    speech.append(try pcm(16_000, value: 0.06))
    let probe = try #require(await locales.next())
    #expect(probe.language == "en")
    // A cancelled decoder may still call back after the next utterance starts.
    en.final("wrong stale callback", start: 9)
    zh.final("威哈普兰", start: 9)
    probe.final("we have a plan for the meeting")
    let second = try #require(await recognized.next())
    #expect(second.text == "we have a plan for the meeting")
    #expect(second.range == 9..<9.5)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func senderFlushesLatestAfterInflightAndFinalCancelsThrottledDraft() async {
    let (sent, sink) = AsyncStream.makeStream(of: String.self)
    var received = sent.makeAsyncIterator()
    var releaseFirst: CheckedContinuation<Void, Never>?
    let sender = LivePieceSender(interval: .milliseconds(30)) { piece, final, _ in
        sink.yield((final ? "final " : "draft ") + piece.src)
        if piece.src == "first" { await withCheckedContinuation { releaseFirst = $0 } }
    }
    func piece(_ text: String) -> DraftSubtitle {
        DraftSubtitle(utteranceId: "A", speaker: "them", src: text, dst: nil, srcLang: "en",
                      dstLang: "zh-CN", t: 1, voice: 1, via: "system")
    }
    sender.submit(piece("first"), final: false)
    #expect(await received.next() == "draft first")
    sender.submit(piece("first grows"), final: false)
    sender.submit(piece("latest hypothesis"), final: false)
    releaseFirst?.resume()
    #expect(await received.next() == "draft latest hypothesis")
    sender.submit(piece("superseded"), final: false)
    sender.submit(piece("finished"), final: true)
    sender.submit(piece("next utterance"), final: false)
    await sender.drain()
    sink.finish()
    #expect(await received.next() == "final finished")
    #expect(await received.next() == "draft next utterance")
    #expect(await received.next() == nil)
}

@Test func coldStartPrerollPreservesPrefixAndSpilledAudioInOrder() throws {
    let preroll = SpeechPreroll(memoryFrames: 320)
    let fmt = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    for i in 0..<32 {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 320))
        buffer.frameLength = 320
        buffer.floatChannelData![0].initialize(repeating: Float(i), count: 320)
        try preroll.append(buffer)
    }
    var samples: [Float] = []
    try preroll.drain { samples += UnsafeBufferPointer(start: $0.floatChannelData![0], count: Int($0.frameLength)) }
    #expect(samples == (0..<10_240).map { Float($0 / 320) })
}

private func secondOfSilence() throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                             channels: 1, interleaved: false))
    let silence = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
    silence.frameLength = 16_000
    silence.floatChannelData![0].update(repeating: 0, count: 16_000)
    return silence
}

@Test func failedMixKeepsBothOriginalTracksForRecovery() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let writer = AudioFileWriter(folder: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    let silence = try secondOfSilence()
    writer.appendSystem(silence, elapsedFrames: 16_000)
    let room = folder.appendingPathComponent("room.caf")
    try Data("broken room track".utf8).write(to: room)
    #expect(await writer.finish() == false)
    #expect(try Data(contentsOf: room) == Data("broken room track".utf8))
    #expect(AudioFileWriter.playbackURL(in: folder)?.lastPathComponent == "system.caf")
    try FileManager.default.removeItem(at: folder.appendingPathComponent("system.caf"))
    #expect(AudioFileWriter.playbackURL(in: folder)?.lastPathComponent == "room.caf")
}

@Test func completedMixPublishesOnePlayableFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let writer = AudioFileWriter(folder: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    let silence = try secondOfSilence()
    writer.appendSystem(silence, elapsedFrames: 16_000)
    writer.appendRoom(silence, elapsedFrames: 16_000)
    try #require(await writer.finish())
    let file = try #require(AudioFileWriter.playbackURL(in: folder))
    #expect(file.lastPathComponent == "system.m4a")
    #expect(try AVAudioFile(forReading: file).length > 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["system.m4a"])
}
