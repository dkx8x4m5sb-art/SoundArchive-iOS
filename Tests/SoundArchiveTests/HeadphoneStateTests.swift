import XCTest
@testable import SoundArchive

final class HeadphoneStateTests: XCTestCase {
    private let versionReply: [UInt8] = [0x01, 0, 0, 0, 4, 0x10, 1, 1]
    private let presets = [MDREqPreset(id: 0, name: ""), MDREqPreset(id: 0x14, name: "Vocal")]

    func testHandshakeNeedsTwoDistinctStreamsAndValidReply() {
        for inputFirst in [true, false] {
            var handshake = MDRHandshake()
            XCTAssertNil(handshake.accept(versionReply))
            XCTAssertFalse(handshake.opened(input: inputFirst))
            XCTAssertFalse(handshake.opened(input: inputFirst))
            XCTAssertTrue(handshake.opened(input: !inputFirst))
            XCTAssertFalse(handshake.opened(input: inputFirst))
            XCTAssertNil(handshake.accept([0x01, 0]))
            XCTAssertNil(handshake.accept([0x23, 0, 0, 0, 0, 0, 0, 0]))
            XCTAssertTrue(handshake.awaitingReply)
            XCTAssertEqual(handshake.accept(versionReply), "0x00000410")
            XCTAssertFalse(handshake.awaitingReply)
            XCTAssertNil(handshake.accept(versionReply))
            XCTAssertFalse(handshake.opened(input: inputFirst))
        }
    }

    func testParserRecoversAfterLostEndMarkerAndInvalidSequence() {
        var parser = MDRFrameParser()
        let good = MDRFrameCodec.encode(type: 0x0C, seq: 1, payload: versionReply)
        let invalid = MDRFrameCodec.encode(type: 0x0C, seq: 2, payload: versionReply)
        XCTAssertTrue(parser.append(invalid).isEmpty)
        XCTAssertTrue(parser.append(Data(good.dropLast())).isEmpty)
        XCTAssertEqual(parser.append(good).map(\.payload), [versionReply])
    }

    func testPresetChangesOnlyAfterConfirmation() {
        var eq = HeadphoneEqualizer()
        eq.updatePresets(presets)
        eq.receive(0)
        XCTAssertFalse(eq.request(0))
        XCTAssertFalse(eq.request(0xFE))
        XCTAssertTrue(eq.request(0x14))
        XCTAssertEqual(eq.current, 0)
        XCTAssertFalse(eq.request(0x14))
        eq.receive(0)
        XCTAssertEqual(eq.pending, 0x14)
        eq.receive(0x14)
        XCTAssertNil(eq.pending)
        XCTAssertEqual(eq.current, 0x14)
        eq.expireRequest()
        XCTAssertFalse(eq.timedOut)
    }

    func testTimeoutKeepsConfirmedValueAndAllowsRetryOrLateNotification() {
        var eq = HeadphoneEqualizer()
        eq.updatePresets(presets)
        eq.receive(0)
        XCTAssertTrue(eq.request(0x14))
        eq.expireRequest()
        XCTAssertTrue(eq.timedOut)
        XCTAssertNil(eq.pending)
        XCTAssertEqual(eq.current, 0)
        XCTAssertTrue(eq.request(0x14))
        eq.expireRequest()
        eq.receive(0x14)
        XCTAssertFalse(eq.timedOut)
        XCTAssertEqual(eq.current, 0x14)
    }

    func testUnavailableAndRemovedPresetsCancelPendingWrite() {
        var eq = HeadphoneEqualizer()
        XCTAssertFalse(eq.request(0))
        eq.updatePresets(presets)
        XCTAssertTrue(eq.request(0))
        eq.updateAvailability(false)
        XCTAssertNil(eq.pending)
        XCTAssertFalse(eq.request(0))
        eq.updateAvailability(true)
        XCTAssertTrue(eq.request(0))
        eq.updatePresets([])
        XCTAssertNil(eq.pending)
        XCTAssertFalse(eq.request(0))
    }

    func testEqCapabilityRequiresCompleteListAndUniqueIDs() {
        let reply: [UInt8] = [0x51, 0, 6, 21, 3, 0, 0, 0, 0, 0xF1, 3, 65, 66, 67]
        let result = MDRMessage.parseEqCapability(reply)
        XCTAssertEqual(result?.presets.map(\.id), [0, 0xF1])
        XCTAssertEqual(result?.presets.last?.displayName, "ABC")
        for i in 0..<reply.count {
            XCTAssertNil(MDRMessage.parseEqCapability(Array(reply.prefix(i))))
        }
        let ult: [UInt8] = [0x51, 3, 6, 21, 2, 1, 0x14, 0]
        XCTAssertEqual(MDRMessage.parseEqCapability(ult)?.presets.first?.displayName, "人声")
    }

    func testEqMessagesRejectUnrelatedOrTruncatedReplies() {
        XCTAssertEqual(MDRMessage.setEqPreset(0x14), [0x58, 0, 0x14, 0])
        XCTAssertEqual(MDRMessage.parseEqStatus([0x53, 0, 0]), false)
        XCTAssertEqual(MDRMessage.parseEqStatus([0x55, 0, 1]), true)
        XCTAssertNil(MDRMessage.parseEqStatus([0x53, 0, 2]))
        XCTAssertNil(MDRMessage.parseEqStatus([0x53, 1, 1]))
        XCTAssertNil(MDRMessage.parseEqParam([0x59, 1, 0, 0]))
        XCTAssertNil(MDRMessage.parseEqParam([0x57, 0, 0, 2, 10]))
        XCTAssertEqual(MDRMessage.parseEqParam([0x57, 0, 0, 2, 10, 11])?.bandSteps, [10, 11])
        XCTAssertEqual(MDRMessage.parseEqParam([0x59, 0, 0x14, 0])?.presetId, 0x14)
    }
}
