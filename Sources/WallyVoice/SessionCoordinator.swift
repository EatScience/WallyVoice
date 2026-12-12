import Foundation
import AVFoundation
import SwiftUI

/// 核心会话协调器（v0.2 同声传译升级版）：
/// 1. 对方讲英文：420ms 同频上屏并随上下文动态纠错 + 句子过半渐进中文预览 + 整句定稿精准翻译
/// 2. 我讲中文：全局按住左/右 Option (⌥) 键录完整段话 -> 松手后高精度完整识别 + 深度达意英译 + 克隆音色播报
@MainActor
final class SessionCoordinator: ObservableObject {
    @Published var settings: AppSettings = AppSettings.load() {
        didSet {
            settings.save()
            syncPTTMonitorState()
        }
    }
    @Published var turns: [SubtitleTurn] = []
    @Published var isSessionRunning: Bool = false
    @Published var isHoldingPTT: Bool = false
    @Published var statusBanner: String = "就绪 · 点击「开始同传」即可捕获视频/会议英文，按住左/右 ⌥ Option 键说中文"
    @Published var errorAlertMessage: String? = nil

    @Published var remoteAudioLevel: Float = 0.0
    @Published var myMicLevel: Float = 0.0
    @Published var runningApps: [RunningMeetingApp] = []
    @Published var savedSessions: [SavedSessionSummary] = []

    @Published var isRecordingVoiceSample: Bool = false
    @Published var voiceSampleStatusText: String = ""

    let audioDevices = AudioDeviceManager()
    let translator = TranslationService()
    let voiceCloner = VoiceCloneService()

    private let systemCapturer = SystemAudioCapturer()
    private let micCapturer = MicAudioCapturer()
    private let pttMonitor = PushToTalkMonitor()

    private var remoteRollingASR: LiveRollingASR?
    private var autoMicRollingASR: LiveRollingASR?
    private var pttLivePreviewASR: LiveRollingASR?

    // 对方英文实时活动气泡状态
    private var activeRemoteTurnID: UUID?
    private var lastDraftWordCount: Int = 0
    private var isDraftTranslating: Bool = false

    // 我方按住 Option 说话缓冲状态
    private var activePTTTurnID: UUID?
    private var pttHoldStart: Date?
    private var pttPCMBuffer = Data()
    private var pttLatestPreviewText: String = ""

    private var currentSessionFolder: URL?
    private var speechQueue: [(UUID, String)] = []
    private var isProcessingSpeechQueue = false

    init() {
        setupCallbacks()
        refreshEnvironment()
    }

    private func setupCallbacks() {
        systemCapturer.onRemoteLevel = { [weak self] lvl in
            self?.remoteAudioLevel = lvl
        }
        systemCapturer.onStreamError = { [weak self] msg in
            self?.statusBanner = msg
        }
        micCapturer.onAudioLevel = { [weak self] lvl in
            guard let self = self else { return }
            if self.isRecordingVoiceSample || self.isHoldingPTT || self.settings.micTriggerMode == .autoContinuous {
                self.myMicLevel = lvl
            } else {
                self.myMicLevel = 0
            }
        }

        pttMonitor.onPressStart = { [weak self] in
            Task { @MainActor in
                self?.beginPTTSpeaking()
            }
        }
        pttMonitor.onReleaseFinish = { [weak self] in
            Task { @MainActor in
                self?.finishPTTSpeaking(cancelled: false)
            }
        }
        pttMonitor.onComboCancel = { [weak self] in
            Task { @MainActor in
                self?.finishPTTSpeaking(cancelled: true)
            }
        }
    }

    private func syncPTTMonitorState() {
        if isSessionRunning && settings.captureMyMic && settings.micTriggerMode == .pushToTalkOption {
            pttMonitor.start()
        } else {
            pttMonitor.stop()
            if isHoldingPTT {
                finishPTTSpeaking(cancelled: true)
            }
        }
    }

    func refreshEnvironment() {
        audioDevices.refreshDevices()
        loadSavedSessions()
        Task {
            let apps = await SystemAudioCapturer.listAudioCapableApps()
            self.runningApps = apps
        }
        if !settings.voiceSamplePath.isEmpty && FileManager.default.fileExists(atPath: settings.voiceSamplePath) {
            voiceSampleStatusText = "已绑定专属音色样本"
        } else {
            voiceSampleStatusText = "尚未录制音色样本（可在「我的音色克隆」录制 6 秒本人声音）"
        }
    }

