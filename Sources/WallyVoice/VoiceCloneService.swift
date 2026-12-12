import Foundation

struct SynthesisOutcome {
    let audioURL: URL
    let elapsedMs: Int
    let cloned: Bool
}

/// 管理本地 MLX 零样本音色克隆守护进程（Qwen3-TTS-1.7B / VoxCPM2）与系统极速语音回退
final class VoiceCloneService: ObservableObject {
    @Published var daemonStatus: String = "待机"
    @Published var isWarmingUp: Bool = false
    @Published var isModelWarm: Bool = false

    private var daemonProcess: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stdoutBuffer = Data()

    private let lock = NSLock()
    private var pendingContinuations: [String: CheckedContinuation<[String: Any], Error>] = [:]

    static let pythonBin: String = {
        let candidates = [
            "/Users/green/.gemini/antigravity/scratch/WallyVoice/.venv/bin/python",
            "/Users/green/tools/wally-speech/.venv/bin/python"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? "/usr/bin/python3"
    }()

    static var daemonScriptPath: String {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("backend/voice_daemon.py").path,
           FileManager.default.fileExists(atPath: bundled) {
            return bundled
        }
        return "/Users/green/.gemini/antigravity/scratch/WallyVoice/backend/voice_daemon.py"
    }

    func ensureDaemonStarted() throws {
        if let p = daemonProcess, p.isRunning { return }

        guard FileManager.default.fileExists(atPath: Self.daemonScriptPath) else {
            throw NSError(domain: "VoiceCloneService", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "未找到音色克隆脚本：\(Self.daemonScriptPath)"
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.pythonBin)
        proc.arguments = [Self.daemonScriptPath]

        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            self?.handleDaemonStdout(chunk)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let _ = handle.availableData
        }

        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.isModelWarm = false
                self?.daemonStatus = "守护进程已停止"
            }
        }

