import SwiftUI
import AppKit

final class WallyVoiceAppDelegate: NSObject, NSApplicationDelegate {
    var coordinator: SessionCoordinator?
    var floatingController: FloatingSubtitleWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.shutdownAll()
    }
}

@main
struct WallyVoiceApp: App {
    @NSApplicationDelegateAdaptor(WallyVoiceAppDelegate.self) var appDelegate
    @StateObject private var coordinator = SessionCoordinator()
    @State private var floatingController: FloatingSubtitleWindowController?

    var body: some Scene {
        WindowGroup("WallyVoice") {
            MainDashboardView(coordinator: coordinator) { show in
                ensureFloatingController().updateVisibility(show: show)
            }
            .onAppear {
                appDelegate.coordinator = coordinator
                let ctrl = ensureFloatingController()
                ctrl.updateVisibility(show: coordinator.settings.showFloatingSubtitle)
            }
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra("WallyVoice", systemImage: coordinator.isSessionRunning ? "waveform.circle.fill" : "waveform.circle") {
            Button(coordinator.isSessionRunning ? "⏹ 停止同传" : "▶️ 开始同传") {
                coordinator.toggleSession()
            }
            Divider()
            Button("🟢 切换为本地离线模型") {
                coordinator.settings.translationMode = .localEngine
            }
            Button("🚀 切换为重要活动云端 API") {
                coordinator.settings.translationMode = .cloudAPI
            }
            Divider()
            Toggle("显示置顶双语悬浮窗", isOn: Binding(
                get: { coordinator.settings.showFloatingSubtitle },
                set: { val in
                    coordinator.settings.showFloatingSubtitle = val
                    ensureFloatingController().updateVisibility(show: val)
                }
            ))
            Divider()
            Button("显示主控制台") {
                NSApp.activate(ignoringOtherApps: true)
                for w in NSApp.windows where !(w is NSPanel) {
                    w.makeKeyAndOrderFront(nil)
                }
            }
            Button("退出 WallyVoice") {
                coordinator.shutdownAll()
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func ensureFloatingController() -> FloatingSubtitleWindowController {
        if let existing = floatingController {
            return existing
        }
        let ctrl = FloatingSubtitleWindowController(coordinator: coordinator)
        DispatchQueue.main.async {
            self.floatingController = ctrl
            self.appDelegate.floatingController = ctrl
        }
        return ctrl
    }
}
