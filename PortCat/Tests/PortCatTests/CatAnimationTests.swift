import XCTest
@testable import PortCat

final class CatAnimationTests: XCTestCase {
    func testWaveRestartsOnlyForNewUpdates() {
        var wave = UpdateWave()
        let first = Date(timeIntervalSinceReferenceDate: 50)
        let second = first.addingTimeInterval(60)
        wave.observe([], at: first)
        XCTAssertNil(wave.startedAt)

        wave.observe(["MacPorts:git@1", "MacPorts:wget@2"], at: first)
        wave.observe(["MacPorts:wget@2", "MacPorts:git@1"], at: second)
        wave.observe(["MacPorts:git@1"], at: second)
        XCTAssertEqual(wave.startedAt, first)

        wave.observe(["MacPorts:git@2"], at: second)
        XCTAssertEqual(wave.startedAt, second)
    }

    func testWavePlaysTwiceAndReturnsToItsFirstPose() {
        let mood = CatMood.waving
        let count = 6
        let step = 1 / mood.fps
        let start = Date(timeIntervalSinceReferenceDate: 50)
        XCTAssertEqual(mood.frameIndex(at: step, count: count), 1)
        XCTAssertEqual(mood.frameIndex(at: Double(count + 1) * step, count: count), 1)
        XCTAssertEqual(mood.frameIndex(at: Double(2 * count - 1) * step, count: count), count - 1)
        XCTAssertEqual(mood.frameIndex(at: mood.waveDuration(count: count) + step, count: count), 0)
        XCTAssertEqual(mood.waveFrameDates(startingAt: start, count: count).last,
                       start.addingTimeInterval(2 * Double(count) * step))
    }
}
