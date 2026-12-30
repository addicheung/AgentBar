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

    func testPollerCleanHoldWithFlagsAgeBackfillAndRelease() {
        var poller = OptionHoldPoller(holdDelay: 0.22)
        XCTAssertFalse(poller.isOptionTrackingActive)
        XCTAssertFalse(poller.isRevealed)

        // First poll observes Option down 40ms ago; should backfill hold start by 40ms.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.00,
            modifiers: .option,
            flagsChangedAge: 0.04,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertTrue(poller.isOptionTrackingActive)
        XCTAssertFalse(poller.isRevealed)

        // At +0.16s (0.20s elapsed < 0.22s), still pending.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.16,
            modifiers: .option,
            flagsChangedAge: 0.20,
            keyDownAge: 10.16,
            pointerEventAge: 10.16,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertFalse(poller.isRevealed)

        // At +0.18s (0.22s elapsed >= 0.22s), reveal fires.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.18,
            modifiers: .option,
            flagsChangedAge: 0.22,
            keyDownAge: 10.18,
            pointerEventAge: 10.18,
            pressedMouseButtons: 0
        )), .show)
        XCTAssertTrue(poller.isRevealed)

        // Release hides immediately.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.30,
            modifiers: [],
            flagsChangedAge: 0.01,
            keyDownAge: 10.30,
            pointerEventAge: 10.30,
            pressedMouseButtons: 0
        )), .hide)
        XCTAssertFalse(poller.isRevealed)
        XCTAssertFalse(poller.isOptionTrackingActive)
    }

    func testPollerKeyPressedJustBeforeOptionDoesNotSuppress() {
        var poller = OptionHoldPoller(holdDelay: 0.20)
        // flagsChangedAge=0.05 (origin=99.95), keyDownAge=0.06 (key=99.94 < origin).
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.00,
            modifiers: .option,
            flagsChangedAge: 0.05,
            keyDownAge: 0.06,
            pointerEventAge: 5.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .pending)

        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.16,
            modifiers: .option,
            flagsChangedAge: 0.21,
            keyDownAge: 0.22,
            pointerEventAge: 5.16,
            pressedMouseButtons: 0
        )), .show)
        XCTAssertTrue(poller.isRevealed)
    }

    func testPollerKeyPressedAfterOptionSuppressesUntilRelease() {
        var poller = OptionHoldPoller(holdDelay: 0.20)
        // Option went down at 99.96, key pressed at 99.99 (between two polls).
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.00,
            modifiers: .option,
            flagsChangedAge: 0.04,
            keyDownAge: 0.01,
            pointerEventAge: 5.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .suppressed)

        // Even well past holdDelay, remains suppressed until Option is released.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.50,
            modifiers: .option,
            flagsChangedAge: 0.54,
            keyDownAge: 0.51,
            pointerEventAge: 5.5,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertFalse(poller.isRevealed)

        // Release resets to idle.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 100.60,
            modifiers: [],
            flagsChangedAge: 0.01,
            keyDownAge: 0.61,
            pointerEventAge: 5.6,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .idle)
    }

    func testPollerKeyPressedWhileRevealedDismissesAndLatchesSuppressed() {
        var poller = OptionHoldPoller(holdDelay: 0.10)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 200.00,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 200.12,
            modifiers: .option,
            flagsChangedAge: 0.13,
            keyDownAge: 10.12,
            pointerEventAge: 10.12,
            pressedMouseButtons: 0
        )), .show)

        // Key press while revealed hides immediately and latches suppressed.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 200.20,
            modifiers: .option,
            flagsChangedAge: 0.21,
            keyDownAge: 0.01,
            pointerEventAge: 10.20,
            pressedMouseButtons: 0
        )), .hide)
        XCTAssertEqual(poller.machine.state, .suppressed)

        // Staying on Option does not re-reveal.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 200.60,
            modifiers: .option,
            flagsChangedAge: 0.61,
            keyDownAge: 0.41,
            pointerEventAge: 10.60,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertFalse(poller.isRevealed)
    }

    func testPollerPointerActivitySuppressesAndDismisses() {
        var poller = OptionHoldPoller(holdDelay: 0.10)
        // Pointer button already held suppresses before reveal.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 300.00,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 1
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .suppressed)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 300.05,
            modifiers: [],
            flagsChangedAge: 0.01,
            keyDownAge: 10.05,
            pointerEventAge: 10.05,
            pressedMouseButtons: 0
        )), .noChange)

        // Clean reveal followed by scroll/click age newer than Option press dismisses.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 301.00,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 301.12,
            modifiers: .option,
            flagsChangedAge: 0.13,
            keyDownAge: 10.12,
            pointerEventAge: 10.12,
            pressedMouseButtons: 0
        )), .show)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 301.20,
            modifiers: .option,
            flagsChangedAge: 0.21,
            keyDownAge: 10.20,
            pointerEventAge: 0.02,
            pressedMouseButtons: 0
        )), .hide)
        XCTAssertEqual(poller.machine.state, .suppressed)
    }

    func testPollerFnInteractionsAndDismissal() {
        var poller = OptionHoldPoller(holdDelay: 0.10)
        // Fn alone ignored.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 400.00,
            modifiers: .function,
            flagsChangedAge: 0.01,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .idle)

        // Fn+Option stays suppressed even when Fn released first.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 400.05,
            modifiers: [.function, .option],
            flagsChangedAge: 0.01,
            keyDownAge: 10.05,
            pointerEventAge: 10.05,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 400.30,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 10.30,
            pointerEventAge: 10.30,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.machine.state, .suppressed)

        // Release resets, then pure Option reveals, then Option+Fn hides immediately.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 400.40,
            modifiers: [],
            flagsChangedAge: 0.01,
            keyDownAge: 10.40,
            pointerEventAge: 10.40,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 401.00,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 11.0,
            pointerEventAge: 11.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 401.12,
            modifiers: .option,
            flagsChangedAge: 0.13,
            keyDownAge: 11.12,
            pointerEventAge: 11.12,
            pressedMouseButtons: 0
        )), .show)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 401.20,
            modifiers: [.option, .function],
            flagsChangedAge: 0.01,
            keyDownAge: 11.20,
            pointerEventAge: 11.20,
            pressedMouseButtons: 0
        )), .hide)
        XCTAssertEqual(poller.machine.state, .suppressed)
    }

    func testPollerSeedInitialModifiersAndSystemInterrupt() {
        var poller = OptionHoldPoller(holdDelay: 0.10)
        poller.seedInitialModifiers(.option)
        XCTAssertEqual(poller.machine.state, .suppressed)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 500.50,
            modifiers: .option,
            flagsChangedAge: 0.50,
            keyDownAge: 10.0,
            pointerEventAge: 10.0,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertFalse(poller.isRevealed)

        // After releasing Option, a fresh hold works normally and systemInterrupted dismisses cleanly.
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 500.60,
            modifiers: [],
            flagsChangedAge: 0.01,
            keyDownAge: 10.1,
            pointerEventAge: 10.1,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 501.00,
            modifiers: .option,
            flagsChangedAge: 0.01,
            keyDownAge: 10.5,
            pointerEventAge: 10.5,
            pressedMouseButtons: 0
        )), .noChange)
        XCTAssertEqual(poller.process(OptionInputSample(
            uptime: 501.12,
            modifiers: .option,
            flagsChangedAge: 0.13,
            keyDownAge: 10.62,
            pointerEventAge: 10.62,
            pressedMouseButtons: 0
        )), .show)
        XCTAssertEqual(poller.systemInterrupted(), .hide)
        XCTAssertEqual(poller.machine.state, .idle)
        XCTAssertFalse(poller.isOptionTrackingActive)
    }
}