    func selectedMicrophoneDevice() -> AVCaptureDevice? {
        if !settings.selectedMicUID.isEmpty,
           let matched = audioDevices.avCaptureMicrophones.first(where: { $0.uniqueID == settings.selectedMicUID }) {
            return matched
        }
        return audioDevices.avCaptureMicrophones.first(where: {
            !$0.localizedName.lowercased().contains("blackhole")
        }) ?? audioDevices.avCaptureMicrophones.first
    }

    func toggleSession() {
        if isSessionRunning {
            Task { await stopSession() }
        } else {
            Task { await startSession() }
        }
    }

    func startSession() async {
        guard !isSessionRunning else { return }

        let micDev = selectedMicrophoneDevice()
        if settings.captureMyMic && settings.voiceMode != .muteVoice {
            if audioDevices.hasLoopbackFeedbackRisk(micDevice: micDev, targetOutputName: settings.selectedOutputDeviceName) {
                errorAlertMessage = "防回灌拦截：你的麦克风与译声输出设备不能同时为 BlackHole，请选择真实的耳机或内置麦克风！"
                return
            }
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let folder = AppSettings.sessionsDir.appendingPathComponent("session-\(fmt.string(from: Date()))", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        currentSessionFolder = folder

        statusBanner = "正在启动同频流式识别与翻译引擎…"

        if settings.translationMode == .localEngine {
            Task { await translator.ensureLocalServerRunningIfNeeded(settings: settings) }
        }
        if settings.captureMyMic && (settings.voiceMode == .localVoiceClone || settings.voiceMode == .localVoxCPM2) && !voiceCloner.isModelWarm {
            Task { await voiceCloner.warmupModel(mode: settings.voiceMode) }
        }

        do {
            if settings.captureRemoteAudio {
                let rASR = LiveRollingASR(language: "en", intervalMs: 420) { [weak self] ev in
                    Task { @MainActor in
                        self?.handleRemoteASREvent(ev)
                    }
                } onError: { [weak self] err in
                    Task { @MainActor in self?.statusBanner = err }
                }
                try rASR.start()
                self.remoteRollingASR = rASR

                systemCapturer.onPCM16kData = { [weak rASR] data, rawRMS in
                    rASR?.feedPCM(data, rms: rawRMS)
                }
                try await systemCapturer.start(targetBundleID: settings.targetAppBundleID)
            }

            if settings.captureMyMic {
                if settings.micTriggerMode == .autoContinuous {
                    let mASR = LiveRollingASR(language: "zh", intervalMs: 500) { [weak self] ev in
                        Task { @MainActor in
                            if case .committed(let zh) = ev {
                                self?.submitAccurateChineseForEnglishSpeech(zh, existingTurnID: nil)
                            }
                        }
                    } onError: { _ in }
                    try mASR.start()
                    self.autoMicRollingASR = mASR
                }

                micCapturer.onPCM16kData = { [weak self] data in
                    guard let self = self else { return }
                    Task { @MainActor in
                        if self.settings.micTriggerMode == .pushToTalkOption {
                            if self.isHoldingPTT {
                                self.pttPCMBuffer.append(data)
                                self.pttLivePreviewASR?.feedPCM(data, rms: 0.08)
                            }
                        } else {
                            self.autoMicRollingASR?.feedPCM(data, rms: self.myMicLevel / 3.2)
                        }
                    }
                }
                try micCapturer.start(microphone: micDev)
            }

            isSessionRunning = true
            syncPTTMonitorState()
            statusBanner = settings.micTriggerMode == .pushToTalkOption
                ? "同传运行中 · 视频/会议英文同频实时显示；按住左/右 ⌥ Option 键说中文"
                : "同传运行中 · 双向自由麦连续监听中"
        } catch {
            await stopSession()
            errorAlertMessage = "启动同传失败：\(error.localizedDescription)\n（首次捕获声音请在弹窗点击允许，或在「系统设置 › 隐私与安全性 › 录屏与系统录音」下方的「仅系统录音」中开启 WallyVoice）"
        }
    }

    func stopSession() async {
        pttMonitor.stop()
        isHoldingPTT = false
        micCapturer.stop()
        await systemCapturer.stop()
        remoteRollingASR?.stop()
        autoMicRollingASR?.stop()
        pttLivePreviewASR?.stop()
        remoteRollingASR = nil
        autoMicRollingASR = nil
        pttLivePreviewASR = nil
        activeRemoteTurnID = nil
        activePTTTurnID = nil
        remoteAudioLevel = 0
        myMicLevel = 0
        isSessionRunning = false
        persistCurrentSession()
        loadSavedSessions()
        statusBanner = "已停止 · 会话双语记录已保存"
    }

    // MARK: - 1. 对方英文同频滚动修正 + 渐进中文翻译
    private func handleRemoteASREvent(_ event: LiveStreamASREvent) {
        switch event {
        case .partial(let liveEnglish, let wordCount):
            let turnID: UUID
            if let existingID = activeRemoteTurnID,
               let idx = turns.firstIndex(where: { $0.id == existingID }) {
                turns[idx].sourceText = liveEnglish
                turns[idx].isLiveStreaming = true
                turnID = existingID
            } else {
                let newTurn = SubtitleTurn(
                    speaker: .remoteThem,
                    sourceText: liveEnglish,
                    translatedText: "",
                    isLiveStreaming: true,
                    isTranslating: false
                )
                turns.append(newTurn)
                activeRemoteTurnID = newTurn.id
                lastDraftWordCount = 0
                isDraftTranslating = false
                turnID = newTurn.id
            }

            // 句子进行了一部分（>= 6 个英文词，或 >= 4 词且带意群逗号），且新增 >= 5 个词时触发一次渐进中文翻译
            let hasClauseBreak = liveEnglish.contains(",") && wordCount >= 4
            let enoughContext = (wordCount >= 6 || hasClauseBreak)
            let enoughDelta = (lastDraftWordCount == 0) || (wordCount >= lastDraftWordCount + 5)

            if enoughContext && enoughDelta && !isDraftTranslating {
                isDraftTranslating = true
                lastDraftWordCount = wordCount
                let snapshotSettings = settings
                if let idx = turns.firstIndex(where: { $0.id == turnID }), turns[idx].translatedText.isEmpty {
                    turns[idx].isTranslating = true
                }

                Task {
                    defer { self.isDraftTranslating = false }
                    if let draftZh = try? await translator.translate(text: liveEnglish, direction: .enToZhDraft, settings: snapshotSettings),
                       !draftZh.isEmpty {
                        // 仅当该气泡仍处于实时滚动未定稿状态时写入渐进译文，避免覆盖已定稿的完整译文
                        if let idx = self.turns.firstIndex(where: { $0.id == turnID }), self.turns[idx].isLiveStreaming {
                            self.turns[idx].translatedText = draftZh
                            self.turns[idx].isTranslating = false
                        }
                    }
                }
            }

        case .committed(let finalEnglish):
            let turnID: UUID
            if let existingID = activeRemoteTurnID,
               let idx = turns.firstIndex(where: { $0.id == existingID }) {
                turns[idx].sourceText = finalEnglish
                turns[idx].isLiveStreaming = false
                turns[idx].isTranslating = true
                turnID = existingID
            } else {
                let newTurn = SubtitleTurn(
                    speaker: .remoteThem,
                    sourceText: finalEnglish,
                    translatedText: "",
                    isLiveStreaming: false,
                    isTranslating: true
                )
                turns.append(newTurn)
                turnID = newTurn.id
            }

            activeRemoteTurnID = nil
            lastDraftWordCount = 0
            isDraftTranslating = false

            let snapshotSettings = settings
            Task {
                do {
                    let finalZh = try await translator.translate(text: finalEnglish, direction: .enToZhFinal, settings: snapshotSettings)
                    if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                        self.turns[idx].translatedText = finalZh
                        self.turns[idx].isTranslating = false
                        self.persistCurrentSession()
                    }
                } catch {
                    if let idx = self.turns.firstIndex(where: { $0.id == turnID }), self.turns[idx].translatedText.isEmpty {
                        self.turns[idx].translatedText = "⚠️ \(error.localizedDescription)"
                        self.turns[idx].isTranslating = false
                    }
                }
            }
        }
    }

    // MARK: - 2. 按住左/右 Option (⌥) 键说中文 -> 松开整段精准译成英文并发声
    func beginPTTSpeaking() {
        guard isSessionRunning, settings.captureMyMic, !isHoldingPTT else { return }
        isHoldingPTT = true
        pttHoldStart = Date()
        pttPCMBuffer.removeAll(keepingCapacity: true)
        pttLatestPreviewText = ""

        let previewTurn = SubtitleTurn(
            speaker: .localMe,
            sourceText: "🎙️ 正在听你说中文（松开 ⌥ Option 键立即精准翻译并发声）…",
            translatedText: "",
            isLiveStreaming: true,
            isTranslating: false
        )
        turns.append(previewTurn)
        activePTTTurnID = previewTurn.id

        // 启动实时中文草稿预览，让用户边按住说边看到自己的中文字幕
        let previewASR = LiveRollingASR(language: "zh", intervalMs: 480) { [weak self] ev in
            Task { @MainActor in
                guard let self = self, self.isHoldingPTT, let tid = self.activePTTTurnID,
                      let idx = self.turns.firstIndex(where: { $0.id == tid }) else { return }
                switch ev {
                case .partial(let zh, _), .committed(let zh):
                    if !zh.isEmpty {
                        self.pttLatestPreviewText = zh
                        self.turns[idx].sourceText = zh
                    }
                }
            }
        } onError: { _ in }
        try? previewASR.start()
        self.pttLivePreviewASR = previewASR
        statusBanner = "🎙️ 正在录入你的中文发言…（松开 ⌥ Option 键开始精准英译）"
    }

    func finishPTTSpeaking(cancelled: Bool) {
        guard isHoldingPTT else { return }
        isHoldingPTT = false
        myMicLevel = 0

        pttLivePreviewASR?.stop()
        pttLivePreviewASR = nil

        let heldSec = pttHoldStart.map { Date().timeIntervalSince($0) } ?? 0
        let capturedPCM = pttPCMBuffer
        pttPCMBuffer.removeAll()
        let fallbackPreview = pttLatestPreviewText
        let turnID = activePTTTurnID
        activePTTTurnID = nil

        statusBanner = "同传运行中 · 视频/会议英文同频实时显示；按住左/右 ⌥ Option 键说中文"

        // 若按住不足 0.35 秒或为组合快捷键取消，清理空白气泡
        if cancelled || heldSec < 0.35 || capturedPCM.count < 10000 {
            if let tid = turnID {
                turns.removeAll(where: { $0.id == tid })
            }
            return
        }

        if let tid = turnID, let idx = turns.firstIndex(where: { $0.id == tid }) {
            turns[idx].isLiveStreaming = false
            turns[idx].isTranslating = true
            if fallbackPreview.isEmpty {
                turns[idx].sourceText = "正在完整识别你刚才说的中文…"
            }
        }

        Task {
            let tempWAV = FileManager.default.temporaryDirectory.appendingPathComponent("wv_ptt_\(UUID().uuidString.prefix(8)).wav")
            defer { try? FileManager.default.removeItem(at: tempWAV) }

            var finalChinese = fallbackPreview
            if (try? MicAudioCapturer.writeWAV16kMonoInt16(pcmData: capturedPCM, to: tempWAV)) != nil,
               let accurateZh = await LiveRollingASR.transcribeCompleteWAV(tempWAV),
               !accurateZh.isEmpty {
                finalChinese = accurateZh
            }

            guard !finalChinese.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                if let tid = turnID {
                    self.turns.removeAll(where: { $0.id == tid })
                }
                return
            }

            self.submitAccurateChineseForEnglishSpeech(finalChinese, existingTurnID: turnID)
        }
    }

