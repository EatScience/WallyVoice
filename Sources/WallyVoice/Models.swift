import Foundation
import SwiftUI

enum SpeakerSide: String, Codable {
    case remoteThem = "remote" // 对方说的英文 -> 显示英文原文 + 慢半拍中文字幕
    case localMe = "me"        // 我说的中文 -> 翻译成英文 + 用我的音色播报到虚拟麦克风
}

enum TranslationBackendMode: String, Codable, CaseIterable, Identifiable {
    case localEngine = "local"
    case cloudAPI = "cloud"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localEngine: return "本地模型（日常零成本）"
        case .cloudAPI: return "云端 API（重要活动高精度）"
        }
    }

    var badgeText: String {
        switch self {
        case .localEngine: return "LOCAL · 离线免费"
        case .cloudAPI: return "CLOUD · 面试/重要会议"
        }
    }
}

enum VoiceOutputMode: String, Codable, CaseIterable, Identifiable {
    case localVoiceClone = "qwen3_clone"
    case localVoxCPM2 = "voxcpm2"
    case systemFast = "system_fast"
    case muteVoice = "mute"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localVoiceClone: return "本地音色克隆（Qwen3-TTS 1.7B MLX）"
        case .localVoxCPM2: return "本地音色克隆（VoxCPM2 MLX 备选）"
        case .systemFast: return "系统极速英文语音（零内存零延迟）"
        case .muteVoice: return "不播报英文语音（仅看双语字幕）"
        }
    }
}

enum CloudPreset: String, Codable, CaseIterable, Identifiable {
    case dashscope = "阿里云百炼 (Qwen)"
    case deepseek = "DeepSeek"
    case doubao = "火山方舟 (豆包)"
    case openai = "OpenAI / 自定义兼容接口"

    var id: String { rawValue }

    var defaultBaseURL: String {
        switch self {
        case .dashscope: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .openai: return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .dashscope: return "qwen-turbo-latest"
        case .deepseek: return "deepseek-chat"
        case .doubao: return "doubao-1-5-lite-32k-250115"
        case .openai: return "gpt-4o-mini"
        }
    }
}

enum VoiceSynthesisState: Equatable, Codable {
    case none
    case synthesizing
    case playing
    case completed(elapsedMs: Int, cloned: Bool)
    case failed(String)
}

enum MicTriggerMode: String, Codable, CaseIterable, Identifiable {
    case pushToTalkOption = "ptt_option"
    case autoContinuous = "auto_vad"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pushToTalkOption: return "按住左/右 Option (⌥) 键说话（推荐，防误触、整段精准达意）"
        case .autoContinuous: return "自由麦连续感应说话"
        }
    }
}

struct SubtitleTurn: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var speaker: SpeakerSide
    var sourceText: String
    var translatedText: String = ""
    var isLiveStreaming: Bool = false // true 表示该句英文或按住说话仍在实时滚动修正中
    var isTranslating: Bool = false
    var voiceState: VoiceSynthesisState = .none
    var audioFilePath: String? = nil

    var timeString: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: timestamp)
    }
}

struct SavedSessionSummary: Identifiable {
    let id: String
    let title: String
    let date: Date
    let markdownURL: URL
    let jsonURL: URL
    let turnCount: Int
}

struct AppSettings: Codable {
    var translationMode: TranslationBackendMode = .localEngine
    var voiceMode: VoiceOutputMode = .localVoiceClone

    // 音频捕获与路由
    var captureRemoteAudio: Bool = true
    var captureMyMic: Bool = true
    var micTriggerMode: MicTriggerMode = .pushToTalkOption
    var targetAppBundleID: String = "__ALL_SYSTEM__" // "__ALL_SYSTEM__" 表示捕获全系统会议声音
    var selectedMicUID: String = ""
    var selectedOutputDeviceName: String = "BlackHole 2ch"
    var monitorTranslatedVoiceInHeadphones: Bool = false
    var systemVoiceName: String = "Samantha"

    // 本地 LLM 设置
    var autoManageLocalLlamaServer: Bool = true
    var localLLMBaseURL: String = "http://127.0.0.1:18686/v1"
    var localLLMModelName: String = "gemma-3-4b-it"

    // 云端 API 设置（重要面试/会议一键切换）
    var cloudPreset: CloudPreset = .dashscope
    var cloudBaseURL: String = "https://dashscope.aliyuncs.com/compatible-mode/v1"
    var cloudAPIKey: String = ""
    var cloudModel: String = "qwen-turbo-latest"

    // 语境与专业术语表
    var glossaryText: String = "WallyVoice = WallyVoice\n大语言模型 = Large Language Model"
    var meetingContextPrompt: String = "这是一场软件工程/产品技术交流或英文面试，译文需自然、简洁、符合职场母语口语习惯。"

    // 音色克隆参考样本
    var voiceSamplePath: String = ""
    var voiceSampleTranscript: String = "你好，很高兴参加今天的视频会议，我们可以开始交流了。"

    // 悬浮字幕外观
    var showFloatingSubtitle: Bool = true
    var floatingFontSize: Double = 21.0
    var floatingOpacity: Double = 0.88

    static var storageRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("WallyVoice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var configFileURL: URL {
        storageRoot.appendingPathComponent("settings.json")
    }

    static var voiceProfileDir: URL {
        let dir = storageRoot.appendingPathComponent("voice_profile", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var sessionsDir: URL {
        let dir = storageRoot.appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: configFileURL),
              var decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            var initial = AppSettings()
            let defaultSample = voiceProfileDir.appendingPathComponent("my_voice_24k.wav")
            if FileManager.default.fileExists(atPath: defaultSample.path) {
                initial.voiceSamplePath = defaultSample.path
            }
            return initial
        }
        if decoded.voiceSamplePath.isEmpty {
            let defaultSample = voiceProfileDir.appendingPathComponent("my_voice_24k.wav")
            if FileManager.default.fileExists(atPath: defaultSample.path) {
                decoded.voiceSamplePath = defaultSample.path
            }
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: Self.configFileURL, options: .atomic)
        }
    }
}
