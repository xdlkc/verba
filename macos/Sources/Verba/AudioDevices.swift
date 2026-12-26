import Accelerate
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

// MARK: - System Audio TCC Permission

enum SystemAudioPermission {
    enum Status {
        case unknown
        case granted
        case denied
    }

    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let tccHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LAZY)
            ?? dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY)
    }()

    private static let preflightFn: PreflightFn? = {
        guard let h = tccHandle, let sym = dlsym(h, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: PreflightFn.self)
    }()

    static let serviceKey = "kTCCServiceAudioCapture" as CFString

    static func status() -> Status {
        guard let fn = preflightFn else { return .unknown }
        switch fn(serviceKey, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - CoreAudio Device Enumeration

struct InputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: UInt32
    let isVirtual: Bool
}

struct OutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum AudioDevices {
    private static let virtualKeywords = [
        "blackhole", "loopback", "soundflower", "background music",
        "existential audio", "microsoft teams audio", "zoomaudiodevice", "multi-output"
    ]

    static func defaultOutput() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return (status == noErr && dev != kAudioObjectUnknown) ? dev : nil
    }

    static func defaultInput() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return (status == noErr && dev != kAudioObjectUnknown) ? dev : nil
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    static func inputs() -> [InputDevice] {
        allDeviceIDs().compactMap { id in
            let ch = channelCount(device: id, scope: kAudioDevicePropertyScopeInput)
            guard ch > 0, let uid = deviceUID(device: id), let name = deviceName(device: id) else { return nil }
            let lower = name.lowercased()
            let virtual = virtualKeywords.contains { lower.contains($0) }
            return InputDevice(id: id, uid: uid, name: name, channels: ch, isVirtual: virtual)
        }
    }

    static func outputs() -> [OutputDevice] {
        allDeviceIDs().compactMap { id in
            let ch = channelCount(device: id, scope: kAudioDevicePropertyScopeOutput)
            guard ch > 0, let uid = deviceUID(device: id), let name = deviceName(device: id) else { return nil }
            return OutputDevice(id: id, uid: uid, name: name)
        }
    }

    static func roomMicChoices() -> [InputDevice] {
        inputs().filter { !$0.isVirtual }
    }

    static func channelCount(device: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let bufPtr = UnsafeMutableAudioBufferListPointer(list)
        return bufPtr.reduce(0) { $0 + $1.mNumberChannels }
    }

    static func deviceUID(device: AudioDeviceID) -> String? {
        stringProperty(objectID: device, selector: kAudioDevicePropertyDeviceUID)
    }

    static func deviceName(device: AudioDeviceID) -> String? {
        stringProperty(objectID: device, selector: kAudioObjectPropertyName)
    }

    static func processObjectID(pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pidVal = pid
        var procObj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pidVal,
            &size,
            &procObj
        )
        return (status == noErr && procObj != kAudioObjectUnknown) ? procObj : nil
    }

    private static func stringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let s = cfStr?.takeRetainedValue() else { return nil }
        return s as String
    }
}

// MARK: - CoreAudio Process Tap (No Screen Recording Permission Needed)

final class SystemAudioTap {
    enum TapError: LocalizedError {
        case noOutputDevice
        case tapCreationFailed(OSStatus)
        case aggregateFailed(OSStatus)
        case audioUnitFailed(OSStatus)
        case invalidFormat

        var errorDescription: String? {
            switch self {
            case .noOutputDevice: return "未找到默认音频输出设备"
            case .tapCreationFailed(let s): return "创建系统音频 Tap 失败 (\(s))"
            case .aggregateFailed(let s): return "创建聚合音频设备失败 (\(s))"
            case .audioUnitFailed(let s): return "启动音频采集单元失败 (\(s))"
            case .invalidFormat: return "系统音频格式无效"
            }
        }
    }

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var audioUnit: AudioComponentInstance?
    private var renderFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var onBuffer: ((AVAudioPCMBuffer, Float) -> Void)?
    private var rateListenerBlock: AudioObjectPropertyListenerBlock?
    private var listenedDeviceID: AudioDeviceID = kAudioObjectUnknown

