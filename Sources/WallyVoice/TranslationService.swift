import Foundation

enum TranslationDirection {
    case enToZhDraft // 对方英文句子进行到一半时的渐进中文意群预览
    case enToZhFinal // 对方英文整句定稿后的完整精准中文翻译
    case zhToEnAccurate // 我按住 Option 说完中文后的深度精准达意英文重构
}

/// 双模翻译服务：支持自动托管本机 Metal 加速 llama-server (gemma-3-4b) 与任意云端 OpenAI 兼容 API
final class TranslationService: ObservableObject {
    @Published var localServerStatus: String = "未启动"
    @Published var isLocalServerReady: Bool = false
    @Published var lastLatencyMs: Int = 0

    private var llamaProcess: Process?

    static let builtInLlamaServer = "/Users/green/Library/Application Support/LocModel/engines/b12418-metal/llama-b12418/llama-server"
    static var builtInLocalGGUF: String {
        let hfPattern = NSHomeDirectory() + "/.cache/huggingface/hub/models--ggml-org--gemma-3-4b-it-GGUF/snapshots"
        if let snaps = try? FileManager.default.contentsOfDirectory(atPath: hfPattern) {
            for s in snaps.sorted().reversed() {
                let candidate = "\(hfPattern)/\(s)/gemma-3-4b-it-Q4_K_M.gguf"
                if FileManager.default.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }
        let fallback = NSHomeDirectory() + "/Downloads/gemma-4-12B-it-Q4_K_M.gguf"
        return fallback
    }

    func ensureLocalServerRunningIfNeeded(settings: AppSettings) async {
        guard settings.translationMode == .localEngine, settings.autoManageLocalLlamaServer else {
            return
        }

        if await checkEndpointAlive(baseURL: settings.localLLMBaseURL) {
            await MainActor.run {
                self.isLocalServerReady = true
                self.localServerStatus = "本地模型已就绪"
            }
            return
        }

        guard FileManager.default.isExecutableFile(atPath: Self.builtInLlamaServer),
              FileManager.default.fileExists(atPath: Self.builtInLocalGGUF) else {
            await MainActor.run {
                self.isLocalServerReady = false
                self.localServerStatus = "未找到内置 GGUF 模型，请检查本地端点或切换云端 API"
            }
            return
        }

        await MainActor.run {
            self.localServerStatus = "正在拉起本地 Metal 翻译模型 (Gemma-3-4B)…"
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.builtInLlamaServer)
        proc.arguments = [
            "-m", Self.builtInLocalGGUF,
            "--host", "127.0.0.1",
            "--port", "18686",
            "-ngl", "99",
            "-c", "2048"
        ]
        var env = ProcessInfo.processInfo.environment
        let engineDir = (Self.builtInLlamaServer as NSString).deletingLastPathComponent
        env["DYLD_LIBRARY_PATH"] = engineDir
        proc.environment = env
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()

        do {
            try proc.run()
            self.llamaProcess = proc
        } catch {
            await MainActor.run {
                self.isLocalServerReady = false
                self.localServerStatus = "本地引擎启动失败：\(error.localizedDescription)"
            }
            return
        }

        // 轮询等待健康检查就绪（最多 20 秒）
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await checkEndpointAlive(baseURL: settings.localLLMBaseURL) {
                await MainActor.run {
                    self.isLocalServerReady = true
                    self.localServerStatus = "本地 Gemma-3-4B (Metal) 运行中"
                }
                return
            }
        }

        await MainActor.run {
            self.isLocalServerReady = false
            self.localServerStatus = "本地模型响应超时"
        }
    }

    func stopLocalServer() {
        if let proc = llamaProcess, proc.isRunning {
            proc.terminate()
        }
        llamaProcess = nil
        DispatchQueue.main.async {
            self.isLocalServerReady = false
            self.localServerStatus = "已停止（释放内存）"
        }
    }

    private func checkEndpointAlive(baseURL: String) async -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rootBase = trimmed.hasSuffix("/v1") ? String(trimmed.dropLast(3)) : trimmed
        guard let url = URL(string: "\(rootBase)/health") ?? URL(string: "\(trimmed)/models") else {
            return false
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            return true
        }
        return false
    }

    func translate(text: String, direction: TranslationDirection, settings: AppSettings) async throws -> String {
        let cleanInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanInput.isEmpty else { return "" }

        let t0 = Date()
        let isCloud = (settings.translationMode == .cloudAPI)

        if !isCloud && settings.autoManageLocalLlamaServer && !isLocalServerReady {
            await ensureLocalServerRunningIfNeeded(settings: settings)
        }

        let baseURL = (isCloud ? settings.cloudBaseURL : settings.localLLMBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let model = isCloud ? settings.cloudModel : settings.localLLMModelName

        if isCloud && settings.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NSError(domain: "TranslationService", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "当前处于「云端 API」模式，但尚未填写 API Key（可先切回「本地模型」或前往设置填入 Key）"
            ])
        }

        guard let endpoint = URL(string: "\(baseURL)/chat/completions") else {
            throw NSError(domain: "TranslationService", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "无效的模型接口地址：\(baseURL)"
            ])
        }

        let glossaryHint = settings.glossaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let contextHint = settings.meetingContextPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        let systemPrompt: String
        switch direction {
        case .enToZhDraft:
            systemPrompt = """
            你是同声传译员。输入是发言人正在讲的半句英文，请结合上下文给出自然流畅的简体中文渐进译文（若句尾词尚不完整，顺畅译出已表达的意群即可）。
            只输出中文译文，不要解释、引号或省略号说明。
            \(contextHint.isEmpty ? "" : "背景：\(contextHint)")
            \(glossaryHint.isEmpty ? "" : "术语：\n\(glossaryHint)")
            """
        case .enToZhFinal:
            systemPrompt = """
            你是资深同声传译员。将输入的整句英文准确、地道、符合中文母语习惯地译为简体中文。
            要求：只输出中文译文正文，严禁输出任何解释、注音或引号。
            \(contextHint.isEmpty ? "" : "会议背景：\(contextHint)")
            \(glossaryHint.isEmpty ? "" : "术语对照：\n\(glossaryHint)")
            """
        case .zhToEnAccurate:
            systemPrompt = """
            You are an expert executive interpreter helping a Chinese speaker communicate clearly in an international meeting or interview.
            Carefully understand the speaker's true intent in Chinese (smoothing out any spoken hesitations, repetitions, or informal phrasing) and express it in clear, natural, accurate, idiomatic spoken English so remote listeners understand 100% accurately.
            Output ONLY the spoken English sentences. Do NOT include quotes, bullet points, or explanations.
            \(contextHint.isEmpty ? "" : "Context: \(contextHint)")
            \(glossaryHint.isEmpty ? "" : "Glossary:\n\(glossaryHint)")
            """
        }

        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": cleanInput]
            ],
            "temperature": 0.2,
            "max_tokens": 256,
            "stream": false
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = isCloud ? 15.0 : 20.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if isCloud {
            req.setValue("Bearer \(settings.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let errBody = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "TranslationService", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "翻译接口报错 (\(http.statusCode))：\(errBody.prefix(160))"
            ])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let msg = first["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw NSError(domain: "TranslationService", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "解析模型译文失败"
            ])
        }

        let cleaned = content
            .replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))

        let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
        await MainActor.run {
            self.lastLatencyMs = elapsed
        }
        return cleaned
    }
}
