import XCTest

final class DDCReadCacheTests: XCTestCase {
    func testReplacementTVNeverInheritsOldMonitorVolume() {
        var cache = DDCReadCache()
        let old = cache.token(3)
        cache.store((40, 100), for: 3, code: 0x62, token: old)
        cache.store((65, 100), for: 4, code: 0x62, token: cache.token(4))
        cache.invalidate(3)
        XCTAssertNil(cache.read(3, 0x62))
        XCTAssertFalse(cache.store((42, 100), for: 3, code: 0x62, token: old))
        XCTAssertNil(cache.read(3, 0x62))
        XCTAssertEqual(cache.read(4, 0x62)?.current, 65)
        XCTAssertTrue(cache.store((20, 30), for: 3, code: 0x62, token: cache.token(3)))
        XCTAssertEqual(cache.read(3, 0x62)?.max, 30)
    }
}
