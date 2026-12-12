import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum DashboardTab: String, CaseIterable, Identifiable {
    case live = "实时同传台"
    case voiceClone = "我的音色克隆"
    case settings = "音频与引擎配置"
    case history = "会后复盘学习"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .live: return "waveform.badge.mic"
        case .voiceClone: return "person.wave.2.fill"
        case .settings: return "slider.horizontal.3"
        case .history: return "book.pages"
        }
    }
}

struct MainDashboardView: View {
    @ObservedObject var coordinator: SessionCoordinator
    let onToggleFloating: (Bool) -> Void

    @State private var selectedTab: DashboardTab = .live
    @State private var manualChineseInput: String = ""
    @State private var sampleTestEnglish: String = "Hello everyone, thank you for inviting me to today's interview. Let me briefly introduce my recent project."

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.linearGradient(colors: [.teal, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("WallyVoice")
                            .font(.system(size: 18, weight: .bold))
                        Text("同频字幕 & 按住 ⌥ 音色同传")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                List(DashboardTab.allCases, selection: $selectedTab) { tab in
                    Label(tab.rawValue, systemImage: tab.icon)
                        .tag(tab)
                }
                .listStyle(.sidebar)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Circle()
                            .fill(coordinator.isHoldingPTT ? Color.teal : (coordinator.isSessionRunning ? Color.green : Color.gray))
                            .frame(width: 8, height: 8)
                        Text(coordinator.isHoldingPTT ? "正在按住 ⌥ 录中文…" : (coordinator.isSessionRunning ? "同传进行中" : "同传待机中"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text("翻译：\(coordinator.settings.translationMode == .localEngine ? "本地 Gemma-3-4B" : coordinator.settings.cloudPreset.rawValue)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Text("说话开关：\(coordinator.settings.micTriggerMode == .pushToTalkOption ? "按住左/右 ⌥ Option" : "自由麦连续")")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 225, max: 255)
        } detail: {
            VStack(spacing: 0) {
                topControlBar
                Divider()
                Group {
                    switch selectedTab {
                    case .live:
                        liveConsolePane
                    case .voiceClone:
                        voiceClonePane
                    case .settings:
                        audioAndEngineSettingsPane
                    case .history:
                        historyAndPracticePane
                    }
                }
            }
        }
        .frame(minWidth: 960, minHeight: 650)
        .onChange(of: coordinator.settings.showFloatingSubtitle) { _, newValue in
            onToggleFloating(newValue)
        }
        .alert("提示", isPresented: Binding(
            get: { coordinator.errorAlertMessage != nil },
            set: { if !$0 { coordinator.errorAlertMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { coordinator.errorAlertMessage = nil }
        } message: {
            Text(coordinator.errorAlertMessage ?? "")
        }
    }

    // MARK: - 顶部全局快捷栏
    private var topControlBar: some View {
        HStack(spacing: 14) {
            Button {
                coordinator.toggleSession()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: coordinator.isSessionRunning ? "stop.fill" : "play.fill")
                    Text(coordinator.isSessionRunning ? "停止同传" : "开始同传")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(coordinator.isSessionRunning ? Color.red : Color.accentColor)
                .foregroundColor(.white)
                .cornerRadius(8)
            }
            .buttonStyle(.plain)

            Picker("运行模式", selection: $coordinator.settings.translationMode) {
                Text("🟢 本地模型 (免费)").tag(TranslationBackendMode.localEngine)
                Text("🚀 重要活动 API").tag(TranslationBackendMode.cloudAPI)
            }
            .pickerStyle(.segmented)
            .frame(width: 270)

            Toggle("置顶悬浮字幕", isOn: $coordinator.settings.showFloatingSubtitle)
                .toggleStyle(.switch)
                .controlSize(.small)

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Text("视频/会议声")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    LevelBarView(level: coordinator.remoteAudioLevel, activeColor: .indigo)
                        .frame(width: 76, height: 6)
                }
                HStack(spacing: 6) {
                    Text(coordinator.isHoldingPTT ? "🎙️ ⌥ 录音中" : "我的麦 (⌥)")
                        .font(.system(size: 10, weight: coordinator.isHoldingPTT ? .bold : .regular))
                        .foregroundColor(coordinator.isHoldingPTT ? .teal : .secondary)
                    LevelBarView(level: coordinator.myMicLevel, activeColor: .teal)
                        .frame(width: 76, height: 6)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - Tab 1: 实时同传台
    private var liveConsolePane: some View {
        VStack(spacing: 0) {
            HStack {
                Text(coordinator.statusBanner)
                    .font(.system(size: 12, weight: coordinator.isHoldingPTT ? .semibold : .regular))
                    .foregroundColor(coordinator.isHoldingPTT ? .teal : .secondary)
                Spacer()
                if coordinator.translator.lastLatencyMs > 0 {
                    Text("最近翻译耗时: \(coordinator.translator.lastLatencyMs) ms")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Button("清空屏幕") {
                    coordinator.clearTurns()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(coordinator.isHoldingPTT ? Color.teal.opacity(0.12) : Color(NSColor.controlBackgroundColor).opacity(0.6))

            ScrollViewReader { proxy in
                ScrollView {
                    if coordinator.turns.isEmpty {
                        emptyLiveGuideView
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(coordinator.turns) { turn in
                                TurnBubbleCard(turn: turn) {
                                    coordinator.replayTurnAudioInHeadphones(turn)
                                }
                                .id(turn.id)
                            }
                        }
                        .padding(18)
                    }
                }
                .onChange(of: coordinator.turns.last?.sourceText) { _, _ in
                    if let lastID = coordinator.turns.last?.id {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
                .onChange(of: coordinator.turns.count) { _, _ in
                    if let lastID = coordinator.turns.last?.id {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            // 底部：按住 ⌥ Option 提示按钮 + 键盘打字输入栏
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: coordinator.isHoldingPTT ? "mic.fill" : "option")
                        .foregroundColor(coordinator.isHoldingPTT ? .white : .teal)
                    Text(coordinator.isHoldingPTT ? "松开 ⌥ 立即翻译发声" : "按住键盘左/右 ⌥ 说话")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(coordinator.isHoldingPTT ? .white : .primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(coordinator.isHoldingPTT ? Color.teal : Color.teal.opacity(0.14))
                )

                TextField("或直接打字输入中文按回车，精准译成地道英文并发声…", text: $manualChineseInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submitManualChinese()
                    }
                Button("译为英文并发声") {
                    submitManualChinese()
                }
                .disabled(manualChineseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color(NSColor.windowBackgroundColor))
        }
    }

    private var emptyLiveGuideView: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 42)
            Image(systemName: "captions.bubble.fill")
                .font(.system(size: 42))
                .foregroundColor(.accentColor.opacity(0.75))
            Text("同频纠错英文流 + 按住 ⌥ 精准发言已就绪")
                .font(.title3.bold())
            VStack(alignment: .leading, spacing: 9) {
                Label("别人讲英文 / 播放外语视频：屏幕每 0.4 秒同频蹦出英文并随上下文动态纠错，英文讲出一半后渐进跟上中文，句末自动定稿精译", systemImage: "waveform")
                Label("你要讲中文：任意窗口下按住键盘左/右 Option (⌥) 键开口讲中文（中间停顿思考也不会断句），松手立即精准译成英文并用你的音色发声", systemImage: "option")
                Label("想自己在耳机听英文发声效果：可在「音频与引擎配置」勾选「发声时同时在我的耳机里监听一份英文译声」", systemImage: "headphones")
            }
            .font(.system(size: 13))
            .foregroundColor(.secondary)
            .padding(18)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(NSColor.controlBackgroundColor)))
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    private func submitManualChinese() {
        let text = manualChineseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        manualChineseInput = ""
        coordinator.handleMyChineseSegment(text)
    }

    // MARK: - Tab 2: 我的音色克隆工坊
    private var voiceClonePane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox("1. 选择我方英文语音播报方式") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("播报引擎", selection: $coordinator.settings.voiceMode) {
                            ForEach(VoiceOutputMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)

                        HStack(spacing: 12) {
                            Button {
                                Task { await coordinator.voiceCloner.warmupModel(mode: coordinator.settings.voiceMode) }
                            } label: {
                                Label(coordinator.voiceCloner.isWarmingUp ? "正在预热至 GPU…" : "预热本地音色模型到 GPU（开会前点一次免冷启动）", systemImage: "bolt.fill")
                            }
                            .disabled(coordinator.voiceCloner.isWarmingUp || coordinator.settings.voiceMode == .systemFast || coordinator.settings.voiceMode == .muteVoice)

                            Text(coordinator.voiceCloner.daemonStatus)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(10)
                }

                GroupBox("2. 录制或导入你的专属音色样本（零样本克隆，录一次永久生效）") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("建议在安静环境下用自然语气朗读下方示例句子（约 5～8 秒）：")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)

                        Text("“你好，很高兴参加今天的视频会议，我们可以开始交流了。”")
                            .font(.system(size: 15, weight: .semibold))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.teal.opacity(0.12)))

                        HStack(spacing: 12) {
                            Button {
                                coordinator.toggleVoiceSampleRecording()
                            } label: {
                                Label(
                                    coordinator.isRecordingVoiceSample ? "结束录音并保存音色" : "🎙️ 开始录制我的声音",
                                    systemImage: coordinator.isRecordingVoiceSample ? "stop.circle.fill" : "record.circle"
                                )
                            }
                            .tint(coordinator.isRecordingVoiceSample ? .red : .accentColor)

                            Button("📂 导入现成录音文件…") {
                                importExternalVoiceFile()
                            }

                            if !coordinator.settings.voiceSamplePath.isEmpty && FileManager.default.fileExists(atPath: coordinator.settings.voiceSamplePath) {
                                Button("▶️ 回放我的原声样本") {
                                    coordinator.audioDevices.playWAVFile(
                                        URL(fileURLWithPath: coordinator.settings.voiceSamplePath),
                                        toDeviceID: nil,
                                        alsoMonitorDefaultOutput: false
                                    ) { _ in }
                                }
                            }

                            Text(coordinator.voiceSampleStatusText)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("样本对应参考文本（录制或导入后会自动识别填充，也可手动微调）：")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            TextField("参考音频里说的话", text: $coordinator.settings.voiceSampleTranscript)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(10)
                }

                GroupBox("3. 在耳机里试听你的英文克隆音色效果") {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("输入任意英文句子测试你的克隆音色", text: $sampleTestEnglish)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button {
                                coordinator.previewSpeakInHeadphones(englishText: sampleTestEnglish)
                            } label: {
                                Label("🎧 用当前音色在耳机试听英文", systemImage: "headphones")
                            }
                            Text("（试听仅在你的耳机播放，不会发往虚拟麦克风）")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(10)
                }
            }
            .padding(20)
        }
    }

    private func importExternalVoiceFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .wav, .mp3, .mpeg4Audio]
        panel.allowsMultipleSelection = false
        panel.message = "选择一段 5～20 秒清晰的单人本人语音样本"
        if panel.runModal() == .OK, let srcURL = panel.url {
            let dest = AppSettings.voiceProfileDir.appendingPathComponent("my_voice_24k.wav")
            Task {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
                proc.arguments = ["-y", "-loglevel", "error", "-i", srcURL.path, "-ar", "24000", "-ac", "1", dest.path]
                try? proc.run()
                proc.waitUntilExit()
                if FileManager.default.fileExists(atPath: dest.path) {
                    coordinator.settings.voiceSamplePath = dest.path
                    coordinator.voiceSampleStatusText = "正在自动识别导入样本内容…"
                    if let text = await coordinator.voiceCloner.autoTranscribeVoiceSample(audioURL: dest) {
                        coordinator.settings.voiceSampleTranscript = text
                    }
                    coordinator.voiceSampleStatusText = "已成功导入并绑定专属音色"
                }
            }
        }
    }

    // MARK: - Tab 3: 音频与翻译引擎配置
    private var audioAndEngineSettingsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("音频输入、按住说话开关与虚拟声卡路由") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Toggle("捕获对方会议 / 视频英文（生成同频双语字幕）", isOn: $coordinator.settings.captureRemoteAudio)
                            Spacer()
                            Button("刷新设备与应用列表") {
                                coordinator.refreshEnvironment()
                            }
                            .controlSize(.small)
                        }

                        Picker("声音来源：", selection: $coordinator.settings.targetAppBundleID) {
                            Text("全系统会议与视频声音（自动排除 WallyVoice 自身）").tag("__ALL_SYSTEM__")
                            ForEach(coordinator.runningApps) { app in
                                Text("\(app.name) (\(app.id))").tag(app.id)
                            }
                        }

                        Divider()

                        Toggle("启用我的麦克风中文转英文语音", isOn: $coordinator.settings.captureMyMic)

                        Picker("我方发言触发方式：", selection: $coordinator.settings.micTriggerMode) {
                            ForEach(MicTriggerMode.allCases) { m in
                                Text(m.title).tag(m)
                            }
                        }

                        Picker("我的真实物理麦克风：", selection: $coordinator.settings.selectedMicUID) {
                            Text("自动选择真实物理麦克风（避开 BlackHole）").tag("")
                            ForEach(coordinator.audioDevices.avCaptureMicrophones, id: \.uniqueID) { mic in
                                let warn = mic.localizedName.lowercased().contains("blackhole") ? " ⚠️ 勿选回环设备" : ""
                                Text("\(mic.localizedName)\(warn)").tag(mic.uniqueID)
                            }
                        }

                        Picker("英文译声输出到（对方听到）：", selection: $coordinator.settings.selectedOutputDeviceName) {
                            ForEach(coordinator.audioDevices.outputDevices) { outDev in
                                let tagNote = outDev.isVirtualLoopback ? " ✅ 推荐（在会议软件麦克风里选它）" : ""
                                Text("\(outDev.name)\(tagNote)").tag(outDev.name)
                            }
                        }

                        Toggle("发声时同时在我的耳机里监听一份英文译声（平时自测练习建议打开，正式开会可关）", isOn: $coordinator.settings.monitorTranslatedVoiceInHeadphones)
                            .font(.system(size: 12))
                    }
                    .padding(10)
                }