    private static func nominalSampleRate(_ device: AudioObjectID) -> Float64? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate)
        return (status == noErr && rate > 0) ? rate : nil
    }

    func start(
        onBuffer: @escaping (AVAudioPCMBuffer, Float) -> Void,
        onRateChange: @escaping () -> Void
    ) throws {
        stop()
        guard let outID = AudioDevices.defaultOutput(),
              let outUID = AudioDevices.deviceUID(device: outID) else {
            throw TapError.noOutputDevice
        }

        self.onBuffer = onBuffer

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excluded: [AudioObjectID] = AudioDevices.processObjectID(pid: ownPID).map { [$0] } ?? []
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        desc.name = "VerbaSystemTap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTap)
        guard tapStatus == noErr, createdTap != kAudioObjectUnknown else {
            throw TapError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTap

        // Read tap UID
        var tapUIDAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfTapUID: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(createdTap, &tapUIDAddr, 0, nil, &uidSize, &cfTapUID) == noErr,
              let tapUID = cfTapUID?.takeRetainedValue() as String? else {
            stop()
            throw TapError.tapCreationFailed(-1)
        }

        let aggUID = "com.verba.tap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Verba System Audio",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey as String: outUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceSubDeviceListKey as String: [
                [kAudioSubDeviceUIDKey as String: outUID]
            ],
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapDriftCompensationKey as String: true,
                    kAudioSubTapUIDKey as String: tapUID,
                ]
            ],
        ]

        var createdAgg = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        guard aggStatus == noErr, createdAgg != kAudioObjectUnknown else {
            stop()
            throw TapError.aggregateFailed(aggStatus)
        }
        self.aggregateID = createdAgg

        // Set up HALOutput AudioUnit reading from aggregate device
        var compDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &compDesc) else {
            stop()
            throw TapError.audioUnitFailed(-1)
        }
        var unit: AudioComponentInstance?
        let instErr = AudioComponentInstanceNew(comp, &unit)
        guard instErr == noErr, let unit else {
            stop()
            throw TapError.audioUnitFailed(instErr)
        }
        self.audioUnit = unit

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        try checkAU(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, 4))
        try checkAU(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableOutput, 4))

        var devID = createdAgg
        try checkAU(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size)))

        // Skip the output device's own input channels (e.g. headset mic channels) so we read only the tap channels
        let outOwnInputChannels = Int32(AudioDevices.channelCount(device: outID, scope: kAudioDevicePropertyScopeInput))
        var streamDesc = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAU(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &streamDesc, &propSize))

        let desiredChannels: UInt32 = 2
        if outOwnInputChannels > 0 {
            var channelMap: [Int32] = [outOwnInputChannels, outOwnInputChannels + 1]
            _ = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_ChannelMap,
                kAudioUnitScope_Output,
                1,
                &channelMap,
                UInt32(channelMap.count * MemoryLayout<Int32>.size)
            )
        }

        let unitRate = streamDesc.mSampleRate > 0 ? streamDesc.mSampleRate : 48_000
        let actualRate = Self.nominalSampleRate(createdAgg) ?? Self.nominalSampleRate(outID) ?? unitRate

        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: unitRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: desiredChannels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        try checkAU(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))

        guard let avFormat = AVAudioFormat(streamDescription: &clientFormat),
              let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: actualRate, channels: 1, interleaved: false) else {
            stop()
            throw TapError.invalidFormat
        }
        self.renderFormat = avFormat
        self.monoFormat = monoFmt

        var cbStruct = AURenderCallbackStruct(
            inputProc: Self.renderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try checkAU(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cbStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try checkAU(AudioUnitInitialize(unit))
        try checkAU(AudioOutputUnitStart(unit))

        installRateListener(deviceID: outID, onChange: onRateChange)
    }

    private static var outputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func installRateListener(deviceID: AudioDeviceID, onChange: @escaping () -> Void) {
        listenedDeviceID = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        var output = Self.outputAddress
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &output, DispatchQueue.main, block)
        rateListenerBlock = block
        AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block)
    }

    private func checkAU(_ status: OSStatus) throws {
        if status != noErr {
            stop()
            throw TapError.audioUnitFailed(status)
        }
    }

    func stop() {
        if let block = rateListenerBlock, listenedDeviceID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var output = Self.outputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &output, DispatchQueue.main, block)
            AudioObjectRemovePropertyListenerBlock(listenedDeviceID, &addr, DispatchQueue.main, block)
        }
        rateListenerBlock = nil
        listenedDeviceID = kAudioObjectUnknown

        if let unit = audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            audioUnit = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        renderFormat = nil
        monoFormat = nil
        onBuffer = nil
    }

    deinit {
        stop()
    }

    private static let renderCallback: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let me = Unmanaged<SystemAudioTap>.fromOpaque(refCon).takeUnretainedValue()
        guard let unit = me.audioUnit, let fmt = me.renderFormat else { return noErr }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: inNumberFrames) else { return noErr }
        pcm.frameLength = inNumberFrames
        let status = AudioUnitRender(unit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, pcm.mutableAudioBufferList)
        guard status == noErr, pcm.frameLength > 0 else { return status }

        if let monoFmt = me.monoFormat,
           let mono = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: inNumberFrames),
           let src = pcm.floatChannelData,
           let dst = mono.floatChannelData {
            mono.frameLength = inNumberFrames
            let n = Int(inNumberFrames)
            var pan: Float = 0
            if pcm.format.channelCount >= 2 {
                var left: Float = 0, right: Float = 0
                vDSP_rmsqv(src[0], 1, &left, vDSP_Length(n))
                vDSP_rmsqv(src[1], 1, &right, vDSP_Length(n))
                pan = (left - right) / (left + right + 1e-6)
                for i in 0..<n {
                    dst[0][i] = (src[0][i] + src[1][i]) * 0.5
                }
            } else {
                memcpy(dst[0], src[0], n * MemoryLayout<Float>.size)
            }
            me.onBuffer?(mono, pan)
        } else {
            me.onBuffer?(pcm, 0)
        }
        return status
    }
}

