import Foundation

enum LiveStreamASREvent {
    /// 句子进行中：英文实时上屏并根据后续上下文动态自我修正
    case partial(text: String, wordCount: Int)
    /// 整句定稿：遇到句末标点+后续上文稳定确认，或出现自然停顿，提交本句做精准完整翻译
    case committed(finalText: String)
}

/// 同频实时滚动语音识别引擎（无阻塞滑动窗口 + 上下文自我修正 + 双进程零间隙无缝切句）
/// 专为连续英文视频、电影、演讲与会议发言设计：
/// 1. 每 420ms 输出一次带上下文纠错的实时英文（如先出 "Arch" 随后自动修正为 "architecture"）
/// 2. 利用 token 级时间戳检测已稳定的句号/问号/感叹号或自然气口，将已完成句子定稿并把尾音无缝接力给预热好的备用进程，永不卡死或漏词
final class LiveRollingASR {
    private let language: String
    private let intervalMs: Int
    private let onEvent: (LiveStreamASREvent) -> Void
    private let onError: (String) -> Void

    private let queue = DispatchQueue(label: "ai.zuihao.wallyvoice.rollingasr")
    private var activeWorker: ColiWorker?
    private var standbyWorker: ColiWorker?
    private var isRunning = false

    private var windowPCM = Data()
    private var hasSpeechInWindow = false
    private var quietDurationSec: Double = 0.0
    private var latestPartialText: String = ""

    init(language: String = "en", intervalMs: Int = 420, onEvent: @escaping (LiveStreamASREvent) -> Void, onError: @escaping (String) -> Void) {
        self.language = language
        self.intervalMs = intervalMs
        self.onEvent = onEvent
        self.onError = onError
    }

    func start() throws {
        stop()
        isRunning = true
        let primary = try spawnWorker()
        let backup = try? spawnWorker()
        queue.sync {
            self.activeWorker = primary
            self.standbyWorker = backup
            self.windowPCM.removeAll(keepingCapacity: true)
            self.hasSpeechInWindow = false
            self.quietDurationSec = 0
            self.latestPartialText = ""
        }
    }

    func stop() {
        isRunning = false
        queue.sync {
            activeWorker?.terminate()
            standbyWorker?.terminate()
            activeWorker = nil
            standbyWorker = nil
            windowPCM.removeAll()
            hasSpeechInWindow = false
            quietDurationSec = 0
            latestPartialText = ""
        }
    }

