import XCTest
@testable import SoundArchive

final class MDRProtocolTests: XCTestCase {
    // MARK: - 帧编解码

    func testEncodeMatchesProtocolSpec() {
        let frame = MDRFrameCodec.encode(type: 0x0C, seq: 0, payload: [0x00, 0x00])
        let expected: [UInt8] = [0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x0E, 0x3C]
        XCTAssertEqual([UInt8](frame), expected)
    }

    func testEscapeAndUnescapeRoundTrip() {
        let payload: [UInt8] = [0x3C, 0x3D, 0x3E, 0x01, 0x3C]
        let encoded = MDRFrameCodec.encode(type: 0x0C, seq: 1, payload: payload)
        let bytes = [UInt8](encoded)
        // 标记之间不应出现未转义的 0x3C / 0x3E
        let inner = Array(bytes[1..<(bytes.count - 1)])
        XCTAssertEqual(inner.filter { $0 == 0x3C || $0 == 0x3E }.count, 0)
        let decoded = MDRFrameCodec.decode(bytes)
        XCTAssertEqual(decoded?.payload, payload)
        XCTAssertEqual(decoded?.seq, 1)
        XCTAssertEqual(decoded?.type, 0x0C)
    }

    func testDecodeRejectsBadChecksum() {
        var bytes = [UInt8](MDRFrameCodec.encode(type: 0x0C, seq: 0, payload: [0x00, 0x00]))
        bytes[bytes.count - 2] ^= 0xFF
        XCTAssertNil(MDRFrameCodec.decode(bytes))
    }

    func testAckUsesInvertedSequence() {
        let ack = MDRFrameCodec.encode(type: 0x01, seq: 1, payload: [])
        XCTAssertEqual([UInt8](ack), [0x3E, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x02, 0x3C])
        let decoded = MDRFrameCodec.decode([UInt8](ack))
        XCTAssertEqual(decoded?.type, 0x01)
        XCTAssertEqual(decoded?.seq, 1)
        XCTAssertTrue(decoded?.isAck ?? false)
    }

    // MARK: - 流式解析

    func testParserHandlesFragmentationAndBackToBackFrames() {
        let first = MDRFrameCodec.encode(type: 0x0C, seq: 0, payload: [0x67, 0x17, 0x01, 0x01, 0x00, 0x00, 0x0A])
        let second = MDRFrameCodec.encode(type: 0x0C, seq: 1, payload: [0x23, 0x00, 0x64, 0x00])
        var parser = MDRFrameParser()

        // 前导杂散字节 + 第一帧前半
        var stream = Data([0xFF, 0x00])
        stream.append(first.prefix(5))
        XCTAssertTrue(parser.append(stream).isEmpty)

        // 第一帧后半 + 第二帧
        var rest = Data(first.dropFirst(5))
        rest.append(second)
        let frames = parser.append(rest)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].payload, [0x67, 0x17, 0x01, 0x01, 0x00, 0x00, 0x0A])
        XCTAssertEqual(frames[1].payload, [0x23, 0x00, 0x64, 0x00])
    }

    // MARK: - 降噪

    func testSetNoiseControlPayloads() {
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .noiseCancelling, ambientLevel: 10, voiceFocus: true),
                       [0x68, 0x17, 0x01, 0x01, 0x00, 0x00, 0x00])
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: 10, voiceFocus: false),
                       [0x68, 0x17, 0x01, 0x01, 0x01, 0x00, 0x0A])
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: 10, voiceFocus: true),
                       [0x68, 0x17, 0x01, 0x01, 0x01, 0x01, 0x0A])
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .off, ambientLevel: 20, voiceFocus: false),
                       [0x68, 0x17, 0x01, 0x00, 0x00, 0x00, 0x00])
        // 等级限制在 0...20
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: 99, voiceFocus: false).last, 20)
        XCTAssertEqual(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: -3, voiceFocus: false).last, 0)
    }

    func testParseNoiseControlStatus() {
        let nc = MDRMessage.parseNoiseControl([0x67, 0x17, 0x01, 0x01, 0x00, 0x00, 0x0A])
        XCTAssertEqual(nc, MDRNoiseState(isOn: true, mode: .noiseCancelling, ambientLevel: 10, voiceFocus: false))

        let ambient = MDRMessage.parseNoiseControl([0x69, 0x17, 0x01, 0x01, 0x01, 0x01, 0x14])
        XCTAssertEqual(ambient, MDRNoiseState(isOn: true, mode: .ambient, ambientLevel: 20, voiceFocus: true))

        let off = MDRMessage.parseNoiseControl([0x67, 0x17, 0x01, 0x00, 0x00, 0x00, 0x0A])
        XCTAssertEqual(off, MDRNoiseState(isOn: false, mode: .off, ambientLevel: 10, voiceFocus: false))

        // 0x18 与 0x17 布局一致
        XCTAssertNotNil(MDRMessage.parseNoiseControl([0x67, 0x18, 0x01, 0x01, 0x00, 0x00, 0x05]))
        // 长度不足或其它命令返回 nil
        XCTAssertNil(MDRMessage.parseNoiseControl([0x67, 0x17, 0x01, 0x01]))
        XCTAssertNil(MDRMessage.parseNoiseControl([0x23, 0x17, 0x01, 0x01, 0x00, 0x00, 0x0A]))
    }

    // MARK: - 电量与设备信息

    func testParseBattery() {
        let single = MDRMessage.parseBattery([0x23, 0x00, 0x64, 0x01])
        XCTAssertEqual(single?.singleLevel, 100)
        XCTAssertEqual(single?.singleCharging, .charging)

        let leftRight = MDRMessage.parseBattery([0x23, 0x09, 0x64, 0x00, 0x00, 0x00, 0x64, 0x64])
        XCTAssertEqual(leftRight?.leftLevel, 100)
        XCTAssertEqual(leftRight?.rightLevel, 0)
        XCTAssertEqual(leftRight?.rightCharging, .notCharging)

        let cradle = MDRMessage.parseBattery([0x23, 0x02, 0x50, 0x00])
        XCTAssertEqual(cradle?.caseLevel, 80)

        XCTAssertNil(MDRMessage.parseBattery([0x23, 0x00]))
    }

    func testParseDeviceInfoAndProtocolInfo() {
        let model = MDRMessage.parseDeviceInfo([0x05, 0x01, 0x0A] + Array("WH-1000XM5".utf8))
        XCTAssertEqual(model?.type, 0x01)
        XCTAssertEqual(model?.text, "WH-1000XM5")

        let firmware = MDRMessage.parseDeviceInfo([0x05, 0x02, 0x05] + Array("1.2.3".utf8))
        XCTAssertEqual(firmware?.type, 0x02)
        XCTAssertEqual(firmware?.text, "1.2.3")

        let series = MDRMessage.parseDeviceInfo([0x05, 0x03, 0x01, 0x03])
        XCTAssertEqual(series?.type, 0x03)
        XCTAssertNotNil(series?.text)

        XCTAssertEqual(MDRMessage.parseProtocolInfo([0x01, 0x00, 0x00, 0x00, 0x04, 0x10, 0x01, 0x01]), "0x00000410")
        XCTAssertNil(MDRMessage.parseProtocolInfo([0x01, 0x00]))
        XCTAssertNil(MDRMessage.parseDeviceInfo([0x05, 0x01, 0x10, 0x41]))
    }
}
