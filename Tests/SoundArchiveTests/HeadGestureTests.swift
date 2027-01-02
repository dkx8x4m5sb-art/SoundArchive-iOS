import XCTest
@testable import SoundArchive

final class HeadGestureTests: XCTestCase {
    func testTrainingPacketsAndCounts() {
        XCTAssertEqual(HeadGestureSession.start, [244,16,0])
        XCTAssertEqual(HeadGestureSession.finish, [244,16,1])
        var test = HeadGestureSession()
        test.begin()
        test.receive([245,16,0,0])
        XCTAssertTrue(test.entered)
        test.receive([249,16,0])
        test.receive([249,16,1])
        test.receive([249,16,0])
        XCTAssertEqual(test.nods, 2)
        XCTAssertEqual(test.shakes, 1)
        XCTAssertEqual(test.lastAction, "点头")
        XCTAssertTrue(test.requestEnd())
        test.receive([245,16,0,0])
        test.receive([249,16,1])
        XCTAssertEqual(test.shakes, 1)
        XCTAssertFalse(test.requestEnd())
        test.receive([245,16,1,1])
        XCTAssertEqual(test.phase, .finished)
    }

    func testRejectsUnsolicitedSettingsAndMalformedFrames() {
        var test = HeadGestureSession()
        test.receive([249,16,1])
        test.begin()
        for bytes: [UInt8] in [[],[245,16,0],[245,16,0,255],[249,15,1],[249,16,2],[249,16,0,1],[247,16,0]] {
            test.receive(bytes)
        }
        XCTAssertEqual(test.phase, .waiting)
        XCTAssertEqual(test.nods + test.shakes, 0)
        test.receive([249,16,1])
        XCTAssertFalse(test.entered)
        XCTAssertEqual(test.shakes, 1)
        test.receive([245,16,1,0])
        test.receive([249,16,1])
        XCTAssertEqual(test.shakes, 1)
        XCTAssertFalse(test.requestEnd())
    }

    func testTimeoutAndDisconnect() {
        var test = HeadGestureSession()
        test.begin()
        for _ in 1...19 { XCTAssertFalse(test.tick()) }
        XCTAssertTrue(test.tick())
        for _ in 1...4 { XCTAssertFalse(test.tick()) }
        XCTAssertEqual(test.phase, .uncertain)
        test.begin()
        test.receive([249,16,0])
        test.disconnect()
        XCTAssertFalse(test.busy)
        XCTAssertEqual(test.nods, 1)
        test.begin()
        XCTAssertEqual(test.nods, 0)
    }
}
