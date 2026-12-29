import XCTest
@testable import CodexTouchBarCore

final class OptionHoldStateMachineTests: XCTestCase {
    func testCleanHoldAndRelease() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.state, .idle)
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.state, .pending)
        XCTAssertTrue(machine.holdTimerFired())
        XCTAssertEqual(machine.state, .active)
        XCTAssertTrue(machine.isRevealed)
        XCTAssertEqual(machine.flagsChanged(.option), .none)
        XCTAssertFalse(machine.holdTimerFired())
        XCTAssertEqual(machine.flagsChanged([]), .dismissImmediately)
        XCTAssertEqual(machine.state, .idle)
        XCTAssertFalse(machine.isRevealed)
    }

    func testQuickTapCancelsBeforeReveal() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.flagsChanged([]), .cancelPending)
        XCTAssertEqual(machine.state, .idle)
        XCTAssertFalse(machine.holdTimerFired())
    }

    func testFnAloneIgnored() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.function), .none)
        XCTAssertEqual(machine.state, .idle)
        XCTAssertEqual(machine.flagsChanged([]), .none)
        XCTAssertEqual(machine.state, .idle)
    }

    func testFnAndOptionSuppressedEvenWhenFnReleasedFirst() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.function), .none)
        XCTAssertEqual(machine.flagsChanged([.function, .option]), .none)
        XCTAssertEqual(machine.state, .suppressed)
        // Releasing Fn while Option remains down must NOT reveal AgentBar.
        XCTAssertEqual(machine.flagsChanged(.option), .none)
        XCTAssertEqual(machine.state, .suppressed)
        XCTAssertFalse(machine.holdTimerFired())
        XCTAssertEqual(machine.flagsChanged([]), .none)
        XCTAssertEqual(machine.state, .idle)
        // Fresh pure Option press works normally afterwards.
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.state, .pending)
    }

    func testActiveOptionDismissedImmediatelyOnFnOrModifiers() {
        for conflict in [ModifierKeyMask.function, .command, .control, .shift] {
            var machine = OptionHoldStateMachine()
            XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
            XCTAssertTrue(machine.holdTimerFired())
            XCTAssertEqual(machine.flagsChanged([.option, conflict]), .dismissImmediately)
            XCTAssertEqual(machine.state, .suppressed)
            // Releasing the conflicting modifier before Option stays suppressed.
            XCTAssertEqual(machine.flagsChanged(.option), .none)
            XCTAssertEqual(machine.state, .suppressed)
            XCTAssertEqual(machine.flagsChanged([]), .none)
            XCTAssertEqual(machine.state, .idle)
        }
    }

    func testPendingOptionSuppressedOnModifierOrKeyOrPointer() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.flagsChanged([.option, .command]), .cancelPending)
        XCTAssertEqual(machine.state, .suppressed)
        XCTAssertEqual(machine.flagsChanged(.option), .none)
        XCTAssertEqual(machine.flagsChanged([]), .none)

        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.interruptedByKeyOrPointer(), .cancelPending)
        XCTAssertEqual(machine.state, .suppressed)
        XCTAssertEqual(machine.flagsChanged(.option), .none)
        XCTAssertEqual(machine.flagsChanged([]), .none)
    }

    func testActiveOptionDismissedOnKeyOrPointerAndLatchesSuppressed() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertTrue(machine.holdTimerFired())
        XCTAssertEqual(machine.interruptedByKeyOrPointer(), .dismissImmediately)
        XCTAssertEqual(machine.state, .suppressed)
        XCTAssertEqual(machine.interruptedByKeyOrPointer(), .none)
        XCTAssertEqual(machine.flagsChanged(.option), .none)
        XCTAssertEqual(machine.state, .suppressed)
        XCTAssertEqual(machine.flagsChanged([]), .none)
        XCTAssertEqual(machine.state, .idle)
    }

    func testSystemInterruptionResetsCleanly() {
        var machine = OptionHoldStateMachine()
        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertEqual(machine.systemInterrupted(), .cancelPending)
        XCTAssertEqual(machine.state, .idle)

        XCTAssertEqual(machine.flagsChanged(.option), .scheduleReveal)
        XCTAssertTrue(machine.holdTimerFired())
        XCTAssertEqual(machine.systemInterrupted(), .dismissImmediately)
        XCTAssertEqual(machine.state, .idle)
    }

    func testHarnessConfigTouchBarDisplayModeRoundTripAndClamping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbar-option-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.json")
        let initial = Data(#"{"futureKey":{"enabled":true},"refreshIntervalSeconds":45}"#.utf8)
        try initial.write(to: url)

        var config = HarnessConfig.load(from: url, environment: [:])
        XCTAssertEqual(config.touchBarDisplayMode, .auto)
        XCTAssertEqual(config.optionHoldDelayMs, 220)

        config.touchBarDisplayMode = .holdOption
        config.optionHoldDelayMs = 2500
        try config.save(to: url)

        let reloaded = HarnessConfig.load(from: url, environment: [:])
        XCTAssertEqual(reloaded.touchBarDisplayMode, .holdOption)
        XCTAssertEqual(reloaded.optionHoldDelayMs, 1000)
        XCTAssertEqual(reloaded.refreshIntervalSeconds, 45)

        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertNotNil(raw?["futureKey"])
        XCTAssertEqual(raw?["touchBarDisplayMode"] as? String, "holdOption")
        XCTAssertEqual(raw?["optionHoldDelayMs"] as? Int, 1000)

        let negative = HarnessConfig(optionHoldDelayMs: -50)
        XCTAssertEqual(negative.optionHoldDelayMs, 0)
    }
}
