import XCTest
@testable import SoundArchive

final class HeadphoneAutoConnectTests: XCTestCase {
    // MARK: - 自动重连退避

    func testBackoffGrowsLinearlyAndCaps() {
        let policy = AutoReconnectPolicy()
        XCTAssertEqual(policy.delay(forAttempt: 0), 0)
        XCTAssertEqual(policy.delay(forAttempt: 1), 1)
        XCTAssertEqual(policy.delay(forAttempt: 3), 3)
        XCTAssertEqual(policy.delay(forAttempt: 8), 8)
        XCTAssertEqual(policy.delay(forAttempt: 20), 8)
        XCTAssertEqual(policy.maxAttempts, 20)
    }

    func testDelayRespectsCustomValues() {
        let policy = AutoReconnectPolicy(maxAttempts: 5, baseDelay: 0.5, maxDelay: 2)
        XCTAssertEqual(policy.delay(forAttempt: 1), 0.5)
        XCTAssertEqual(policy.delay(forAttempt: 4), 2)
        XCTAssertEqual(policy.delay(forAttempt: 9), 2)
    }

    // MARK: - 自动重连目标匹配

    func testSelectAccessoryPrefersNameThenModelThenAnyMDR() {
        let candidates = [
            AccessoryCandidate(name: "Speaker", modelNumber: "SRS-1", supportsMDR: false),
            AccessoryCandidate(name: "Sony's Headphones", modelNumber: "WF-1000XM5", supportsMDR: true),
            AccessoryCandidate(name: "WH-1000XM5", modelNumber: "WH-1000XM5", supportsMDR: true)
        ]
        XCTAssertEqual(
            SonyHeadphoneController.selectAccessory(from: candidates,
                                                    preferredName: "Sony's Headphones",
                                                    preferredModel: "WH-1000XM5"),
            1
        )
        XCTAssertEqual(
            SonyHeadphoneController.selectAccessory(from: candidates,
                                                    preferredName: "Unknown",
                                                    preferredModel: "WH-1000XM5"),
            2
        )
        // 都没有记录时，选择任意支持 MDR 的耳机（跳过不支持的配件）
        XCTAssertEqual(
            SonyHeadphoneController.selectAccessory(from: candidates, preferredName: "", preferredModel: ""),
            1
        )
        XCTAssertNil(
            SonyHeadphoneController.selectAccessory(from: [candidates[0]], preferredName: "Sony's Headphones", preferredModel: "")
        )
        XCTAssertNil(
            SonyHeadphoneController.selectAccessory(from: [], preferredName: "x", preferredModel: "y")
        )
    }
}
