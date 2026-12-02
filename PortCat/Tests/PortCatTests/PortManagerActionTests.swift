import XCTest
@testable import PortCat

final class PortManagerActionTests: XCTestCase {
    @MainActor
    func testUpgradeSkipsPortMissingFromLatestResults() async {
        let manager = PortManager()
        let previousResult = OutdatedPort(name: "wget", current: "1.0", latest: "1.1")

        await manager.upgrade(previousResult)

        XCTAssertEqual(manager.notice, "wget has no update pending.")
        XCTAssertFalse(manager.isBusy)
        XCTAssertFalse(manager.celebrating)
    }
}