    /// 喂入 16kHz 单声道 s16le PCM 数据及当前块原始 RMS 电平
    func feedPCM(_ data: Data, rms: Float) {
        guard isRunning, !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self = self, self.isRunning else { return }
            let chunkSec = Double(data.count) / 32000.0
            let isVoiced = rms >= 0.008

            // 若当前窗口尚无任何人声且处于静音，仅保留最近 0.25 秒预卷缓冲（pre-roll），避免空跑识别浪费算力
            if !self.hasSpeechInWindow && !isVoiced {
                self.windowPCM.append(data)
                let maxPreRollBytes = 8000 // 0.25s * 32000 bytes/s
                if self.windowPCM.count > maxPreRollBytes {
                    self.windowPCM.removeFirst(self.windowPCM.count - maxPreRollBytes)
                }
                return
            }

            if isVoiced {
                if !self.hasSpeechInWindow {
                    self.hasSpeechInWindow = true
                    // 将预卷缓冲一并推入当前识别进程，确保句首辅音不丢失
                    if !self.windowPCM.isEmpty {
                        self.activeWorker?.writePCM(self.windowPCM)
                    }
                }
                self.quietDurationSec = 0
            } else {
                self.quietDurationSec += chunkSec
            }

            self.windowPCM.append(data)
            self.activeWorker?.writePCM(data)

            let windowSec = Double(self.windowPCM.count) / 32000.0
            // 自然停顿切句：已说话且出现 >= 0.72 秒明显气口停顿
            if self.hasSpeechInWindow && self.quietDurationSec >= 0.72 && windowSec >= 1.0 && !self.latestPartialText.isEmpty {
                let committedText = self.latestPartialText
                self.rotateWindow(carryOverPCM: Data(), initialNextPartial: nil)
                DispatchQueue.main.async {
                    self.onEvent(.committed(finalText: committedText))
                }
            } else if windowSec >= 15.0 && !self.latestPartialText.isEmpty {
                // 超长无标点连续语流兜底安全轮转（保留末尾 0.6s 衔接）
                let tailBytes = min(self.windowPCM.count, 19200)
                let tailPCM = self.windowPCM.suffix(tailBytes)
                let committedText = self.latestPartialText
                self.rotateWindow(carryOverPCM: Data(tailPCM), initialNextPartial: nil)
                DispatchQueue.main.async {
                    self.onEvent(.committed(finalText: committedText))
                }
            }
        }
    }

    private func handleWorkerJSON(workerID: UUID, text: String, tokens: [String], timestamps: [Double]) {
        queue.async { [weak self] in
            guard let self = self, self.isRunning, self.activeWorker?.id == workerID else { return }
            let cleaned = Self.cleanSenseVoiceText(text)
            guard !cleaned.isEmpty else { return }

            // 检查是否可以在已稳定的句号/问号/感叹号（或长句逗号）处无缝拆出第一句
            let windowSec = Double(self.windowPCM.count) / 32000.0
            if let split = Self.findStableSentenceSplit(tokens: tokens, timestamps: timestamps, windowSec: windowSec) {
                let firstSentence = Self.cleanSenseVoiceText(split.firstSentence)
                let remainder = Self.cleanSenseVoiceText(split.remainder)
                if !firstSentence.isEmpty {
                    let byteOffset = min(self.windowPCM.count & ~1, max(0, Int(split.splitTimeSec * 16000.0) * 2))
                    let tailPCM = byteOffset < self.windowPCM.count ? Data(self.windowPCM.subdata(in: byteOffset..<self.windowPCM.count)) : Data()

                    self.rotateWindow(carryOverPCM: tailPCM, initialNextPartial: remainder.isEmpty ? nil : remainder)
                    DispatchQueue.main.async {
                        self.onEvent(.committed(finalText: firstSentence))
                        if !remainder.isEmpty {
                            let wc = remainder.split(whereSeparator: \.isWhitespace).count
                            self.onEvent(.partial(text: remainder, wordCount: wc))
                        }
                    }
                    return
                }
            }

            self.latestPartialText = cleaned
            let wc = cleaned.split(whereSeparator: \.isWhitespace).count
            DispatchQueue.main.async {
                self.onEvent(.partial(text: cleaned, wordCount: wc))
            }
        }
    }

    private func rotateWindow(carryOverPCM: Data, initialNextPartial: String?) {
        let old = activeWorker
        old?.terminate()

        if let readyBackup = standbyWorker {
            activeWorker = readyBackup
        } else {
            activeWorker = try? spawnWorker()
        }
        standbyWorker = try? spawnWorker()

        windowPCM = carryOverPCM
        hasSpeechInWindow = !carryOverPCM.isEmpty
        quietDurationSec = 0
        latestPartialText = initialNextPartial ?? ""

        if !carryOverPCM.isEmpty {
            activeWorker?.writePCM(carryOverPCM)
        }
    }

    private struct SentenceSplitPoint {
        let firstSentence: String
        let remainder: String
        let splitTimeSec: Double
    }

    /// 当句末标点 `.` / `?` / `!`（或 >7.5s 时的 `,`）之后已经出现至少 5 个后续 token（约 1.2s 右上下文），
    /// 说明前半句已完成上下文纠错定稿，可精准剥离前半句并保留后半句音频继续滚动
    private static func findStableSentenceSplit(tokens: [String], timestamps: [Double], windowSec: Double) -> SentenceSplitPoint? {
        guard tokens.count == timestamps.count, tokens.count >= 10 else { return nil }
        let strongEndings: Set<String> = [".", "?", "!", "。", "？", "！"]
        let clauseEndings: Set<String> = [",", ";", "，", "；"]

        for i in 3..<(tokens.count - 5) {
            let tok = tokens[i].trimmingCharacters(in: .whitespaces)
            let t = timestamps[i]
            let isStrong = strongEndings.contains(tok) && t >= 1.6
            let isLongClause = windowSec >= 7.5 && clauseEndings.contains(tok) && t >= 4.2

            if isStrong || isLongClause {
                let tailTokens = tokens[(i + 1)...]
                let nonEmptyTail = tailTokens.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                guard nonEmptyTail.count >= 5 else { continue }

                let s1 = tokens[0...i].joined()
                let s2 = tokens[(i + 1)...].joined()
                let nextTokenStart = timestamps[i + 1]
                let splitT = max(t, (t + nextTokenStart) * 0.5)
                return SentenceSplitPoint(firstSentence: s1, remainder: s2, splitTimeSec: splitT)
            }
        }
        return nil
    }

    private func spawnWorker() throws -> ColiWorker {
        let workerID = UUID()
        let worker = try ColiWorker(id: workerID, language: language, intervalMs: intervalMs) { [weak self] text, tokens, timestamps in
            self?.handleWorkerJSON(workerID: workerID, text: text, tokens: tokens, timestamps: timestamps)
        }
        return worker
    }

    static func cleanSenseVoiceText(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]+\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 对按住 Option 录完的整段完整中文 WAV 做一次性高精度识别
    static func transcribeCompleteWAV(_ wavURL: URL) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/coli")
                proc.arguments = ["asr", wavURL.path]
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let raw = String(data: data, encoding: .utf8) ?? ""
                    let cleaned = cleanSenseVoiceText(raw)
                    cont.resume(returning: cleaned.isEmpty ? nil : cleaned)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}

/// 单个底层 `coli asr-stream` 子进程封装
private final class ColiWorker {
    let id: UUID
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private var stdoutBuffer = Data()
    private var terminated = false

    init(id: UUID, language: String, intervalMs: Int, onResult: @escaping (String, [String], [Double]) -> Void) throws {
        self.id = id
        let coliPath = ["/opt/homebrew/bin/coli", "/usr/local/bin/coli"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? "/opt/homebrew/bin/coli"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: coliPath)
        proc.arguments = ["asr-stream", "-j", "--language", language, "--asr-interval-ms", "\(intervalMs)"]

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = Pipe()

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self = self, !self.terminated else { return }
            self.stdoutBuffer.append(chunk)
            let nl = UInt8(ascii: "\n")
            while let idx = self.stdoutBuffer.firstIndex(of: nl) {
                let lineData = self.stdoutBuffer.subdata(in: 0..<idx)
                self.stdoutBuffer.removeSubrange(0...idx)
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let text = obj["text"] as? String else {
                    continue
                }
                let tokens = (obj["tokens"] as? [String]) ?? []
                let rawTS = (obj["timestamps"] as? [NSNumber]) ?? []
                let timestamps = rawTS.map(\.doubleValue)
                onResult(text, tokens, timestamps)
            }
        }

        try proc.run()
    }

    func writePCM(_ data: Data) {
        guard !terminated, process.isRunning else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func terminate() {
        guard !terminated else { return }
        terminated = true
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
    }
}
