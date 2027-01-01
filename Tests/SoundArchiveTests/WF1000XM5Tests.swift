import XCTest
@testable import SoundArchive

final class WF1000XM5Tests: XCTestCase {
    func testSonyModelCodesAndFriendlyNames() {
        XCTAssertEqual(SonyModel.name(" yy2963 "), "WF-1000XM5")
        XCTAssertEqual(SonyModel.name("YY2963", "耳机"), "WF-1000XM5")
        XCTAssertEqual(SonyModel.name("LE_YY2963"), "WF-1000XM5")
        XCTAssertEqual(SonyModel.name("Sony YY2963"), "WF-1000XM5")
        XCTAssertEqual(SonyModel.name("LE_WF1000XM5"), "WF-1000XM5")
        XCTAssertEqual(SonyModel.name("yy2954"), "WH-1000XM5")
        XCTAssertEqual(SonyModel.name("YY2985"), "WF-1000XM6")
        XCTAssertEqual(SonyModel.name("YY2984"), "WH-1000XM6")
        XCTAssertEqual(SonyModel.name("YYxxxx", "WH-1000XM4"), "WH-1000XM4")
        XCTAssertEqual(SonyModel.name("Home speaker"), "Home speaker")
    }

    func testBatteryQueryPrefersAdvertisedFunctions() {
        let functions = MDRMessage.supportedFunctions([0x07, 0, 3, 0x29, 0xff, 0x2a, 0xff, 0x50, 0x11])
        XCTAssertEqual(functions, [0x29, 0x2a, 0x50])
        XCTAssertNil(MDRMessage.supportedFunctions([0x07, 0, 2, 0x29, 0xff]))
        let queries: [[UInt8]] = [[0x22, 9], [0x22, 10]]
        XCTAssertEqual(MDRMessage.batteryQueries(functions: functions, model: ""), queries)
        XCTAssertEqual(MDRMessage.batteryQueries(functions: nil, model: SonyModel.xm5), queries)
        XCTAssertEqual(MDRMessage.batteryQueries(functions: [0x21, 0x22], model: ""), [[0x22, 1], [0x22, 2]])
    }

    func testEarbudGoesOfflineAndReturnsViaNotifications() throws {
        var battery = MDRBatteryState()
        battery.apply(try XCTUnwrap(MDRMessage.parseBattery([0x23, 9, 80, 0, 94, 0, 100, 100])))
        battery.apply(try XCTUnwrap(MDRMessage.parseBattery([0x25, 10, 0, 1, 30])))
        XCTAssertEqual(battery.connectedLeft, 80)
        XCTAssertEqual(battery.connectedRight, 94)
        battery.apply(try XCTUnwrap(MDRMessage.parseBattery([0x25, 9, 0, 0, 100, 0, 100, 100])))
        XCTAssertNil(battery.connectedLeft)
        XCTAssertEqual(battery.connectedRight, 100)
        XCTAssertEqual(battery.caseLevel, 0)
        XCTAssertEqual(battery.caseCharging, .charging)
        battery.apply(try XCTUnwrap(MDRMessage.parseBattery([0x25, 1, 1, 0, 0xff, 2])))
        XCTAssertNil(battery.connectedRight)
        XCTAssertEqual(battery.connectedLeft, 1)
        battery.apply(try XCTUnwrap(MDRMessage.parseBattery([0x25, 1, 35, 0, 45, 0])))
        XCTAssertEqual(battery.connectedRight, 45)
        XCTAssertEqual(battery.connectedLeft, 35)
        XCTAssertEqual(MDRMessage.parseBattery([0x25, 8, 0, 0, 30])?.singleLevel, 0)
        XCTAssertNil(MDRMessage.parseBattery([0x25, 9, 99, 0]))
    }

    func testConnectionReportWinsOverStaleBattery() throws {
        let reported = try XCTUnwrap(MDRMessage.parseEarbudConnection([0x13, 1, 0, 1]))
        var value = MDRBatteryState()
        value.setConnection(left: reported.left, right: reported.right)
        value.apply(try XCTUnwrap(MDRMessage.parseBattery([0x25, 1, 5, 0, 12, 0])))
        XCTAssertNil(value.connectedLeft)
        XCTAssertEqual(value.connectedRight, 12)
        let notification = try XCTUnwrap(MDRMessage.parseEarbudConnection([0x15, 1, 1, 0]))
        value.setConnection(left: notification.left, right: notification.right)
        XCTAssertNil(value.connectedRight)
        XCTAssertNil(value.connectedLeft) // 等待新电量，不恢复旧缓存
        value.apply(try XCTUnwrap(MDRMessage.parseBattery([0x23, 1, 0, 0, 33, 0])))
        XCTAssertEqual(value.connectedLeft, 0)
        XCTAssertNil(value.connectedRight)
        XCTAssertNil(MDRMessage.parseEarbudConnection([0x13, 2, 1, 0]))
        XCTAssertNil(MDRMessage.parseEarbudConnection([0x15, 1, 255, 0]))
    }

    func testXM5CustomPacketAndCorrectAvailability() throws {
        XCTAssertEqual(MDRMessage.getEqCapability, [0x50, 0, 1])
        XCTAssertEqual(MDRMessage.parseEqStatus([0x53, 0, 0]), true)
        XCTAssertEqual(MDRMessage.parseEqStatus([0x55, 0, 1]), false)
        let data: [UInt8] = [0x57, 0, 0xA0, 6, 20, 11, 10, 13, 9, 12]
        let reply = try XCTUnwrap(MDRMessage.parseEqParam(data))
        let curve = try XCTUnwrap(EqualizerCurve(steps: reply.bandSteps))
        XCTAssertEqual(curve.gains, [10, 1, 0, 3, -1, 2])
        XCTAssertEqual(MDRMessage.setCustomEqualizer(curve), [0x58, 0, 0xA0, 6, 20, 11, 10, 13, 9, 12])
        XCTAssertNil(EqualizerCurve(steps: [21, 0, 0, 0, 0, 0]))
        XCTAssertNil(EqualizerCurve(steps: [10, 10]))
    }