    /// 手动输入或松开 Option 后的高精度中译英 + 音色克隆发声
    func handleMyChineseSegment(_ chineseText: String) {
        submitAccurateChineseForEnglishSpeech(chineseText, existingTurnID: nil)
    }

    private func submitAccurateChineseForEnglishSpeech(_ chineseText: String, existingTurnID: UUID?) {
        let turnID: UUID
        if let tid = existingTurnID, let idx = turns.firstIndex(where: { $0.id == tid }) {
            turns[idx].sourceText = chineseText
            turns[idx].isLiveStreaming = false
            turns[idx].isTranslating = true
            turns[idx].voiceState = settings.voiceMode == .muteVoice ? .none : .synthesizing
            turnID = tid
        } else {
            let turn = SubtitleTurn(
                speaker: .localMe,
                sourceText: chineseText,
                translatedText: "",
                isLiveStreaming: false,
                isTranslating: true,
                voiceState: settings.voiceMode == .muteVoice ? .none : .synthesizing
            )
            turns.append(turn)
            turnID = turn.id
        }

        let snapshotSettings = settings
        Task {
            do {
                let en = try await translator.translate(text: chineseText, direction: .zhToEnAccurate, settings: snapshotSettings)
                if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                    self.turns[idx].translatedText = en
                    self.turns[idx].isTranslating = false
                }
                if snapshotSettings.voiceMode != .muteVoice && !en.isEmpty {
                    self.enqueueVoiceSynthesis(turnID: turnID, englishText: en)
                } else {
                    self.persistCurrentSession()
                }
            } catch {
                if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                    self.turns[idx].translatedText = "⚠️ \(error.localizedDescription)"
                    self.turns[idx].isTranslating = false
                    self.turns[idx].voiceState = .failed("翻译未完成")
                }
            }
        }
    }

    private func enqueueVoiceSynthesis(turnID: UUID, englishText: String) {
        speechQueue.append((turnID, englishText))
        guard !isProcessingSpeechQueue else { return }
        processNextSpeechItem()
    }

    private func processNextSpeechItem() {
        guard !speechQueue.isEmpty else {
            isProcessingSpeechQueue = false
            return
        }
        isProcessingSpeechQueue = true
        let (turnID, englishText) = speechQueue.removeFirst()
        let snapshotSettings = settings
        let audioSaveDir = currentSessionFolder?.appendingPathComponent("audio", isDirectory: true)

        Task {
            do {
                let outcome = try await voiceCloner.synthesizeEnglish(
                    text: englishText,
                    settings: snapshotSettings,
                    saveDir: audioSaveDir
                )
                if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                    self.turns[idx].audioFilePath = outcome.audioURL.path
                    self.turns[idx].voiceState = .playing
                }

                let targetDevID = audioDevices.findOutputDeviceID(named: snapshotSettings.selectedOutputDeviceName)
                await withCheckedContinuation { (doneCont: CheckedContinuation<Void, Never>) in
                    audioDevices.playWAVFile(
                        outcome.audioURL,
                        toDeviceID: targetDevID,
                        alsoMonitorDefaultOutput: snapshotSettings.monitorTranslatedVoiceInHeadphones
                    ) { playErr in
                        Task { @MainActor in
                            if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                                if let err = playErr {
                                    self.turns[idx].voiceState = .failed(err.localizedDescription)
                                } else {
                                    self.turns[idx].voiceState = .completed(elapsedMs: outcome.elapsedMs, cloned: outcome.cloned)
                                }
                                self.persistCurrentSession()
                            }
                            doneCont.resume()
                        }
                    }
                }
            } catch {
                if let idx = self.turns.firstIndex(where: { $0.id == turnID }) {
                    self.turns[idx].voiceState = .failed(error.localizedDescription)
                }
            }
            self.processNextSpeechItem()
        }
    }

    // MARK: - 音色样本录制与回放
    func toggleVoiceSampleRecording() {
        if isRecordingVoiceSample {
            let dest = AppSettings.voiceProfileDir.appendingPathComponent("my_voice_24k.wav")
            do {
                let dur = try micCapturer.finishVoiceSampleRecording(saveTo: dest)
                if !isSessionRunning {
                    micCapturer.stop()
                    myMicLevel = 0
                }
                isRecordingVoiceSample = false
                settings.voiceSamplePath = dest.path
                voiceSampleStatusText = "正在自动识别录音文本并校准声纹…"
                Task {
                    if let recognized = await voiceCloner.autoTranscribeVoiceSample(audioURL: dest) {
                        self.settings.voiceSampleTranscript = recognized
                    }
                    self.voiceSampleStatusText = String(format: "音色样本已就绪 (%.1f 秒)", dur)
                }
            } catch {
                if !isSessionRunning { micCapturer.stop() }
                isRecordingVoiceSample = false
                errorAlertMessage = error.localizedDescription
            }
        } else {
            do {
                if !isSessionRunning {
                    try micCapturer.start(microphone: selectedMicrophoneDevice())
                }
                micCapturer.beginVoiceSampleRecording()
                isRecordingVoiceSample = true
                voiceSampleStatusText = "正在录音…请自然朗读下方示例句子（约 6 秒后点结束）"
            } catch {
                errorAlertMessage = "无法打开麦克风录音：\(error.localizedDescription)"
            }
        }
    }

    func previewSpeakInHeadphones(englishText: String) {
        let snapshotSettings = settings
        Task {
            do {
                statusBanner = "正在生成克隆音色试听…"
                let outcome = try await voiceCloner.synthesizeEnglish(text: englishText, settings: snapshotSettings)
                audioDevices.playWAVFile(outcome.audioURL, toDeviceID: nil, alsoMonitorDefaultOutput: false) { _ in
                    Task { @MainActor in
                        self.statusBanner = outcome.cloned
                            ? "试听完成 · 使用了你的专属克隆音色 (\(outcome.elapsedMs)ms)"
                            : "试听完成 (\(outcome.elapsedMs)ms)"
                    }
                }
            } catch {
                errorAlertMessage = "试听合成失败：\(error.localizedDescription)"
            }
        }
    }

    func replayTurnAudioInHeadphones(_ turn: SubtitleTurn) {
        if let path = turn.audioFilePath, FileManager.default.fileExists(atPath: path) {
            audioDevices.playWAVFile(URL(fileURLWithPath: path), toDeviceID: nil, alsoMonitorDefaultOutput: false) { _ in }
        } else {
            let en = turn.speaker == .remoteThem ? turn.sourceText : turn.translatedText
            guard !en.isEmpty else { return }
            previewSpeakInHeadphones(englishText: en)
        }
    }

    func clearTurns() {
        turns.removeAll()
        activeRemoteTurnID = nil
        activePTTTurnID = nil
    }

    func persistCurrentSession() {
        let validTurns = turns.filter { !$0.isLiveStreaming }
        guard !validTurns.isEmpty else { return }
        if currentSessionFolder == nil {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let folder = AppSettings.sessionsDir.appendingPathComponent("session-\(fmt.string(from: Date()))", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            currentSessionFolder = folder
        }
        guard let folder = currentSessionFolder else { return }

        let jsonURL = folder.appendingPathComponent("turns.json")
        if let jsonData = try? JSONEncoder().encode(validTurns) {
            try? jsonData.write(to: jsonURL, options: .atomic)
        }

        var md = "# WallyVoice 会议双语记录与复盘笔记\n\n"
        for t in validTurns {
            let role = t.speaker == .remoteThem ? "👤 对方 (EN → ZH)" : "🎙️ 我 (ZH → EN)"
            md += "### [\(t.timeString)] \(role)\n"
            md += "- **原文**：\(t.sourceText)\n"
            md += "- **译文**：\(t.translatedText)\n\n"
        }
        let mdURL = folder.appendingPathComponent("transcript.md")
        try? md.write(to: mdURL, atomically: true, encoding: .utf8)
    }

    func loadSavedSessions() {
        let root = AppSettings.sessionsDir
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var list: [SavedSessionSummary] = []
        for dir in dirs {
            let jsonURL = dir.appendingPathComponent("turns.json")
            let mdURL = dir.appendingPathComponent("transcript.md")
            guard FileManager.default.fileExists(atPath: jsonURL.path),
                  let data = try? Data(contentsOf: jsonURL),
                  let decoded = try? JSONDecoder().decode([SubtitleTurn].self, from: data),
                  !decoded.isEmpty else {
                continue
            }
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let firstPreview = decoded.first?.sourceText.prefix(28) ?? "会议记录"
            list.append(SavedSessionSummary(
                id: dir.lastPathComponent,
                title: String(firstPreview),
                date: created,
                markdownURL: mdURL,
                jsonURL: jsonURL,
                turnCount: decoded.count
            ))
        }
        savedSessions = list.sorted { $0.date > $1.date }
    }

    func shutdownAll() {
        pttMonitor.stop()
        micCapturer.stop()
        remoteRollingASR?.stop()
        autoMicRollingASR?.stop()
        pttLivePreviewASR?.stop()
        audioDevices.stopAllPlayback()
        voiceCloner.shutdown()
        translator.stopLocalServer()
    }
}
