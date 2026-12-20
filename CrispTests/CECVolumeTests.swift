import XCTest

final class CECVolumeTests: XCTestCase {
    private final class Adapter: CECVolume.Registers {
        var tunnel: [UInt8] = [7, 1]
        var mask: [UInt8] = [0x10, 0x80]
        var received: [UInt8] = [0, 0, 0]
        var frames: [[UInt8]] = []
        var rejectPress = false
        var connected = true
        var writes: [UInt32] = []

        func read(_ address: UInt32, count: Int) throws -> [UInt8] {
            switch address {
            case 0x3000: return tunnel
            case 0x300e: return mask
            case 0x3002: return [0xd2]
            case 0x3003: return [0]
            case 0x3004: return [rejectPress && frames.last?[1] == 0x44 ? 0x40 : 0x10]
            case 0x3010: return Array(received.prefix(count))
            default: throw CECVolume.Failure.unavailable
            }
        }

        func write(_ address: UInt32, bytes: [UInt8]) throws {
            writes.append(address)
            if address == 0x3020 { frames.append(bytes) }
            if address == 0x3003, connected {
                switch frames.last?[1] {
                case 0x71: received = [4, 0x7a, 37]
                case 0x8f: received = [4, 0x90, 0]
                default: break
                }
            }
        }
    }

    func testRequiresMatchingTVReplyAndKnownLevel() {
        func parse(_ bytes: [UInt8], _ info: UInt8 = 0xd2) -> CECVolume.Status? {
            CECVolume.report(bytes, info: info, source: 4)
        }
        XCTAssertEqual(parse([4, 0x7a, 0xa5]), .init(level: 37, muted: true))
        XCTAssertEqual(parse([4, 0x7a, 0]), .init(level: 0, muted: false))
        XCTAssertNil(parse([4, 0x7a, 127]))
        XCTAssertNil(parse([4, 0x7a, 101]))
        XCTAssertNil(parse([0x54, 0x7a, 37]))
        XCTAssertNil(parse([8, 0x7a, 37]))
        XCTAssertNil(parse([4, 0x90, 0]))
        XCTAssertNil(parse([4, 0x7a]))
        XCTAssertNil(parse([4, 0x7a, 37], 0xd1))
        XCTAssertNil(parse([4, 0x7a, 37], 0x52))
        XCTAssertNil(parse([4, 0x7a, 37], 0xf2))
    }

    func testNoTunnelOrPlaybackAddressNeverWrites() {
        let adapter = Adapter()
        adapter.tunnel = [7, 0]
        XCTAssertThrowsError(try CECVolume(adapter))
        adapter.tunnel = [0, 1]
        XCTAssertThrowsError(try CECVolume(adapter))
        adapter.tunnel = [7, 1]
        adapter.mask = [0, 0x80]
        XCTAssertThrowsError(try CECVolume(adapter))
        XCTAssertTrue(adapter.writes.isEmpty)
    }

    func testTunnelingWithoutWireOrWithStaleReplyDoesNotQualify() throws {
        let adapter = Adapter()
        adapter.connected = false
        let wire = try CECVolume(adapter)
        XCTAssertThrowsError(try wire.status())
        adapter.received = [4, 0x7a, 37]
        XCTAssertThrowsError(try wire.status())
    }

    func testFreshUnchangedLevelAndRemoteKeys() throws {
        let adapter = Adapter()
        let wire = try CECVolume(adapter)
        XCTAssertEqual(try wire.status().level, 37)
        XCTAssertEqual(try wire.status().level, 37)
        try wire.press(.down)
        try wire.press(.mute)
        XCTAssertEqual(adapter.frames.suffix(4), [[0x40, 0x44, 0x42], [0x40, 0x45], [0x40, 0x44, 0x43], [0x40, 0x45]])
        XCTAssertTrue(Set(adapter.writes).isSubset(of: [0x3003, 0x3004, 0x3020]))
    }

