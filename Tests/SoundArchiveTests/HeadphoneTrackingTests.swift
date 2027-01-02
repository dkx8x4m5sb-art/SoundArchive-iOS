import XCTest
import Foundation
@testable import SoundArchive

final class HeadphoneTrackingTests: XCTestCase {
    /// 按 Android Head Tracker 规范构造，仅包含本测试用到的描述字段。
    private func descriptor(input: UInt8 = 1, identity: UInt8 = 2, v2: Bool = false, uid: Bool = false) -> Data {
        var bytes: [UInt8] = [0x06, 0x20, 0, 0x09, 0xe1, 0xa1, 1, 0x85, identity,
                              0x0a, 8, 3, 0x75, 8, 0x95, v2 ? 25 : 23, 0xb1, 3]
        if uid { bytes += [0x0a, 2, 3, 0x95, 16, 0xb1, 3] }
        bytes += [0x85, input, 0x16, 1, 0x80, 0x26, 0xff, 0x7f, 0x75, 16, 0x95, 3,
                  0x0a, 0x44, 5, 0x81, 2, 0x0a, 0x45, 5, 0x81, 2,
                  0x75, 8, 0x95, 1, 0x0a, 0x46, 5, 0x81, 2, 0xc0]
        return Data(bytes)
    }

    func testVariableReportNumbersAndIdentityPrivacy() throws {
        let map = descriptor(input: 7, identity: 8, v2: true, uid: true)
        let layout = try XCTUnwrap(TrackerLayout.parse(map).first)
        XCTAssertEqual(layout.inputID, 7)
        XCTAssertEqual(layout.identityID, 8)
        let magic = Data("#AndroidHeadTracker#2.0#1".utf8)
        let raw = magic + Data(repeating: 0xbb, count: 16)
        XCTAssertEqual(layout.marker(raw), magic)
        XCTAssertEqual(layout.marker(Data([8]) + raw), magic)
        XCTAssertNil(layout.marker(Data([2]) + raw))
        XCTAssertNil(layout.marker(magic))
        XCTAssertNil(layout.marker(Data("#AndroidHeadTracker#2.0#2".utf8) + raw.suffix(16)))
        let report = Data(repeating: 0, count: 13)
        XCTAssertEqual(layout.payload(report), report)
        XCTAssertEqual(layout.payload(Data([7]) + report), report)
        XCTAssertNil(layout.payload(Data([1]) + report))
        XCTAssertNil(layout.payload(report.dropLast()))
        XCTAssertFalse(TrackerServices.mayActivate(layout, primary: true, uuid: "1812", requested: true))
    }

    func testCannotMixReportsBetweenCollectionsOrAcceptTruncatedInput() {
        let map = descriptor()
        XCTAssertTrue(TrackerPacket.validMap(map))
        for n in 0..<map.count { XCTAssertFalse(TrackerPacket.validMap(map.prefix(n))) }
        XCTAssertTrue(TrackerLayout.parse(map + map).isEmpty)
        XCTAssertEqual(TrackerLayout.parse(map + descriptor(input: 3, identity: 4, v2: true)).count, 2)
        var bogus = map
        bogus[4] = 0x06
        XCTAssertFalse(TrackerPacket.validMap(bogus))
        bogus = map
        bogus[bogus.count - 5] = 0x42
        XCTAssertFalse(TrackerPacket.validMap(bogus))
        XCTAssertFalse(TrackerPacket.validMap(Data(repeating: 0x80, count: 5000)))
        XCTAssertFalse(TrackerPacket.validMap(map + Data([0xfe])))
    }

    func testOnlyPrimaryStandardTrackerPermitsOptedInPowerRequest() throws {
        let layout = try XCTUnwrap(TrackerLayout.parse(descriptor()).first)
        XCTAssertTrue(TrackerServices.mayActivate(layout, primary: true, uuid: "1812", requested: true))
        XCTAssertFalse(TrackerServices.mayActivate(layout, primary: false, uuid: "1812", requested: true))
        XCTAssertFalse(TrackerServices.mayActivate(layout, primary: true, uuid: "1812", requested: false))
        for id in TrackerServices.sony {
            XCTAssertTrue(TrackerServices.mayInspect(id, xm5: true))
            XCTAssertFalse(TrackerServices.mayInspect(id, xm5: false))
            XCTAssertFalse(TrackerServices.mayActivate(layout, primary: true, uuid: id, requested: true))
        }
        for id in ["FE2C", "180A", "FE03", "15190001-12F4-C226-88ED-2AC5579F2A85",
                   "DC405470-A351-4A59-97D8-2E2E3B207FBB"] {
            XCTAssertFalse(TrackerServices.mayInspect(id, xm5: true))
        }
    }

    func testCallbackPollRetryOnlyWhenSilent() {
        var state = MotionAcquisition(at: 0)
        XCTAssertNil(state.transition(at: 2, silent: true, error: false))
        XCTAssertNil(state.transition(at: 3, silent: false, error: false))
        XCTAssertNil(state.transition(at: 4, silent: true, error: false))
        XCTAssertEqual(state.transition(at: 5.6, silent: true, error: false), .poll)
        XCTAssertNil(state.transition(at: 6, silent: true, error: true))
        XCTAssertEqual(state.transition(at: 8.2, silent: true, error: false), .retry)
        XCTAssertNil(state.transition(at: 14, silent: true, error: false))
        var error = MotionAcquisition(at: 0)
        XCTAssertEqual(error.transition(at: 0.1, silent: true, error: true), .poll)
    }

