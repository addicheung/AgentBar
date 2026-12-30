import AppKit
import ApplicationServices
import CodexTouchBarCore
import CoreGraphics

@MainActor
final class OptionKeyTouchBarMonitor {
    private static let idlePollInterval: TimeInterval = 0.04
    private static let idlePollTolerance: TimeInterval = 0.015
    private static let activePollInterval: TimeInterval = 0.02
    private static let activePollTolerance: TimeInterval = 0.005

    private var holdDelay: TimeInterval
    private let onActiveChanged: (Bool) -> Void
    private var poller: OptionHoldPoller
    private var isStarted = false
    private var isSystemSuspended = false

    private var globalFlagsMonitor: Any?
    private var globalPointerMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []

    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval?

    init(holdDelay: TimeInterval = 0.22, onActiveChanged: @escaping (Bool) -> Void) {
        let clamped = max(0, min(1.0, holdDelay))
        self.holdDelay = clamped
        self.onActiveChanged = onActiveChanged
        self.poller = OptionHoldPoller(holdDelay: clamped)
    }

    nonisolated static var isInputMonitoringTrusted: Bool {
        CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    nonisolated static func requestInputMonitoringAccess() {
        _ = CGRequestListenEventAccess()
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

    nonisolated static func modifierMask(from flags: CGEventFlags) -> ModifierKeyMask {
        var mask: ModifierKeyMask = []
        if flags.contains(.maskAlternate) { mask.insert(.option) }
        if flags.contains(.maskCommand) { mask.insert(.command) }
        if flags.contains(.maskControl) { mask.insert(.control) }
        if flags.contains(.maskShift) { mask.insert(.shift) }
        if flags.contains(.maskSecondaryFn) { mask.insert(.function) }
        return mask
    }

    private static var debugEnabled: Bool {
        ProcessInfo.processInfo.environment["CODEX_TOUCHBAR_DEBUG"] == "1"
    }

    private static func currentSample() -> OptionInputSample {
        let uptime = ProcessInfo.processInfo.systemUptime
        let modifiers = modifierMask(from: CGEventSource.flagsState(.combinedSessionState))
        // Read flagsChanged age before key/pointer ages so call-order skew cannot look like activity after Option.
        let flagsChangedAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
        let keyDownAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        let leftMouseAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        let rightMouseAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
        let otherMouseAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseDown)
        let scrollAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
        let pointerEventAge = min(min(leftMouseAge, rightMouseAge), min(otherMouseAge, scrollAge))
        let pressedMouseButtons = UInt32(truncatingIfNeeded: NSEvent.pressedMouseButtons)
        return OptionInputSample(
            uptime: uptime,
            modifiers: modifiers,
            flagsChangedAge: flagsChangedAge,
            keyDownAge: keyDownAge,
            pointerEventAge: pointerEventAge,
            pressedMouseButtons: pressedMouseButtons
        )
    }

    func updateHoldDelay(_ delay: TimeInterval) {
        let clamped = max(0, min(1.0, delay))
        holdDelay = clamped
        poller.updateHoldDelay(clamped)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isSystemSuspended = false
        poller = OptionHoldPoller(holdDelay: holdDelay)

        // If Option is already down while enabling this mode, stay suppressed until released.
        let initialModifiers = Self.modifierMask(from: CGEventSource.flagsState(.combinedSessionState))
        poller.seedInitialModifiers(initialModifiers)

        if Self.debugEnabled {
            NSLog(
                "CodexTouchBarHelper: option monitor started (holdDelay=%.3fs, inputMonitoringTrusted=%@, axTrusted=%@)",
                holdDelay,
                String(Self.isInputMonitoringTrusted),
                String(AXIsProcessTrusted())
            )
        }

        // Optional passive event monitors act as instant accelerators when macOS delivers them.
        // Zero-permission CGEventSource polling below ensures Option detection and conflict checks always work.
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollNow()
            }
        }

        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExternalInterrupt()
            }
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExternalInterrupt()
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            let type = event.type
            Task { @MainActor [weak self] in
                if type == .flagsChanged {
                    self?.pollNow()
                } else {
                    self?.handleExternalInterrupt()
                }
            }
            return event
        }

        let center = NSWorkspace.shared.notificationCenter
        let suspendNotifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        let resumeNotifications: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]

        workspaceObservers = suspendNotifications.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemSuspend()
                }
            }
        } + resumeNotifications.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemResume()
                }
            }
        }

        syncPollTimer()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        isSystemSuspended = false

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

        invalidatePollTimer()

        let wasActive = poller.isRevealed
        poller = OptionHoldPoller(holdDelay: holdDelay)
        if wasActive {
            onActiveChanged(false)
        }
    }

    // MARK: - Polling & Event Handling

    private func pollNow() {
        guard isStarted, !isSystemSuspended else { return }
        let sample = Self.currentSample()
        let decision = poller.process(sample)
        syncPollTimer()
        apply(decision)
    }

    private func handleExternalInterrupt() {
        guard isStarted, !isSystemSuspended else { return }
        let decision = poller.interruptedByExternalEvent()
        syncPollTimer()
        apply(decision)
    }

    private func handleSystemSuspend() {
        guard isStarted else { return }
        isSystemSuspended = true
        invalidatePollTimer()
        apply(poller.systemInterrupted())
    }

    private func handleSystemResume() {
        guard isStarted else { return }
        isSystemSuspended = false
        let liveModifiers = Self.modifierMask(from: CGEventSource.flagsState(.combinedSessionState))
        poller.seedInitialModifiers(liveModifiers)
        syncPollTimer()
    }

    private func apply(_ decision: OptionPollDecision) {
        switch decision {
        case .noChange:
            break
        case .show:
            if Self.debugEnabled {
                NSLog("CodexTouchBarHelper: option hold reveal")
            }
            onActiveChanged(true)
        case .hide:
            if Self.debugEnabled {
                NSLog("CodexTouchBarHelper: option hold hide")
            }
            onActiveChanged(false)
        }
    }

    private func syncPollTimer() {
        guard isStarted, !isSystemSuspended else {
            invalidatePollTimer()
            return
        }
        let desiredInterval = poller.isOptionTrackingActive ? Self.activePollInterval : Self.idlePollInterval
        let desiredTolerance = poller.isOptionTrackingActive ? Self.activePollTolerance : Self.idlePollTolerance
        if currentPollInterval == desiredInterval, pollTimer != nil {
            return
        }
        invalidatePollTimer()
        currentPollInterval = desiredInterval
        let timer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollNow()
            }
        }
        timer.tolerance = desiredTolerance
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func invalidatePollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = nil
    }
}
