import Foundation
import AppKit
import CoreGraphics

/// 全局监听左/右 Option (⌥) 键「按住说话，松开精准翻译发声」（Push-to-Talk）
/// 无论当前焦点在会议软件、播放器、浏览器还是 WallyVoice，无需辅助功能权限即可响应修饰键状态。
final class PushToTalkMonitor {
    var onPressStart: (() -> Void)?
    var onReleaseFinish: (() -> Void)?
    var onComboCancel: (() -> Void)?

    private var localFlagsMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var pollTimer: Timer?

    private var isOptionHeld = false
    private var pressStartTime: Date?
    private var isEnabled = false

    func start() {
        guard !isEnabled else { return }
        isEnabled = true

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleModifierFlags(event.modifierFlags)
            return event
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleModifierFlags(event.modifierFlags)
        }

        // 若按下 Option 后立即按其他普通键（组合快捷键），自动取消本次语音录入
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleOtherKeyDown()
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            self?.handleOtherKeyDown()
        }

        // 50ms 轻量修饰键状态轮询兜底，确保切换全屏空间或窗口焦点时松手 100% 被捕获
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            let cgFlags = CGEventSource.flagsState(.combinedSessionState)
            let altDown = cgFlags.contains(.maskAlternate)
            let otherMods = cgFlags.contains(.maskCommand) || cgFlags.contains(.maskControl) || cgFlags.contains(.maskShift)
            if self.isOptionHeld && (!altDown || otherMods) {
                if otherMods, let t0 = self.pressStartTime, Date().timeIntervalSince(t0) < 0.4 {
                    self.cancelHold()
                } else {
                    self.endHold()
                }
            } else if !self.isOptionHeld && altDown && !otherMods {
                self.beginHold()
            }
        }
    }

    func stop() {
        isEnabled = false
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m) }
        localFlagsMonitor = nil
        globalFlagsMonitor = nil
        localKeyMonitor = nil
        globalKeyMonitor = nil
        pollTimer?.invalidate()
        pollTimer = nil
        isOptionHeld = false
        pressStartTime = nil
    }

    private func handleModifierFlags(_ flags: NSEvent.ModifierFlags) {
        let clean = flags.intersection(.deviceIndependentFlagsMask)
        let onlyOption = (clean == .option)
        let hasOtherMods = !clean.subtracting([.option, .capsLock, .numericPad, .function]).isEmpty

        if !isOptionHeld && onlyOption {
            beginHold()
        } else if isOptionHeld && !clean.contains(.option) {
            endHold()
        } else if isOptionHeld && hasOtherMods {
            if let t0 = pressStartTime, Date().timeIntervalSince(t0) < 0.45 {
                cancelHold()
            }
        }
    }

    private func handleOtherKeyDown() {
        guard isOptionHeld, let t0 = pressStartTime else { return }
        if Date().timeIntervalSince(t0) < 0.45 {
            cancelHold()
        }
    }

    private func beginHold() {
        guard !isOptionHeld else { return }
        isOptionHeld = true
        pressStartTime = Date()
        DispatchQueue.main.async { [weak self] in
            self?.onPressStart?()
        }
    }

    private func endHold() {
        guard isOptionHeld else { return }
        isOptionHeld = false
        pressStartTime = nil
        DispatchQueue.main.async { [weak self] in
            self?.onReleaseFinish?()
        }
    }

    private func cancelHold() {
        guard isOptionHeld else { return }
        isOptionHeld = false
        pressStartTime = nil
        DispatchQueue.main.async { [weak self] in
            self?.onComboCancel?()
        }
    }
}
