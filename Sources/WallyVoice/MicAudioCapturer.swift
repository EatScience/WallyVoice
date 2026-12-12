import Foundation
import AVFoundation
import CoreMedia

/// 独立绑定指定物理麦克风（避免误采 BlackHole），输出 16kHz 单声道 Int16 PCM 流，同时支持录制 24kHz 音色样本
final class MicAudioCapturer: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var onPCM16kData: ((Data) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    private var session: AVCaptureSession?
    private let captureQueue = DispatchQueue(label: "ai.wallyvoice.mic.capture")

    // 录制参考音色样本专用缓冲（16kHz Int16 PCM，结束时写成标准 WAV）
    private let sampleLock = NSLock()
    private var isRecordingSample = false
    private var recordedSamplePCM = Data()

    func start(microphone: AVCaptureDevice?) throws {
        stop()

        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()

        let device: AVCaptureDevice
        if let mic = microphone {
            device = mic
        } else if let def = AVCaptureDevice.default(for: .audio) {
            device = def
        } else {
            throw NSError(domain: "MicAudioCapturer", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "未检测到可用的物理麦克风"
            ])
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else {
            throw NSError(domain: "MicAudioCapturer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "无法绑定麦克风输入设备：\(device.localizedName)"
            ])
        }
        captureSession.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)

        guard captureSession.canAddOutput(output) else {
            throw NSError(domain: "MicAudioCapturer", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "无法配置麦克风 16kHz PCM 输出管线"
            ])
        }
        captureSession.addOutput(output)
        captureSession.commitConfiguration()
        captureSession.startRunning()
        self.session = captureSession
    }

    func stop() {
        if let s = session, s.isRunning {
            s.stopRunning()
        }
        session = nil
    }

    func beginVoiceSampleRecording() {
        sampleLock.lock()
        recordedSamplePCM.removeAll(keepingCapacity: true)
        isRecordingSample = true
        sampleLock.unlock()
    }

    func finishVoiceSampleRecording(saveTo destWAV: URL) throws -> Double {
        sampleLock.lock()
        isRecordingSample = false
        let pcm = recordedSamplePCM
        recordedSamplePCM.removeAll()
        sampleLock.unlock()

        let durationSec = Double(pcm.count) / (16000.0 * 2.0)
        guard durationSec >= 1.5 else {
            throw NSError(domain: "MicAudioCapturer", code: 422, userInfo: [
                NSLocalizedDescriptionKey: "录音时长过短（仅 \(String(format: "%.1f", durationSec)) 秒），请至少朗读 4～8 秒"
            ])
        }

        try Self.writeWAV16kMonoInt16(pcmData: pcm, to: destWAV)
        return durationSec
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }
        let length = CMBlockBufferGetDataLength(blockBuf)
        guard length > 0 else { return }

        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuf, atOffset: 0, dataLength: length, destination: base)
        }
        guard status == kCMBlockBufferNoErr else { return }

        // 计算实时音量电平
        let rms = Self.computeRMS(pcm16Data: data)
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevel?(rms)
        }

        sampleLock.lock()
        let rec = isRecordingSample
        if rec {
            recordedSamplePCM.append(data)
        }
        sampleLock.unlock()

        if !rec {
            onPCM16kData?(data)
        }
    }

    private static func computeRMS(pcm16Data: Data) -> Float {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSq: Float = 0
        pcm16Data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            let strideStep = max(1, sampleCount / 128)
            var counted = 0
            var i = 0
            while i < sampleCount {
                let norm = Float(ptr[i]) / 32768.0
                sumSq += norm * norm
                counted += 1
                i += strideStep
            }
            if counted > 0 {
                sumSq /= Float(counted)
            }
        }
        return min(1.0, sqrt(sumSq) * 3.2)
    }

    static func writeWAV16kMonoInt16(pcmData: Data, to url: URL) throws {
        var header = Data()
        let sampleRate: UInt32 = 16000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        header.append("RIFF".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: chunkSize.littleEndian) { Data($0) })
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        let subchunk1Size: UInt32 = 16
        let audioFormat: UInt16 = 1
        header.append(withUnsafeBytes(of: subchunk1Size.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: audioFormat.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: channels.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        header.append("data".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })

        var wav = header
        wav.append(pcmData)
        try wav.write(to: url, options: .atomic)
    }
}