    func testCoarseAndFineTuningShareOneCurve() {
        var curve = EqualizerCurve()
        curve.setGroup(0, to: -3)
        curve.setGroup(1, to: 4)
        curve.setGroup(2, to: 99)
        curve.setBand(5, to: 2)
        curve.setBand(0, to: -20)
        XCTAssertEqual(curve.gains, [-10, -3, 4, 4, 10, 2])
        XCTAssertEqual(curve.group(2), 6)
        XCTAssertEqual(curve.steps, [0, 7, 14, 14, 20, 12])
        XCTAssertEqual(EqualizerCurve.flat.steps, [10, 10, 10, 10, 10, 10])
    }

    func testRequiresMatchingCurveNotJustCustomID() {
        var eq = HeadphoneEqualizer()
        var edited = EqualizerCurve()
        edited.setBand(1, to: 6)
        eq.receive(0xA0, steps: EqualizerCurve.flat.steps)
        XCTAssertFalse(eq.requestCurve(edited))
        eq.inferXM5IfNeeded(model: "WF-1000XM5")
        XCTAssertTrue(eq.requestCurve(edited))
        eq.receive(0xA0, steps: EqualizerCurve.flat.steps)
        XCTAssertEqual(eq.pendingCurve, edited)
        XCTAssertEqual(eq.pending, 0xA0)
        eq.receive(0xA0, steps: edited.steps)
        XCTAssertNil(eq.pending)
        XCTAssertEqual(eq.curve, edited)
        XCTAssertFalse(eq.requestCurve(edited))
        eq.configure(bands: 10, steps: 13, presets: [MDREqPreset(id: 0xA0, name: "")])
        XCTAssertFalse(eq.requestCurve(.flat))
    }

    func testQuickEditsCoalesceOnlyAfterMatchingEarphoneReply() throws {
        var eq = HeadphoneEqualizer()
        let ids: [UInt8] = [0, 16, 17, 18, 19, 20, 21, 22, 23, 160, 161, 162]
        let reply: [UInt8] = [0x51, 0, 6, 21, 12] + ids.flatMap { [$0, UInt8(0)] }
        let capability = try XCTUnwrap(MDRMessage.parseEqCapability(reply))
        eq.configure(bands: capability.band, steps: capability.step, presets: capability.presets)
        eq.updateAvailability(true)
        eq.receive(0, steps: EqualizerCurve.flat.steps)
        var first = EqualizerCurve()
        first.setGroup(0, to: 3)
        var middle = first
        middle.setBand(4, to: 2)
        var last = middle
        last.setBand(5, to: -1)
        XCTAssertTrue(eq.requestCurve(first))
        XCTAssertFalse(eq.requestCurve(middle))
        XCTAssertFalse(eq.requestCurve(last))
        XCTAssertTrue(eq.matchesPending(MDRMessage.setCustomEqualizer(first)))
        XCTAssertFalse(eq.matchesPending(MDRMessage.setCustomEqualizer(last)))
        XCTAssertNil(eq.receive(0xA0, steps: EqualizerCurve.flat.steps))
        XCTAssertEqual(eq.displayedCurve, last)
        XCTAssertEqual(eq.receive(0xA0, steps: first.steps), last)
        XCTAssertTrue(eq.requestCurve(last))
        XCTAssertFalse(eq.requestCurve(middle))
        eq.expireRequest()
        XCTAssertNil(eq.queuedCurve)
        XCTAssertEqual(eq.displayedCurve, first)
        XCTAssertNil(eq.receive(0xA0, steps: last.steps))
        XCTAssertEqual(eq.displayedCurve, last)
    }

    func testOneCommandInFlightAndBoundedRetries() throws {
        var link = MDRTransport()
        link.append(MDRMessage.getEqCapability)
        link.append(MDRMessage.getEqStatus)
        link.append(MDRMessage.getEqStatus)
        let command = try XCTUnwrap(link.begin())
        XCTAssertEqual(command.sequence, 0)
        XCTAssertNil(link.begin())
        XCTAssertFalse(link.acknowledge(0))
        for _ in 0..<2 {
            guard case let .retry(bytes) = link.timeout() else { return XCTFail("应重发原帧") }
            XCTAssertEqual(bytes, command.bytes)
        }
        guard case .failed = link.timeout() else { return XCTFail("不能无限重发") }
        XCTAssertTrue(link.acknowledge(1))
        let second = try XCTUnwrap(link.begin())
        XCTAssertEqual(second.payload, MDRMessage.getEqStatus)
        XCTAssertEqual(second.sequence, 1)
        XCTAssertTrue(link.acknowledge(0))
        XCTAssertNil(link.begin())
    }

    func testReplyBeforeAckAndDuplicateNotification() {
        var link = MDRTransport()
        link.append(MDRMessage.getEqStatus)
        _ = link.begin()
        let response = MDRFrame(type: 0x0C, seq: 0, payload: [0x53, 0, 0])
        XCTAssertTrue(link.receive(response))
        XCTAssertFalse(link.receive(response))
        guard case .advance = link.timeout() else { return XCTFail("已响应的指令不应重复发送") }
        XCTAssertNil(link.sending)
        XCTAssertFalse(link.acknowledge(1))
    }
}