// MARK: - Room Microphone Capture

final class RoomMic {
    private var engine: AVAudioEngine?

    func start(deviceID: AudioDeviceID?, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        stop()
        let eng = AVAudioEngine()
        let input = eng.inputNode
        if let devID = deviceID, let unit = input.audioUnit {
            var id = devID
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &id,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else { throw SystemAudioTap.TapError.audioUnitFailed(status) }
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { throw SystemAudioTap.TapError.invalidFormat }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buffer, _ in
            if buffer.frameLength > 0 {
                onBuffer(buffer)
            }
        }
        eng.prepare()
        try eng.start()
        engine = eng
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    deinit {
        stop()
    }
}

// MARK: - PCM Conversion to 16kHz Mono Float32

final class PCMConverter {
    let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var lastSourceRate: Double = 0
    private var lastSourceChannels: AVAudioChannelCount = 0

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let srcFmt = input.format
        if srcFmt.sampleRate == targetFormat.sampleRate,
           srcFmt.channelCount == targetFormat.channelCount,
           srcFmt.commonFormat == targetFormat.commonFormat,
           !srcFmt.isInterleaved {
            return input
        }
        if converter == nil || lastSourceRate != srcFmt.sampleRate || lastSourceChannels != srcFmt.channelCount {
            converter = AVAudioConverter(from: srcFmt, to: targetFormat)
            lastSourceRate = srcFmt.sampleRate
            lastSourceChannels = srcFmt.channelCount
        }
        guard let conv = converter else { return nil }
        let ratio = targetFormat.sampleRate / max(srcFmt.sampleRate, 1)
        let outCap = max(AVAudioFrameCount(Double(input.frameLength) * ratio) + 64, 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return nil }

        var fed = false
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error || err != nil || out.frameLength == 0 {
            return nil
        }
        return out
    }
}

