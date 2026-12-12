import SwiftUI
import AppKit

/// 置顶无边框双语悬浮字幕面板（展示实时同频滚动英文、渐进/定稿中文字幕，以及按住 ⌥ Option 说话动态指示）
final class FloatingSubtitleWindowController {
    private var panel: NSPanel?
    private weak var coordinator: SessionCoordinator?

    init(coordinator: SessionCoordinator) {
        self.coordinator = coordinator
    }

    func updateVisibility(show: Bool) {
        if show {
            showPanel()
        } else {
            panel?.orderOut(nil)
        }
    }

    func showPanel() {
        guard let coordinator = coordinator else { return }
        if panel == nil {
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let width: CGFloat = min(900, screenFrame.width * 0.76)
            let height: CGFloat = 186
            let x = screenFrame.midX - width / 2
            let y = screenFrame.maxY - height - 16

            let p = NSPanel(
                contentRect: NSRect(x: x, y: y, width: width, height: height),
                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.standardWindowButton(.closeButton)?.isHidden = true
            p.standardWindowButton(.miniaturizeButton)?.isHidden = true
            p.standardWindowButton(.zoomButton)?.isHidden = true
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true

            let host = NSHostingView(rootView: FloatingSubtitleOverlayView(coordinator: coordinator))
            p.contentView = host
            self.panel = p
        }
        panel?.orderFrontRegardless()
    }
}

struct FloatingSubtitleOverlayView: View {
    @ObservedObject var coordinator: SessionCoordinator

    private var recentTurns: [SubtitleTurn] {
        Array(coordinator.turns.suffix(2))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(coordinator.isHoldingPTT ? Color.teal : (coordinator.isSessionRunning ? Color.green : Color.orange))
                    .frame(width: 8, height: 8)

                if coordinator.isHoldingPTT {
                    Text("🎙️ 按住 ⌥ Option 正在听你说中文（松开立即精准译为英文并发声）")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(Color(red: 0.45, green: 0.98, blue: 0.82))
                } else {
                    Text("WallyVoice 同频双语字幕")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))

                    if coordinator.isSessionRunning && coordinator.settings.micTriggerMode == .pushToTalkOption {
                        Text("按住左/右 ⌥ 键说中文")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.14))
                            .cornerRadius(4)
                            .foregroundColor(.white.opacity(0.85))
                    }
                }

                Text(coordinator.settings.translationMode.badgeText)
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(coordinator.settings.translationMode == .cloudAPI ? Color.blue.opacity(0.45) : Color.green.opacity(0.35))
                    .cornerRadius(4)
                    .foregroundColor(.white)

                Spacer()

                Button {
                    coordinator.settings.showFloatingSubtitle = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .help("隐藏悬浮字幕窗")
            }

            if recentTurns.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Text(coordinator.isSessionRunning
                         ? "正在同频监听视频/会议英文…（按住左/右 ⌥ Option 键说中文）"
                         : "悬浮字幕已就绪 · 点击主窗口「开始同传」即可实时同频显示")
                        .font(.system(size: coordinator.settings.floatingFontSize * 0.8, weight: .medium))
                        .foregroundColor(.white.opacity(0.65))
                    Spacer()
                }
                Spacer()
            } else {
                ForEach(recentTurns) { turn in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(turn.speaker == .remoteThem ? (turn.isLiveStreaming ? "对方·实时" : "对方") : (turn.isLiveStreaming ? "我·录音中" : "我"))
                                .font(.system(size: 10.5, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(turn.speaker == .remoteThem ? Color.indigo : Color.teal)
                                .foregroundColor(.white)
                                .cornerRadius(4)

                            Text(turn.sourceText + (turn.isLiveStreaming ? " ▍" : ""))
                                .font(.system(size: coordinator.settings.floatingFontSize, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                        }

                        HStack(spacing: 6) {
                            if !turn.translatedText.isEmpty {
                                Text(turn.translatedText + (turn.isLiveStreaming ? " …" : ""))
                                    .font(.system(size: coordinator.settings.floatingFontSize * 0.92, weight: .medium))
                                    .foregroundColor(turn.speaker == .remoteThem
                                                     ? Color(red: 1.0, green: 0.87, blue: 0.45)
                                                     : Color(red: 0.55, green: 0.95, blue: 0.78))
                                    .lineLimit(2)
                            } else if turn.isTranslating {
                                Text(turn.speaker == .remoteThem ? "正在构思整句中文表达…" : "正在精准翻译你的中文原意…")
                                    .font(.system(size: coordinator.settings.floatingFontSize * 0.82))
                                    .foregroundColor(.yellow.opacity(0.85))
                            } else if turn.isLiveStreaming && turn.speaker == .remoteThem {
                                Text("等待语义展开后开始中文翻译…")
                                    .font(.system(size: coordinator.settings.floatingFontSize * 0.74))
                                    .foregroundColor(.white.opacity(0.42))
                            }

                            if turn.speaker == .localMe {
                                voiceStatusPill(turn.voiceState)
                            }
                        }
                        .padding(.leading, 40)
                    }
                    .padding(.vertical, 3)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(coordinator.settings.floatingOpacity))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(coordinator.isHoldingPTT ? Color.teal.opacity(0.9) : Color.white.opacity(0.16), lineWidth: coordinator.isHoldingPTT ? 2 : 1)
                )
        )
    }

    @ViewBuilder
    private func voiceStatusPill(_ state: VoiceSynthesisState) -> some View {
        switch state {
        case .none:
            EmptyView()
        case .synthesizing:
            Text("克隆合成中…")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.orange)
        case .playing:
            Text("🔊 正在播报英文")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.green)
        case .completed(_, let cloned):
            Text(cloned ? "✓ 克隆音色已送出" : "✓ 语音已送出")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.6))
        case .failed(let msg):
            Text("⚠️ \(msg)")
                .font(.system(size: 10))
                .foregroundColor(.red)
        }
    }
}