                GroupBox("本地离线大模型 vs 重要活动云端 API") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("本地翻译引擎状态：")
                                .font(.system(size: 12, weight: .semibold))
                            Text(coordinator.translator.localServerStatus)
                                .font(.system(size: 12))
                                .foregroundColor(coordinator.translator.isLocalServerReady ? .green : .secondary)
                            Spacer()
                            Button("立即启动测试本地模型") {
                                Task { await coordinator.translator.ensureLocalServerRunningIfNeeded(settings: coordinator.settings) }
                            }
                            .controlSize(.small)
                        }

                        Toggle("本地模式下自动托管本机 Gemma-3-4B (Metal GPU 加速)", isOn: $coordinator.settings.autoManageLocalLlamaServer)
                        TextField("本地 OpenAI 兼容接口地址", text: $coordinator.settings.localLLMBaseURL)
                            .textFieldStyle(.roundedBorder)

                        Divider()

                        Text("🚀 重要面试 / 核心会议云端 API 配置（切到「重要活动 API」时生效）")
                            .font(.system(size: 13, weight: .semibold))

                        Picker("服务商预设：", selection: $coordinator.settings.cloudPreset) {
                            ForEach(CloudPreset.allCases) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }
                        .onChange(of: coordinator.settings.cloudPreset) { _, newPreset in
                            coordinator.settings.cloudBaseURL = newPreset.defaultBaseURL
                            coordinator.settings.cloudModel = newPreset.defaultModel
                        }

                        TextField("API 接口地址 (Base URL)", text: $coordinator.settings.cloudBaseURL)
                            .textFieldStyle(.roundedBorder)
                        SecureField("API Key（安全保存在本机配置中）", text: $coordinator.settings.cloudAPIKey)
                            .textFieldStyle(.roundedBorder)
                        TextField("模型名称（如 qwen-turbo-latest / deepseek-chat / gpt-4o-mini）", text: $coordinator.settings.cloudModel)
                            .textFieldStyle(.roundedBorder)
                    }
                    .padding(10)
                }

                GroupBox("面试 / 专业会议背景与术语对照表（双模式通用，显著提升准确度）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("会议/面试背景一句话说明：")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        TextField("例如：前端架构师英文面试，涉及 React、性能优化与跨团队协作", text: $coordinator.settings.meetingContextPrompt)
                            .textFieldStyle(.roundedBorder)

                        Text("专有名词术语表（每行一条 `原词 = 译词`）：")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        TextEditor(text: $coordinator.settings.glossaryText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 84)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.25)))
                    }
                    .padding(10)
                }
            }
            .padding(20)
        }
    }

    // MARK: - Tab 4: 会后复盘与英语跟读学习
    private var historyAndPracticePane: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("历史会议双语档案（自动保存在 ~/Documents/WallyVoice/sessions）")
                        .font(.headline)
                    Text("每次面试或月度例会后，可导出双语 Markdown 笔记，或载入主屏逐句点击喇叭跟读模仿。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("在访达中打开存档目录") {
                    NSWorkspace.shared.open(AppSettings.sessionsDir)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if coordinator.savedSessions.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Text("暂无历史会话记录 · 完成一次同传对话后将自动归档在此处")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                Spacer()
            } else {
                List(coordinator.savedSessions) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title)
                                .font(.system(size: 14, weight: .semibold))
                            Text("\(item.id) · 共 \(item.turnCount) 轮双语对话")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("载入同传台跟读复习") {
                            if let data = try? Data(contentsOf: item.jsonURL),
                               let loaded = try? JSONDecoder().decode([SubtitleTurn].self, from: data) {
                                coordinator.turns = loaded
                                selectedTab = .live
                            }
                        }
                        Button("打开 Markdown 笔记") {
                            NSWorkspace.shared.open(item.markdownURL)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

struct TurnBubbleCard: View {
    let turn: SubtitleTurn
    let onReplay: () -> Void

    var isRemote: Bool { turn.speaker == .remoteThem }

    var body: some View {
        HStack {
            if !isRemote { Spacer(minLength: 60) }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(isRemote
                         ? (turn.isLiveStreaming ? "👤 对方正在讲 (同频纠错中…)" : "👤 对方发言 (EN → ZH)")
                         : (turn.isLiveStreaming ? "🎙️ 按住 ⌥ 正在听你说中文…" : "🎙️ 我的发言 (ZH → EN)"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(isRemote ? .indigo : .teal)
                    Text(turn.timeString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                    Spacer()
                    if !turn.isLiveStreaming {
                        Button(action: onReplay) {
                            Label("耳机重听英文", systemImage: "speaker.wave.2")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Text(turn.sourceText + (turn.isLiveStreaming ? " ▍" : ""))
                    .font(.system(size: 15, weight: .semibold))
                    .textSelection(.enabled)

                if !turn.translatedText.isEmpty {
                    Text(turn.translatedText + (turn.isLiveStreaming ? " …" : ""))
                        .font(.system(size: 14))
                        .foregroundColor(isRemote ? .primary.opacity(0.88) : .teal)
                        .textSelection(.enabled)
                } else if turn.isTranslating {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(isRemote ? "正在组织精准中文译文…" : "正在精准重构地道英文口语…")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    }
                } else if turn.isLiveStreaming && isRemote {
                    Text("等待英文展开意群后开始中文翻译…")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary.opacity(0.7))
                }

                if !isRemote && turn.voiceState != .none {
                    HStack(spacing: 6) {
                        switch turn.voiceState {
                        case .none:
                            EmptyView()
                        case .synthesizing:
                            ProgressView().controlSize(.mini)
                            Text("正在生成你的音色英文语音…")
                                .font(.system(size: 11))
                                .foregroundColor(.orange)
                        case .playing:
                            Text("🔊 正在向虚拟声卡播报英文…")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.green)
                        case .completed(let ms, let cloned):
                            Text(cloned ? "✓ 已用你的克隆音色送入会议 (\(ms)ms)" : "✓ 英文语音已送入会议 (\(ms)ms)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        case .failed(let err):
                            Text("⚠️ 播报异常：\(err)")
                                .font(.system(size: 11))
                                .foregroundColor(.red)
                        }
                    }
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isRemote ? Color.indigo.opacity(0.08) : Color.teal.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(turn.isLiveStreaming ? Color.accentColor.opacity(0.65) : (isRemote ? Color.indigo.opacity(0.2) : Color.teal.opacity(0.25)), lineWidth: turn.isLiveStreaming ? 1.5 : 1)
            )

            if isRemote { Spacer(minLength: 60) }
        }
    }
}

struct LevelBarView: View {
    let level: Float
    let activeColor: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.gray.opacity(0.22))
                Capsule()
                    .fill(activeColor)
                    .frame(width: max(2, geo.size.width * CGFloat(min(1.0, max(0.0, level)))))
                    .animation(.linear(duration: 0.08), value: level)
            }
        }
    }
}
