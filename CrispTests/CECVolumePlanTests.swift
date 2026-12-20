import XCTest

/// Drive actual requests and completions with no wall-clock waits or HDMI device.
final class CECVolumePlanTests: XCTestCase {
    private typealias Plan = CECVolumePlan

    private func connected(_ level: Int = 40) -> Plan {
        var plan = Plan()
        plan.submit(.read)
        XCTAssertEqual(plan.complete(plan.revision, .status(.init(level: level, muted: false))),
                       .confirmed(.init(level: level, muted: false)))
        return plan
    }

    func testInitialProbeRequiresAReply() {
        var plan = Plan()
        plan.submit(.read)
        XCTAssertEqual(plan.complete(plan.revision, .status(nil)), .unsupported)
        XCTAssertEqual(plan.work, .idle)
    }

    func testNewKeysPreemptSlowReadWithoutWaitingForItsTimeout() {
        for key in [CECVolume.Key.down, .mute] {
            var plan = connected()
            plan.submit(.read)
            let slow = plan.revision
            XCTAssertTrue(plan.submit(.key(key)))
            XCTAssertEqual(plan.work, .press(key))
            XCTAssertNil(plan.complete(slow, .status(nil)))
            XCTAssertEqual(plan.work, .press(key))
        }
    }

    func testOldPressFailureCannotCancelNewDrag() {
        var plan = connected()
        plan.submit(.key(.up))
        let old = plan.revision
        plan.submit(.beginDrag)
        plan.submit(.target(34))
        XCTAssertNil(plan.complete(old, .pressed(false)))
        XCTAssertEqual(plan.work, .read(after: 620))
        plan.complete(plan.revision, .status(.init(level: 43, muted: false)))
        XCTAssertEqual(plan.work, .read(after: 650))
        plan.complete(plan.revision, .status(.init(level: 43, muted: false)))
        XCTAssertEqual(plan.work, .press(.down))
    }

    func testFailedFinalReadEndsWaitingAndAllowsFreshInput() {
        var plan = connected()
        plan.submit(.target(100))
        for delay in [350, 1_000, 2_000, 2_000] {
            XCTAssertNil(plan.complete(plan.revision, .status(nil)))
            XCTAssertEqual(plan.work, .read(after: delay))
        }
        XCTAssertEqual(plan.complete(plan.revision, .status(nil)), .unconfirmed)
        XCTAssertEqual(plan.work, .idle)
        XCTAssertTrue(plan.submit(.key(.up)))
        XCTAssertEqual(plan.work, .press(.up))
    }

    func testLimitPressPreservesTargetAndReversalCancelsBacklog() {
        var plan = connected()
        plan.submit(.target(100))
        plan.complete(plan.revision, .status(.init(level: 40, muted: false)))
        XCTAssertFalse(plan.submit(.key(.up)))
        for _ in 0..<8 {
            XCTAssertEqual(plan.work, .press(.up))
            plan.complete(plan.revision, .pressed(true))
        }
        XCTAssertEqual(plan.work, .read(after: 620))
        plan.complete(plan.revision, .status(.init(level: 64, muted: false)))
        XCTAssertEqual(plan.work, .press(.up))
        let old = plan.revision
        plan.submit(.key(.down))
        plan.complete(old, .pressed(false))
        XCTAssertEqual(plan.work, .press(.down))
        plan.complete(plan.revision, .pressed(true))
        XCTAssertEqual(plan.work, .read(after: 620))
    }

    func testInterruptedReadCannotMoveSliderBackToOldTarget() {
        var plan = connected()
        plan.submit(.target(100))
        let old = plan.revision
        plan.submit(.beginDrag)
        plan.submit(.target(37))
        XCTAssertNil(plan.complete(old, .status(.init(level: 100, muted: false))))
        XCTAssertEqual(plan.work, .read(after: 0))
        plan.complete(plan.revision, .status(.init(level: 40, muted: false)))
        XCTAssertEqual(plan.work, .press(.down))
    }

