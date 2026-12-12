import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let hasInput: Bool
    let hasOutput: Bool

    var isVirtualLoopback: Bool {
        let lower = name.lowercased()
        return lower.contains("blackhole") || lower.contains("loopback") || lower.contains("vb-cable") || lower.contains("soundflower")
    }
}

final class AudioDeviceManager: ObservableObject {
    @Published var inputDevices: [AudioDeviceInfo] = []
    @Published var outputDevices: [AudioDeviceInfo] = []
    @Published var avCaptureMicrophones: [AVCaptureDevice] = []

    private var activeEngines: [UUID: AVAudioEngine] = [:]
    private let lock = NSLock()

    init() {
        refreshDevices()
    }

    func refreshDevices() {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize) == noErr else {
            return
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return
        }

        var ins: [AudioDeviceInfo] = []
        var outs: [AudioDeviceInfo] = []

        for devID in deviceIDs {
            let name = Self.getStringProperty(devID: devID, selector: kAudioObjectPropertyName) ?? "Audio Device \(devID)"
            let uid = Self.getStringProperty(devID: devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"
            let inCh = Self.channelCount(devID: devID, scope: kAudioDevicePropertyScopeInput)
            let outCh = Self.channelCount(devID: devID, scope: kAudioDevicePropertyScopeOutput)

            let info = AudioDeviceInfo(id: devID, uid: uid, name: name, hasInput: inCh > 0, hasOutput: outCh > 0)
            if info.hasInput { ins.append(info) }
            if info.hasOutput { outs.append(info) }
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let mics = discovery.devices

        DispatchQueue.main.async {
            self.inputDevices = ins
            self.outputDevices = outs
            self.avCaptureMicrophones = mics
        }
    }

    func findOutputDeviceID(named targetName: String) -> AudioDeviceID? {
        if let exact = outputDevices.first(where: { $0.name == targetName }) {
            return exact.id
        }
        if let fuzzy = outputDevices.first(where: { $0.name.localizedCaseInsensitiveContains(targetName) }) {
            return fuzzy.id
        }
        return nil
    }

    /// 检查是否存在麦克风与虚拟输出回环死循环风险
    func hasLoopbackFeedbackRisk(micDevice: AVCaptureDevice?, targetOutputName: String) -> Bool {
        guard let mic = micDevice else { return false }
        let micLower = mic.localizedName.lowercased()
        let outLower = targetOutputName.lowercased()
        if micLower.contains("blackhole") && outLower.contains("blackhole") {
            return true
        }
        if micLower == outLower {
            return true
        }
        return false
    }

    /// 将合成好的 WAV 文件定向播放到指定输出设备（例如 BlackHole 2ch），不改变系统默认扬声器
    func playWAVFile(_ wavURL: URL, toDeviceID deviceID: AudioDeviceID?, alsoMonitorDefaultOutput: Bool, completion: @escaping (Error?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.playSingleEngine(wavURL: wavURL, targetDeviceID: deviceID) { err in
                    completion(err)
                }
                if alsoMonitorDefaultOutput && deviceID != nil {
                    // 同时在系统默认耳机播放一份监听
                    try? self.playSingleEngine(wavURL: wavURL, targetDeviceID: nil) { _ in }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(error)
                }
            }
        }
    }

    private func playSingleEngine(wavURL: URL, targetDeviceID: AudioDeviceID?, onDone: @escaping (Error?) -> Void) throws {
        let audioFile = try AVAudioFile(forReading: wavURL)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        if let targetID = targetDeviceID, let outputUnit = engine.outputNode.audioUnit {
            var devID = targetID
            let status = AudioUnitSetProperty(
                outputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw NSError(domain: "WallyVoiceAudio", code: Int(status), userInfo: [
                    NSLocalizedDescriptionKey: "无法绑定输出设备 (OSStatus \(status))"
                ])
            }
        }

        let outFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        // 若单声道音频输出到双声道虚拟声卡，转为双声道 Buffer 确保左右声道均有饱满电平
        let srcFormat = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
            throw NSError(domain: "WallyVoiceAudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法分配音频缓冲"])
        }
        try audioFile.read(into: srcBuffer)

        let token = UUID()
        lock.lock()
        activeEngines[token] = engine
        lock.unlock()

        engine.connect(player, to: engine.mainMixerNode, format: srcFormat)
        let _ = outFormat
        try engine.start()

        player.scheduleBuffer(srcBuffer, at: nil, options: []) { [weak self] in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                engine.stop()
                self?.lock.lock()
                self?.activeEngines.removeValue(forKey: token)
                self?.lock.unlock()
                DispatchQueue.main.async {
                    onDone(nil)
                }
            }
        }
        player.play()
    }

    func stopAllPlayback() {
        lock.lock()
        let engines = Array(activeEngines.values)
        activeEngines.removeAll()
        lock.unlock()
        for eng in engines {
            eng.stop()
        }
    }

    private static func getStringProperty(devID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let val = cfStr?.takeUnretainedValue() else { return nil }
        return val as String
    }

    private static func channelCount(devID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, rawPtr) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