// MARK: - Crash-Safe Audio File Writer (.caf -> .m4a Mix Export)

final class AudioFileWriter {
    private let folder: URL
    private let systemCAF: URL
    private let roomCAF: URL
    private let finalM4A: URL

    private var sysFile: AVAudioFile?
    private var roomFile: AVAudioFile?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var padding: AVAudioPCMBuffer?

    init(folder: URL) {
        self.folder = folder
        self.systemCAF = folder.appendingPathComponent("system.caf")
        self.roomCAF = folder.appendingPathComponent("room.caf")
        self.finalM4A = folder.appendingPathComponent("system.m4a")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func appendSystem(_ buffer: AVAudioPCMBuffer, elapsedFrames targetFrame: AVAudioFramePosition) {
        if sysFile == nil {
            sysFile = try? AVAudioFile(forWriting: systemCAF, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        append(buffer, to: sysFile, at: targetFrame)
    }

    func appendRoom(_ buffer: AVAudioPCMBuffer, elapsedFrames targetFrame: AVAudioFramePosition) {
        if roomFile == nil {
            roomFile = try? AVAudioFile(forWriting: roomCAF, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        append(buffer, to: roomFile, at: targetFrame)
    }

    private func append(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile?, at end: AVAudioFramePosition) {
        guard let file else { return }
        // A microphone enabled part-way through a meeting must keep its place in the mix.
        var gap = end - AVAudioFramePosition(buffer.frameLength) - file.framePosition
        if gap > 320 {
            if padding == nil, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) {
                silence.frameLength = silence.frameCapacity
                vDSP_vclr(silence.floatChannelData![0], 1, vDSP_Length(silence.frameLength))
                padding = silence
            }
            if let padding {
                while gap > 0 {
                    padding.frameLength = AVAudioFrameCount(min(gap, AVAudioFramePosition(padding.frameCapacity)))
                    do { try file.write(from: padding) } catch { break }
                    gap -= AVAudioFramePosition(padding.frameLength)
                }
            }
        }
        try? file.write(from: buffer)
    }

    func finish() async -> Bool {
        sysFile = nil
        roomFile = nil

        let fm = FileManager.default
        let tracks = [systemCAF, roomCAF].filter { fm.fileExists(atPath: $0.path) }
        guard !tracks.isEmpty else { return false }

        // Publish a mix only after all original tracks were included successfully.
        let comp = AVMutableComposition()
        do {
            for url in tracks {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .audio).first,
                      let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { return false }
                let duration = try await asset.load(.duration)
                guard duration.isNumeric, duration > .zero else { return false }
                try dst.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
            }

            guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A)
            else { return false }
            let temporary = folder.appendingPathComponent("mix-\(UUID().uuidString).m4a")
            defer { try? fm.removeItem(at: temporary) }
            exporter.outputURL = temporary
            exporter.outputFileType = .m4a
            await exporter.export()
            guard exporter.status == .completed else { return false }
            try fm.moveItem(at: temporary, to: finalM4A)
        } catch {
            return false
        }

        for url in tracks { try? fm.removeItem(at: url) }
        return true
    }

    static func playbackURL(in folder: URL) -> URL? {
        for filename in ["system.m4a", "system.caf", "room.caf", "system.aac", "room.m4a"] {
            let url = folder.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}

// MARK: - VAD & Echo Suppression

final class VoiceActivity {
    private var noiseFloor: Float = 0.0025

    func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n {
            let v = ch[i]
            sum += v * v
        }
        return sqrtf(sum / Float(n))
    }

    func hasSpeech(_ buffer: AVAudioPCMBuffer) -> Bool {
        let level = rms(buffer)
        if level < noiseFloor * 1.4 {
            noiseFloor = noiseFloor * 0.96 + level * 0.04
        }
        let threshold = max(0.004, noiseFloor * 2.4)
        return level >= threshold
    }
}

final class EchoGate {
    private var envelope: Float = 0
    private var updated: Double = 0
    private var floor: Float = 0.002
    private var consecutive = 0
    private var holdUntil: Double = 0

    private func decay(_ now: Double) {
        envelope *= Float(exp(-max(0, now - updated) / 0.45))
        updated = now
    }

    func noteSystemLevel(_ rms: Float, at now: Double = ProcessInfo.processInfo.systemUptime) {
        decay(now)
        envelope = max(envelope, rms)
    }

    func shouldAcceptRoom(rms: Float, at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        decay(now)
        if rms < max(0.008, floor * 1.6) && envelope < 0.008 {
            floor += 0.04 * (rms - floor)
        }
        let threshold = max(0.005, floor * 2.6, envelope * 1.08)
        consecutive = rms > threshold ? min(3, consecutive + 1) : 0
        if consecutive >= 2 || (now < holdUntil && rms > threshold * 0.84) { holdUntil = now + 0.18 }
        return now < holdUntil
    }
}

// MARK: - Audio Router

final class AudioRouter {
    private let queue = DispatchQueue(label: "com.verba.audiorouter")
    private let sysConverter = PCMConverter()
    private let roomConverter = PCMConverter()
    private let sysVAD = VoiceActivity()
    private let roomVAD = VoiceActivity()
    private var echoGate = EchoGate()
    private var writer: AudioFileWriter?
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var lastLevelAt = 0.0

    private var diarizer = SpeakerDiarizer()

    func voice(for range: Range<Double>) -> Int? {
        queue.sync { () -> Int? in diarizer.voice(from: range.lowerBound, through: range.upperBound) }
    }

    var onSystemPCM: ((AVAudioPCMBuffer) -> Void)?
    private var onRoomPCM: ((AVAudioPCMBuffer) -> Void)?
    var onLevel: ((Float) -> Void)?

    func setRoomSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) {
        queue.sync { () -> Void in onRoomPCM = sink }
    }

    func beginSession(folder: URL) {
        queue.sync { () -> Void in
            startedAt = ProcessInfo.processInfo.systemUptime
            lastLevelAt = 0
            writer = AudioFileWriter(folder: folder)
            diarizer = SpeakerDiarizer()
            echoGate = EchoGate()
        }
    }

    func pushSystem(_ raw: AVAudioPCMBuffer, pan: Float) {
        queue.async { [weak self] in
            guard let self, let pcm = self.sysConverter.convert(raw) else { return }
            let lvl = self.sysVAD.rms(pcm)
            self.echoGate.noteSystemLevel(lvl)
            let now = ProcessInfo.processInfo.systemUptime
            if now - self.lastLevelAt >= 0.08 {
                self.lastLevelAt = now
                self.onLevel?(lvl)
            }
            let elapsed = AVAudioFramePosition(max(0, now - self.startedAt) * 16_000)
            self.writer?.appendSystem(pcm, elapsedFrames: elapsed)
            if let ch = pcm.floatChannelData?[0] {
                self.diarizer.consume(UnsafeBufferPointer(start: ch, count: Int(pcm.frameLength)), pan: pan)
            }
            self.onSystemPCM?(pcm)
        }
    }

    func pushRoom(_ raw: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, let pcm = self.roomConverter.convert(raw) else { return }
            let lvl = self.roomVAD.rms(pcm)
            if !self.echoGate.shouldAcceptRoom(rms: lvl), let ch = pcm.floatChannelData?[0] {
                vDSP_vclr(ch, 1, vDSP_Length(pcm.frameLength))
            }
            let elapsed = AVAudioFramePosition(max(0, ProcessInfo.processInfo.systemUptime - self.startedAt) * 16_000)
            self.writer?.appendRoom(pcm, elapsedFrames: elapsed)
            self.onRoomPCM?(pcm)
        }
    }

    func finishSession() async -> Bool {
        let w: AudioFileWriter? = queue.sync { () -> AudioFileWriter? in
            let current = writer
            writer = nil
            return current
        }
        guard let w else { return false }
        return await w.finish()
    }

}
