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
