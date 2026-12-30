import Foundation

public enum TouchBarDisplayMode: String, Codable, Equatable, Sendable {
    case auto
    case holdOption
}

public struct ModifierKeyMask: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let option = ModifierKeyMask(rawValue: 1 << 0)
    public static let command = ModifierKeyMask(rawValue: 1 << 1)
    public static let control = ModifierKeyMask(rawValue: 1 << 2)
    public static let shift = ModifierKeyMask(rawValue: 1 << 3)
    public static let function = ModifierKeyMask(rawValue: 1 << 4)

    public static let conflictingWithOption: ModifierKeyMask = [
        .command,
        .control,
        .shift,
        .function
    ]

    public var isPureOption: Bool {
        contains(.option) && intersection(.conflictingWithOption).isEmpty
    }
}

public enum OptionHoldState: Equatable, Sendable {
    case idle
    case pending
    case active
    case suppressed
}

public enum OptionHoldEffect: Equatable, Sendable {
    case none
    case scheduleReveal
    case cancelPending
    case dismissImmediately
}

public struct OptionHoldStateMachine: Equatable, Sendable {
    public private(set) var state: OptionHoldState = .idle

    public init() {}

    public var isRevealed: Bool {
        state == .active
    }

    public mutating func flagsChanged(_ mask: ModifierKeyMask) -> OptionHoldEffect {
        if !mask.contains(.option) {
            switch state {
            case .idle, .suppressed:
                state = .idle
                return .none
            case .pending:
                state = .idle
                return .cancelPending
            case .active:
                state = .idle
                return .dismissImmediately
            }
        }

        if mask.isPureOption {
            switch state {
            case .idle:
                state = .pending
                return .scheduleReveal
            case .pending, .active, .suppressed:
                return .none
            }
        }

        // Option is held alongside Fn, Command, Control, or Shift:
        // suppress until Option is fully released so releasing the other key first never triggers reveal.
        switch state {
        case .idle, .suppressed:
            state = .suppressed
            return .none
        case .pending:
            state = .suppressed
            return .cancelPending
        case .active:
            state = .suppressed
            return .dismissImmediately
        }
    }

    public mutating func holdTimerFired() -> Bool {
        guard state == .pending else { return false }
        state = .active
        return true
    }

    public mutating func interruptedByKeyOrPointer() -> OptionHoldEffect {
        switch state {
        case .idle:
            return .none
        case .pending:
            state = .suppressed
            return .cancelPending
        case .active:
            state = .suppressed
            return .dismissImmediately
        case .suppressed:
            return .none
        }
    }

    public mutating func systemInterrupted() -> OptionHoldEffect {
        switch state {
        case .idle, .suppressed:
            state = .idle
            return .none
        case .pending:
            state = .idle
            return .cancelPending
        case .active:
            state = .idle
            return .dismissImmediately
        }
    }
}

public struct OptionInputSample: Equatable, Sendable {
    public let uptime: TimeInterval
    public let modifiers: ModifierKeyMask
    public let flagsChangedAge: TimeInterval
    public let keyDownAge: TimeInterval
    public let pointerEventAge: TimeInterval
    public let pressedMouseButtons: UInt32

    public init(
        uptime: TimeInterval,
        modifiers: ModifierKeyMask,
        flagsChangedAge: TimeInterval,
        keyDownAge: TimeInterval,
        pointerEventAge: TimeInterval,
        pressedMouseButtons: UInt32
    ) {
        self.uptime = uptime
        self.modifiers = modifiers
        self.flagsChangedAge = flagsChangedAge
        self.keyDownAge = keyDownAge
        self.pointerEventAge = pointerEventAge
        self.pressedMouseButtons = pressedMouseButtons
    }
}

public enum OptionPollDecision: Equatable, Sendable {
    case noChange
    case show
    case hide
}

public struct OptionHoldPoller: Equatable, Sendable {
    public private(set) var machine = OptionHoldStateMachine()
    public private(set) var holdDelay: TimeInterval
    private var eventOriginAt: TimeInterval?
    private var holdStartedAt: TimeInterval?
    private let eventGraceSeconds: TimeInterval = 0.005

    public init(holdDelay: TimeInterval = 0.22) {
        self.holdDelay = max(0, min(1.0, holdDelay))
    }

    public var isRevealed: Bool {
        machine.isRevealed
    }

    public var isOptionTrackingActive: Bool {
        machine.state != .idle
    }

    public mutating func updateHoldDelay(_ delay: TimeInterval) {
        holdDelay = max(0, min(1.0, delay))
    }

    public mutating func seedInitialModifiers(_ modifiers: ModifierKeyMask) {
        eventOriginAt = nil
        holdStartedAt = nil
        if modifiers.contains(.option) {
            _ = machine.flagsChanged(modifiers)
            _ = machine.interruptedByKeyOrPointer()
        }
    }

    public mutating func process(_ sample: OptionInputSample) -> OptionPollDecision {
        if !sample.modifiers.contains(.option) || !sample.modifiers.isPureOption {
            eventOriginAt = nil
            holdStartedAt = nil
            let effect = machine.flagsChanged(sample.modifiers)
            return effect == .dismissImmediately ? .hide : .noChange
        }

        if machine.state == .suppressed {
            return .noChange
        }

        if machine.state == .idle {
            _ = machine.flagsChanged(sample.modifiers)
            let rawFlagsAge = (sample.flagsChangedAge.isFinite && sample.flagsChangedAge >= 0 && sample.flagsChangedAge < 60)
                ? sample.flagsChangedAge
                : 0
            eventOriginAt = sample.uptime - rawFlagsAge
            holdStartedAt = sample.uptime - min(rawFlagsAge, 0.12)
        }

        let origin = eventOriginAt ?? sample.uptime
        let keyDownAfterOption = sample.keyDownAge.isFinite
            && sample.keyDownAge >= 0
            && sample.keyDownAge < 86_400
            && (sample.uptime - sample.keyDownAge) > origin + eventGraceSeconds
        let pointerAfterOption = sample.pointerEventAge.isFinite
            && sample.pointerEventAge >= 0
            && sample.pointerEventAge < 86_400
            && (sample.uptime - sample.pointerEventAge) > origin + eventGraceSeconds

        if sample.pressedMouseButtons != 0 || keyDownAfterOption || pointerAfterOption {
            eventOriginAt = nil
            holdStartedAt = nil
            let effect = machine.interruptedByKeyOrPointer()
            return effect == .dismissImmediately ? .hide : .noChange
        }

        if machine.state == .pending, sample.uptime - (holdStartedAt ?? sample.uptime) >= holdDelay {
            if machine.holdTimerFired() {
                return .show
            }
        }

        return .noChange
    }

    public mutating func interruptedByExternalEvent() -> OptionPollDecision {
        eventOriginAt = nil
        holdStartedAt = nil
        let effect = machine.interruptedByKeyOrPointer()
        return effect == .dismissImmediately ? .hide : .noChange
    }

    public mutating func systemInterrupted() -> OptionPollDecision {
        eventOriginAt = nil
        holdStartedAt = nil
        let effect = machine.systemInterrupted()
        return effect == .dismissImmediately ? .hide : .noChange
    }
}