        try proc.run()
        self.daemonProcess = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        DispatchQueue.main.async {
            self.daemonStatus = "本地 MLX 守护进程已连接"
        }
    }

    func warmupModel(mode: VoiceOutputMode) async {
        guard mode == .localVoiceClone || mode == .localVoxCPM2 else { return }
        await MainActor.run {
            self.isWarmingUp = true
            self.daemonStatus = "正在将音色克隆模型预热至 M2 Pro GPU…"
        }
        do {
            try ensureDaemonStarted()
            let resp = try await sendRequest([
                "cmd": "warmup",
                "engine": mode.rawValue
            ])
            let ms = (resp["elapsed_ms"] as? Int) ?? 0
            await MainActor.run {
                self.isWarmingUp = false
                self.isModelWarm = true
                self.daemonStatus = "音色模型已常驻就绪 (预热 \(String(format: "%.1f", Double(ms) / 1000.0))s)"
            }
        } catch {
            await MainActor.run {
                self.isWarmingUp = false
                self.daemonStatus = "预热失败：\(error.localizedDescription)"
            }
        }
    }

    func synthesizeEnglish(text: String, settings: AppSettings, saveDir: URL? = nil) async throws -> SynthesisOutcome {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            throw NSError(domain: "VoiceCloneService", code: 400, userInfo: [NSLocalizedDescriptionKey: "合成文本为空"])
        }

        let targetDir = saveDir ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        if settings.voiceMode == .systemFast {
            return try await synthesizeViaSystemColi(text: cleanText, voice: settings.systemVoiceName, targetDir: targetDir)
        }

        try ensureDaemonStarted()
        let outURL = targetDir.appendingPathComponent("wv_\(UUID().uuidString.prefix(8)).wav")

        var payload: [String: Any] = [
            "cmd": "synthesize",
            "engine": settings.voiceMode.rawValue,
            "text": cleanText,
            "out_wav": outURL.path
        ]
        if !settings.voiceSamplePath.isEmpty && FileManager.default.fileExists(atPath: settings.voiceSamplePath) {
            payload["ref_audio"] = settings.voiceSamplePath
            payload["ref_text"] = settings.voiceSampleTranscript
        }

        let resp = try await sendRequest(payload)
        guard (resp["ok"] as? Bool) == true else {
            let errMsg = (resp["error"] as? String) ?? "未知音色克隆错误"
            throw NSError(domain: "VoiceCloneService", code: 500, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        let ms = (resp["elapsed_ms"] as? Int) ?? 0
        let cloned = (resp["cloned"] as? Bool) ?? false
        await MainActor.run {
            self.isModelWarm = true
            self.daemonStatus = cloned ? "本地音色克隆播报就绪 (\(ms)ms)" : "本地神经语音播报就绪 (\(ms)ms)"
        }
        return SynthesisOutcome(audioURL: outURL, elapsedMs: ms, cloned: cloned)
    }

    private func synthesizeViaSystemColi(text: String, voice: String, targetDir: URL) async throws -> SynthesisOutcome {
        let t0 = Date()
        let outURL = targetDir.appendingPathComponent("wv_sys_\(UUID().uuidString.prefix(8)).aiff")
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/coli")
                proc.arguments = ["tts", "-v", voice.isEmpty ? "Samantha" : voice, "-o", outURL.path, text]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    if proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: outURL.path) {
                        cont.resume(returning: SynthesisOutcome(audioURL: outURL, elapsedMs: ms, cloned: false))
                    } else {
                        cont.resume(throwing: NSError(domain: "VoiceCloneService", code: 502, userInfo: [
                            NSLocalizedDescriptionKey: "系统语音合成失败"
                        ]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 使用本机 `coli asr` 自动识别用户录制或导入的声音样本文字，确保零样本音色克隆对齐精准
    func autoTranscribeVoiceSample(audioURL: URL) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/coli")
                proc.arguments = ["asr", audioURL.path]
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let raw = String(data: data, encoding: .utf8)?
                        .replacingOccurrences(of: "<\\|[^|]+\\|>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    cont.resume(returning: (raw?.isEmpty == false) ? raw : nil)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    func shutdown() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = daemonProcess, proc.isRunning {
            proc.terminate()
        }
        daemonProcess = nil
    }

    private func sendRequest(_ dict: [String: Any]) async throws -> [String: Any] {
        let reqID = UUID().uuidString
        var payload = dict
        payload["id"] = reqID
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        var lineData = jsonData
        lineData.append(UInt8(ascii: "\n"))

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            lock.lock()
            pendingContinuations[reqID] = cont
            lock.unlock()

            guard let handle = stdinPipe?.fileHandleForWriting else {
                lock.lock()
                pendingContinuations.removeValue(forKey: reqID)
                lock.unlock()
                cont.resume(throwing: NSError(domain: "VoiceCloneService", code: 503, userInfo: [
                    NSLocalizedDescriptionKey: "音色守护进程输入管道未就绪"
                ]))
                return
            }

            do {
                try handle.write(contentsOf: lineData)
            } catch {
                lock.lock()
                pendingContinuations.removeValue(forKey: reqID)
                lock.unlock()
                cont.resume(throwing: error)
            }
        }
    }

    private func handleDaemonStdout(_ chunk: Data) {
        stdoutBuffer.append(chunk)
        let nl = UInt8(ascii: "\n")
        while let idx = stdoutBuffer.firstIndex(of: nl) {
            let lineData = stdoutBuffer.subdata(in: 0..<idx)
            stdoutBuffer.removeSubrange(0...idx)
            guard !lineData.isEmpty,
                  let firstByte = lineData.first,
                  firstByte == UInt8(ascii: "{"),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            if let reqID = obj["id"] as? String {
                lock.lock()
                let cont = pendingContinuations.removeValue(forKey: reqID)
                lock.unlock()
                cont?.resume(returning: obj)
            }
        }
    }
}