    func testLateReplyAfterBurstDoesNotSendExtraKeys() {
        var plan = connected()
        plan.submit(.target(100))
        plan.complete(plan.revision, .status(.init(level: 40, muted: false)))
        plan.complete(plan.revision, .pressed(false))
        for _ in 0..<4 { XCTAssertNil(plan.complete(plan.revision, .status(nil))) }
        let late = CECVolume.Status(level: 43, muted: false)
        XCTAssertEqual(plan.complete(plan.revision, .status(late)), .confirmed(late))
        XCTAssertEqual(plan.work, .idle)
    }

    func testOnlyRepeatsExpireDuringSlowTransmission() {
        var plan = connected()
        let now = ContinuousClock.now
        plan.submit(.key(.down), now: now)
        plan.submit(.key(.down), now: now)
        plan.complete(plan.revision, .pressed(true), now: now + .seconds(1))
        XCTAssertEqual(plan.work, .read(after: 620))
        XCTAssertTrue(plan.submit(.key(.mute)))
        XCTAssertEqual(plan.work, .press(.mute))
    }

    func testDragStopsOnStallCrossingOrReversal() {
        for level in [40, 37, 43, 39] {
            var plan = connected()
            plan.submit(.target(39))
            plan.complete(plan.revision, .status(.init(level: 40, muted: false)))
            XCTAssertEqual(plan.work, .press(.down))
            plan.complete(plan.revision, .pressed(true))
            let result = CECVolume.Status(level: level, muted: false)
            XCTAssertEqual(plan.complete(plan.revision, .status(result)), .confirmed(result))
            XCTAssertEqual(plan.work, .idle)
        }
    }

    func testTwelveTapsAndALateLevelDoNotSnapBack() {
        var plan = connected(0)
        var previous = 0.0
        for _ in 0..<12 {
            plan.submit(.key(.up))
            let next = plan.keyPreview ?? 0
            XCTAssertTrue(next > previous)
            previous = next
            plan.complete(plan.revision, .pressed(true))
        }
        XCTAssertEqual(plan.keyPreview, 33)
        let actual = CECVolume.Status(level: 34, muted: false)
        XCTAssertEqual(plan.complete(plan.revision, .status(actual)), .confirmed(actual))
        XCTAssertNil(plan.keyPreview)

        // Use the measured fractional step for the next run.
        for _ in 0..<7 {
            plan.submit(.key(.up))
            plan.complete(plan.revision, .pressed(true))
        }
        XCTAssertEqual(plan.keyPreview, 51)
    }

    func testTransientBackwardsReportNeedsOneMoreRead() {
        var plan = connected(50)
        for _ in 0..<4 {
            plan.submit(.key(.down))
            plan.complete(plan.revision, .pressed(true))
        }
        XCTAssertEqual(plan.keyPreview, 41)
        XCTAssertNil(plan.complete(plan.revision, .status(.init(level: 45, muted: false))))
        XCTAssertEqual(plan.work, .read(after: 650))
        // Even a real correction must eventually be shown.
        let actual = CECVolume.Status(level: 42, muted: false)
        XCTAssertEqual(plan.complete(plan.revision, .status(actual)), .confirmed(actual))
        XCTAssertEqual(plan.work, .idle)
    }

    func testUnsentRepeatsDoNotMovePreview() {
        var plan = connected()
        let now = ContinuousClock.now
        for _ in 0..<12 { plan.submit(.key(.up), now: now) }
        XCTAssertEqual(plan.keyPreview, 43)
        plan.complete(plan.revision, .pressed(true), now: now + .seconds(1))
        XCTAssertEqual(plan.keyPreview, 43)
        XCTAssertEqual(plan.work, .read(after: 620))
    }

    func testRapidWheelIsBoundedAndStopsAtDisconnect() {
        var plan = connected()
        for _ in 0..<20 { plan.submit(.key(.up)) }
        for _ in 0..<4 {
            XCTAssertEqual(plan.work, .press(.up))
            plan.complete(plan.revision, .pressed(true))
        }
        XCTAssertEqual(plan.work, .read(after: 620))
        let old = plan.revision
        plan.invalidate()
        XCTAssertNil(plan.complete(old, .status(.init(level: 52, muted: false))))
        XCTAssertEqual(plan.work, .idle)
        XCTAssertFalse(plan.submit(.key(.up)))
    }
}