    func testIntakeCountsAndNeverRefreshesCachedTimestamps() {
        var intake = MotionIntake()
        let initial = PoseSample(time: 10, pose: HeadPose())
        XCTAssertNotNil(intake.consume(initial, at: 10.1))
        for _ in 0..<200 { XCTAssertNil(intake.consume(initial, at: 11)) }
        XCTAssertEqual(intake.distinct, 1)
        XCTAssertNil(intake.consume(PoseSample(time: 11, pose: HeadPose()), at: 12))
        XCTAssertNil(intake.consume(PoseSample(time: 99999, pose: HeadPose()), at: 12))
        XCTAssertNil(intake.consume(PoseSample(time: 12, pose: HeadPose(yaw: .nan)), at: 12))
        XCTAssertEqual(intake.outdated, 2)
        XCTAssertEqual(intake.invalid, 1)
        XCTAssertNotNil(intake.consume(PoseSample(time: 12.1, pose: HeadPose()), at: 12.1))
    }

    func testRealistic25HzSequenceRotatesSoundStageDespiteZeroVelocity() throws {
        let layout = try XCTUnwrap(TrackerLayout.parse(descriptor()).first)
        var filter = TrackingFilter()
        var result = MotionEvidence()
        var prediction = false
        for i in 0..<72 {
            let degrees = 25.0 * sin(Double(i) * .pi / 21)
            var data = Data(repeating: 0, count: 14)
            data[0] = 1
            let signed = Int16((-degrees * 32767 / 180).rounded())
            data[5] = UInt8(truncatingIfNeeded: signed)
            data[6] = UInt8(truncatingIfNeeded: signed >> 8)
            let packet = try XCTUnwrap(TrackerPacket(try XCTUnwrap(layout.payload(data))))
            XCTAssertNil(packet.yawRate)
            let sample = PoseSample(time: Double(i) / 25, pose: packet.pose, epoch: packet.epoch, yawRate: packet.yawRate)
            let ready = filter.accept(sample)
            result.record(sample, relative: filter.measured, accepted: ready)
            if i == 10 { XCTAssertLessThan(filter.pose.position(azimuth: 0).x, -0.30) }
            if i == 32 { XCTAssertGreaterThan(filter.pose.position(azimuth: 0).x, 0.30) }
            if abs(filter.projected(latency: 0.05).yaw - filter.pose.yaw) > 1 { prediction = true }
        }
        XCTAssertEqual(filter.frequency, 25)
        XCTAssertTrue(prediction)
        XCTAssertTrue(result.verified)
        XCTAssertEqual(result.frames, 72)
        result.expire(at: 4)
        XCTAssertFalse(result.verified)
        XCTAssertTrue(result.lost)
    }

    func testStaticMotionSingleSpikeAndResetCannotVerifyBothSides() {
        var result = MotionEvidence()
        func frame(_ i: Int, _ yaw: Double, _ epoch: UInt8 = 1) {
            let pose = HeadPose(yaw: yaw)
            result.record(PoseSample(time: Double(i) / 25, pose: pose, epoch: epoch),
                          relative: pose, accepted: true)
        }
        for i in 0..<50 { frame(i, 0) }
        XCTAssertFalse(result.verified)
        frame(50, 90)
        for i in 51..<58 { frame(i, -25) }
        XCTAssertTrue(result.left)
        XCTAssertFalse(result.right)
        for i in 58..<72 { frame(i, 25, 2) }
        XCTAssertTrue(result.right)
        XCTAssertFalse(result.left)
        for i in 72..<90 { frame(i, -20, 2) }
        XCTAssertTrue(result.verified)
        result.resetAngles()
        XCTAssertFalse(result.verified)
        frame(90, 0, 2)
        frame(90, 90, 2)
        XCTAssertEqual(result.frames, 91)
    }

    func testCalibrationWithTiltedReferenceIsThreeDimensional() {
        let baseline = HeadPose(yaw: 0, pitch: 0, roll: 45)
        let turn = HeadPose(yaw: 30, pitch: 0, roll: 45).relative(to: baseline)
        XCTAssertEqual(turn.yaw, 22.20765, accuracy: 0.001)
        XCTAssertEqual(turn.pitch, 20.7048, accuracy: 0.001)
        XCTAssertEqual(baseline.relative(to: baseline), HeadPose())
        let pitch = HeadPose(yaw: 47, pitch: 32, roll: 0).relative(to: HeadPose(yaw: 47, pitch: 12))
        XCTAssertEqual(pitch.pitch, 20, accuracy: 0.001)
        XCTAssertEqual(pitch.yaw, 0, accuracy: 0.001)
    }

    func testSonyServiceCapabilityIsReadOnlyAndSeparateFromMotion() {
        var audit = MDRMotionAudit(functions: [0xb0, 0xb7])
        XCTAssertEqual(audit.queries, [[0xb0,0]])
        audit.receive([0xb1,0,3,0,1])
        XCTAssertNil(audit.sarServices)
        audit.receive([0xb1,0,2,0,1])
        XCTAssertEqual(audit.sarServices, [0,1])
        XCTAssertTrue(audit.summary.contains("SSCP"))
        XCTAssertTrue(audit.summary.contains("LOCA_APP"))
        XCTAssertFalse(audit.summary.contains("已验证"))
        var other = MDRMotionAudit(functions: [0xb7])
        other.receive([0xb1,0,2,0,1])
        XCTAssertNil(other.sarServices)
    }
}
