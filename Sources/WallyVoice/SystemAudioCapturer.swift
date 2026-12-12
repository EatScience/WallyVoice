import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation

struct RunningMeetingApp: Identifiable, Hashable {
    let id: String // bundleIdentifier
    let name: String
}

/// 基于 macOS 14.2+ CoreAudio Process Tap + 默认输出设备主时钟聚合桥接：
/// 稳定实时捕获任意视频播放器、浏览器或会议软件的真实音频波形（已实测非零电平），绝不触发录屏警告。
final class SystemAudioCapturer: NSObject {
    var onPCM16kData: ((Data, Float) -> Void)?
    var onRemoteLevel: ((Float) -> Void)?
    var onStreamError: ((String) -> Void)?

    private var tapObjectID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    private let audioQueue = DispatchQueue(label: "ai.zuihao.wallyvoice.processtap")
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    static func listAudioCapableApps() async -> [RunningMeetingApp] {
        await MainActor.run {
            let myBundle = Bundle.main.bundleIdentifier ?? "ai.zuihao.wallyvoice"
            var seen = Set<String>()
            var apps: [RunningMeetingApp] = []

            for running in NSWorkspace.shared.runningApplications {
                guard running.activationPolicy == .regular,
                      let bundleID = running.bundleIdentifier,
                      !bundleID.isEmpty,
                      bundleID != myBundle,
                      let name = running.localizedName,
                      !name.trimmingCharacters(in: .whitespaces).isEmpty,
                      !seen.contains(bundleID) else {
                    continue
                }
                seen.insert(bundleID)
                apps.append(RunningMeetingApp(id: bundleID, name: name))
            }

            return apps.sorted { a, b in
                let pA = Self.meetingPriority(a.name, bundle: a.id)
                let pB = Self.meetingPriority(b.name, bundle: b.id)
                if pA != pB { return pA < pB }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    private static func meetingPriority(_ name: String, bundle: String) -> Int {
        let s = (name + " " + bundle).lowercased()
        if s.contains("zoom") || s.contains("tencentmeeting") || s.contains("wemeet") || s.contains("腾讯会议") { return 0 }
        if s.contains("lark") || s.contains("feishu") || s.contains("飞书") || s.contains("teams") || s.contains("webex") { return 1 }
        if s.contains("iina") || s.contains("quicktime") || s.contains("xlplayer") || s.contains("chrome") || s.contains("safari") || s.contains("edge") { return 2 }
        return 5
    }

    func start(targetBundleID: String) async throws {
        await stop()

        guard let defaultOutUID = Self.fetchDefaultOutputDeviceUID(), !defaultOutUID.isEmpty else {
            throw NSError(domain: "SystemAudioCapturer", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "未检测到系统默认扬声器/耳机输出设备，无法建立系统音频时钟同步"
            ])
        }

        let allProcessObjects = Self.fetchCoreAudioProcessObjects()
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myBundle = Bundle.main.bundleIdentifier ?? "ai.zuihao.wallyvoice"

        let tapDesc: CATapDescription
        if targetBundleID == "__ALL_SYSTEM__" {
            let excludedIDs = allProcessObjects
                .filter { $0.pid == myPID || $0.bundleID == myBundle }
                .map(\.objectID)
            tapDesc = CATapDescription(monoGlobalTapButExcludeProcesses: excludedIDs)
        } else {
            let matchedIDs = allProcessObjects
                .filter { $0.bundleID == targetBundleID || $0.bundleID.hasPrefix(targetBundleID + ".") }
                .map(\.objectID)

            if matchedIDs.isEmpty {
                throw NSError(domain: "SystemAudioCapturer", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "所选应用当前尚未向系统输出声音。请先让该视频或会议播放声音，或将声音源设为「全系统会议与视频声音」。"
                ])
            }
            tapDesc = CATapDescription(monoMixdownOfProcesses: matchedIDs)
        }

        let tapUUID = UUID()
        tapDesc.uuid = tapUUID
        tapDesc.name = "WallyVoice System Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var createdTapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw NSError(domain: "SystemAudioCapturer", code: Int(tapStatus), userInfo: [
                NSLocalizedDescriptionKey: "无法创建系统音频 Tap (错误码 \(tapStatus))。请在「系统设置 › 隐私与安全性 › 录屏与系统录音」下方的「仅系统录音」中允许 WallyVoice。"
            ])
        }
        self.tapObjectID = createdTapID

        // 关键修复：将系统默认输出设备作为聚合设备的主时钟子设备 (MainSubDevice)，驱动 Tap 数据帧稳定流出
        let aggUID = "ai.zuihao.wallyvoice.aggtap.\(tapUUID.uuidString)"
        let subTapDict: [String: Any] = [
            kAudioSubTapUIDKey as String: tapUUID.uuidString,
            kAudioSubTapDriftCompensationKey as String: true
        ]
        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "WallyVoice Tap Bridge",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey as String: defaultOutUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceSubDeviceListKey as String: [
                [kAudioSubDeviceUIDKey as String: defaultOutUID]
            ],
            kAudioAggregateDeviceTapListKey as String: [subTapDict]
        ]

        var createdAggID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != AudioDeviceID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            self.tapObjectID = AudioObjectID(kAudioObjectUnknown)
            throw NSError(domain: "SystemAudioCapturer", code: Int(aggStatus), userInfo: [
                NSLocalizedDescriptionKey: "创建音频时钟桥接设备失败 (OSStatus \(aggStatus))"
            ])
        }
        self.aggregateDeviceID = createdAggID

        // 直接读取单声道 Tap 的原生采样率（通常为 48000Hz Float32 1ch）
        var tapASBD = AudioStreamBasicDescription()
        if !Self.readTapFormat(tapID: createdTapID, into: &tapASBD) {
            if !Self.readInputStreamFormat(deviceID: createdAggID, into: &tapASBD) {
                await stop()
                throw NSError(domain: "SystemAudioCapturer", code: -50, userInfo: [
                    NSLocalizedDescriptionKey: "无法读取系统音频 Tap 流格式"
                ])
            }
        }
        // 强制构造 1 声道 Float32 源格式，专取聚合设备最后一个输入 Buffer（即 Tap 声道，彻底隔离蓝牙耳麦自带输入声道）
        guard let monoTapFormat = AVAudioFormat(standardFormatWithSampleRate: tapASBD.mSampleRate, channels: 1),
              let audioConverter = AVAudioConverter(from: monoTapFormat, to: targetFormat) else {
            await stop()
            throw NSError(domain: "SystemAudioCapturer", code: -51, userInfo: [
                NSLocalizedDescriptionKey: "初始化 16kHz 音频重采样器失败"
            ])
        }
        self.converter = audioConverter
        let targetFmt = self.targetFormat

        var createdIOProc: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, createdAggID, audioQueue) { [weak self] _, inInputData, _, _, _ in
            guard let self = self, let conv = self.converter else { return }
            let srcABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let tapBuf = srcABL.last, let rawPtr = tapBuf.mData, tapBuf.mDataByteSize > 0 else {
                return
            }

            let chCount = max(1, Int(tapBuf.mNumberChannels))
            let totalFloats = Int(tapBuf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = AVAudioFrameCount(totalFloats / chCount)
            guard frameCount > 0,
                  let srcPCM = AVAudioPCMBuffer(pcmFormat: monoTapFormat, frameCapacity: frameCount),
                  let dstFloat = srcPCM.floatChannelData?[0] else {
                return
            }
            srcPCM.frameLength = frameCount

            let srcFloat = rawPtr.assumingMemoryBound(to: Float.self)
            if chCount == 1 {
                memcpy(dstFloat, srcFloat, Int(frameCount) * MemoryLayout<Float>.size)
            } else {
                for f in 0..<Int(frameCount) {
                    var sum: Float = 0
                    for c in 0..<chCount {
                        sum += srcFloat[f * chCount + c]
                    }
                    dstFloat[f] = sum / Float(chCount)
                }
            }

            let outCap = AVAudioFrameCount(Double(frameCount) * (16000.0 / monoTapFormat.sampleRate) + 64)
            guard let outPCM = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCap) else { return }

            var fed = false
            var convErr: NSError?
            conv.convert(to: outPCM, error: &convErr) { _, outState in
                if fed {
                    outState.pointee = .noDataNow
                    return nil
                }
                fed = true
                outState.pointee = .haveData
                return srcPCM
            }

            guard convErr == nil, outPCM.frameLength > 0, let i16 = outPCM.int16ChannelData?[0] else {
                return
            }

            let samples = Int(outPCM.frameLength)
            let pcmBytes = Data(bytes: i16, count: samples * 2)

            var sumSq: Float = 0
            let step = max(1, samples / 128)
            var cnt = 0
            var idx = 0
            while idx < samples {
                let norm = Float(i16[idx]) / 32768.0
                sumSq += norm * norm
                cnt += 1
                idx += step
            }
            let rawRMS = cnt > 0 ? sqrt(sumSq / Float(cnt)) : 0
            let uiLevel = min(1.0, rawRMS * 3.8)
            DispatchQueue.main.async { [weak self] in
                self?.onRemoteLevel?(uiLevel)
            }

            self.onPCM16kData?(pcmBytes, rawRMS)
        }

        guard ioStatus == noErr, let procID = createdIOProc else {
            await stop()
            throw NSError(domain: "SystemAudioCapturer", code: Int(ioStatus), userInfo: [
                NSLocalizedDescriptionKey: "注册系统音频回调失败 (OSStatus \(ioStatus))"
            ])
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(createdAggID, procID)
        if startStatus != noErr {
            await stop()
            throw NSError(domain: "SystemAudioCapturer", code: Int(startStatus), userInfo: [
                NSLocalizedDescriptionKey: "启动系统音频监听失败 (OSStatus \(startStatus))"
            ])
        }
    }

    func stop() async {
        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            if let procID = ioProcID {
                AudioDeviceStop(aggregateDeviceID, procID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        ioProcID = nil
        aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)

        if tapObjectID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapObjectID)
            tapObjectID = AudioObjectID(kAudioObjectUnknown)
        }
        converter = nil
    }

    private struct CoreAudioProcEntry {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String
    }

    private static func fetchDefaultOutputDeviceUID() -> String? {
        var devID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }

        var cfUID: Unmanaged<CFString>?
        var usz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &usz, &cfUID) == noErr,
              let uid = cfUID?.takeUnretainedValue() else {
            return nil
        }
        return uid as String
    }

    private static func fetchCoreAudioProcessObjects() -> [CoreAudioProcEntry] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objIDs) == noErr else {
            return []
        }

        var entries: [CoreAudioProcEntry] = []
        for oid in objIDs {
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            let _ = AudioObjectGetPropertyData(oid, &pidAddr, 0, nil, &pidSize, &pid)

            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfStr: Unmanaged<CFString>?
            var strSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bID = ""
            if AudioObjectGetPropertyData(oid, &bundleAddr, 0, nil, &strSize, &cfStr) == noErr,
               let val = cfStr?.takeUnretainedValue() {
                bID = val as String
            }
            entries.append(CoreAudioProcEntry(objectID: oid, pid: pid, bundleID: bID))
        }
        return entries
    }

    private static func readInputStreamFormat(deviceID: AudioDeviceID, into asbd: inout AudioStreamBasicDescription) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd) == noErr && asbd.mSampleRate > 0
    }

    private static func readTapFormat(tapID: AudioObjectID, into asbd: inout AudioStreamBasicDescription) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd) == noErr && asbd.mSampleRate > 0
    }
}