    func testFailedPressStillReleasesWithoutRepeating() throws {
        let adapter = Adapter()
        adapter.mask = [0, 1]
        adapter.rejectPress = true
        let wire = try CECVolume(adapter)
        XCTAssertThrowsError(try wire.press(.up))
        XCTAssertEqual(adapter.frames, [[0x80, 0x44, 0x41], [0x80, 0x45]])
    }

    func testSliderStopsAtOrAcrossTargetAndOnNoProgress() {
        XCTAssertFalse(CECVolumeSession.canContinue(from: nil, to: 37, target: 37))
        XCTAssertTrue(CECVolumeSession.canContinue(from: nil, to: 37, target: 34))
        XCTAssertTrue(CECVolumeSession.canContinue(from: 37, to: 34, target: 31))
        XCTAssertTrue(CECVolumeSession.canContinue(from: 31, to: 34, target: 37))
        XCTAssertFalse(CECVolumeSession.canContinue(from: 37, to: 34, target: 34))
        XCTAssertFalse(CECVolumeSession.canContinue(from: 37, to: 34, target: 36))
        XCTAssertFalse(CECVolumeSession.canContinue(from: 37, to: 37, target: 80))
        XCTAssertFalse(CECVolumeSession.canContinue(from: 37, to: 36, target: 80))
    }

    func testStatusTimeoutCannotRemoveAnEstablishedControl() {
        let last = CECVolume.Status(level: 37, muted: false)
        XCTAssertEqual(CECVolumeSession.onReadFailure(confirmed: nil, misses: 1), .unsupported)
        XCTAssertEqual(CECVolumeSession.onReadFailure(confirmed: last, misses: 1), .retry(350))
        XCTAssertEqual(CECVolumeSession.onReadFailure(confirmed: last, misses: 3), .retry(2_000))
        XCTAssertEqual(CECVolumeSession.onReadFailure(confirmed: last, misses: 4), .stop)
        XCTAssertEqual(CECVolumeSession.onReadFailure(confirmed: last, misses: 100), .stop)
    }

    func testLimitPressCannotCancelADragToTheSameLimit() {
        XCTAssertTrue(CECVolumeSession.atLimit(.up, level: 100))
        XCTAssertTrue(CECVolumeSession.atLimit(.down, level: 0))
        XCTAssertFalse(CECVolumeSession.atLimit(.down, level: 100))
        XCTAssertFalse(CECVolumeSession.atLimit(.up, level: 0))
        XCTAssertFalse(CECVolumeSession.atLimit(.mute, level: 100))
        XCTAssertFalse(CECVolumeSession.atLimit(.up, level: 99))
    }

    func testWheelBacklogIsBoundedAndReversesImmediately() {
        var keys: [CECVolume.Key] = []
        for _ in 0..<20 { CECVolumeSession.enqueue(.up, in: &keys) }
        XCTAssertEqual(keys, [.up, .up, .up])
        XCTAssertFalse(CECVolumeSession.enqueue(.up, in: &keys))
        CECVolumeSession.enqueue(.down, in: &keys)
        XCTAssertEqual(keys, [.down])
        CECVolumeSession.enqueue(.mute, in: &keys)
        CECVolumeSession.enqueue(.mute, in: &keys)
        XCTAssertEqual(keys, [.mute])
    }

    func testDragBatchesShrinkNearTheRequestedLevel() {
        XCTAssertEqual(CECVolumeSession.burstSize(distance: 0, step: 3), 0)
        XCTAssertEqual(CECVolumeSession.burstSize(distance: 1, step: 3), 1)
        XCTAssertEqual(CECVolumeSession.burstSize(distance: 7, step: 3), 2)
        XCTAssertEqual(CECVolumeSession.burstSize(distance: 7, step: 4), 1)
        XCTAssertEqual(CECVolumeSession.burstSize(distance: 100, step: 1), 8)
    }
}
