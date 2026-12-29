import AppKit
import ApplicationServices
import CodexTouchBarCore
import CoreGraphics

@MainActor
final class OptionKeyTouchBarMonitor {
    private var holdDelay: TimeInterval
    private let onActiveChanged: (Bool) -> Void
    private var stateMachine = OptionHoldStateMachine()
    private var isStarted = false

    private var globalFlagsMonitor: Any?
    private var globalPointerMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []

    private var revealWorkItem: DispatchWorkItem?
    private var revealGeneration = 0
    private var watchdogTimer: Timer?

    init(holdDelay: TimeInterval = 0.22, onActiveChanged: @escaping (Bool) -> Void) {
        self.holdDelay = max(0, min(1.0, holdDelay))
        self.onActiveChanged = onActiveChanged
    }

    nonisolated static var isInputMonitoringTrusted: Bool {
        CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    nonisolated static func modifierMask(from flags: NSEvent.ModifierFlags) -> ModifierKeyMask {
        let relevant = flags.intersection(.deviceIndependentFlagsMask)
        var mask: ModifierKeyMask = []
        if relevant.contains(.option) { mask.insert(.option) }
        if relevant.contains(.command) { mask.insert(.command) }
        if relevant.contains(.control) { mask.insert(.control) }
        if relevant.contains(.shift) { mask.insert(.shift) }
        if relevant.contains(.function) { mask.insert(.function) }
        return mask
    }

    func updateHoldDelay(_ delay: TimeInterval) {
        holdDelay = max(0, min(1.0, delay))
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        stateMachine = OptionHoldStateMachine()

        // If Option is already down while enabling this mode, stay suppressed until released.
        let initialMask = Self.modifierMask(from: NSEvent.modifierFlags)
        if initialMask.contains(.option) {
            _ = stateMachine.flagsChanged(initialMask)
            _ = stateMachine.interruptedByKeyOrPointer()
        }

        // Separate passive global monitors so modifier and pointer conflict checks work even
        // before Input Monitoring is granted; global keyDown becomes active once trusted.
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let mask = Self.modifierMask(from: event.modifierFlags)
            Task { @MainActor [weak self] in
                self?.handleFlagsChanged(mask)
            }
        }

        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleKeyOrPointerInterrupt()
            }
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleKeyOrPointerInterrupt()
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            let type = event.type
            let mask = Self.modifierMask(from: event.modifierFlags)
            Task { @MainActor [weak self] in
                self?.handleLocalEvent(type: type, mask: mask)
            }
            return event
        }

        let center = NSWorkspace.shared.notificationCenter
        let notifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        workspaceObservers = notifications.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemInterrupt()
                }
            }
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false

        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = globalPointerMonitor {
            NSEvent.removeMonitor(monitor)
            globalPointerMonitor = nil
        }
        if let monitor = globalKeyDownMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyDownMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        cancelPendingReveal()
        stopWatchdog()

        let wasActive = stateMachine.isRevealed
        stateMachine = OptionHoldStateMachine()
        if wasActive {
            onActiveChanged(false)
        }
    }

    // MARK: - Event Handling

    private func handleLocalEvent(type: NSEvent.EventType, mask: ModifierKeyMask) {
        if type == .flagsChanged {
            handleFlagsChanged(mask)
        } else {
            handleKeyOrPointerInterrupt()
        }
    }

    private func handleFlagsChanged(_ mask: ModifierKeyMask) {
        guard isStarted else { return }
        apply(stateMachine.flagsChanged(mask))
    }

    private func handleKeyOrPointerInterrupt() {
        guard isStarted else { return }
        apply(stateMachine.interruptedByKeyOrPointer())
    }

    private func handleSystemInterrupt() {
        guard isStarted else { return }
        apply(stateMachine.systemInterrupted())
    }

    private func apply(_ effect: OptionHoldEffect) {
        switch effect {
        case .none:
            syncWatchdog()
        case .scheduleReveal:
            scheduleReveal()
        case .cancelPending:
            cancelPendingReveal()
            stopWatchdog()
        case .dismissImmediately:
            cancelPendingReveal()
            stopWatchdog()
            onActiveChanged(false)
        }
    }

    private func scheduleReveal() {
        cancelPendingReveal()
        let expected = revealGeneration
        startWatchdog()

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.revealGeneration == expected else { return }
                self.revealWorkItem = nil

                if NSEvent.pressedMouseButtons != 0 {
                    self.handleKeyOrPointerInterrupt()
                    return
                }
                let liveMask = Self.modifierMask(from: NSEvent.modifierFlags)
                guard liveMask.isPureOption else {
                    self.handleFlagsChanged(liveMask)
                    return
                }
                if self.stateMachine.holdTimerFired() {
                    self.syncWatchdog()
                    self.onActiveChanged(true)
                }
            }
        }
        revealWorkItem = work

        if holdDelay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
        }
    }

    private func cancelPendingReveal() {
        revealWorkItem?.cancel()
        revealWorkItem = nil
        revealGeneration += 1
    }

    private func syncWatchdog() {
        if stateMachine.state == .pending || stateMachine.state == .active {
            startWatchdog()
        } else {
            stopWatchdog()
        }
    }

    private func startWatchdog() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                if NSEvent.pressedMouseButtons != 0 {
                    self.handleKeyOrPointerInterrupt()
                    return
                }
                let liveMask = Self.modifierMask(from: NSEvent.modifierFlags)
                if !liveMask.isPureOption {
                    self.handleFlagsChanged(liveMask)
                }
            }
        }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }
}
