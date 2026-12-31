import SwiftUI
import XCTest
@testable import SoundArchive

final class DevicePresentationTests: XCTestCase {
    @MainActor
    func testVectorDrawingAndOneEarbudLayout() throws {
        for silver in [false, true] {
            var battery = MDRBatteryState()
            battery.leftLevel = silver ? 0 : 85
            battery.rightLevel = 92
            battery.caseLevel = 61
            let content = VStack(alignment: .leading, spacing: 12) {
                Text(SonyModel.xm5).font(.largeTitle.bold())
                DeviceHero(model: SonyModel.xm5, state: .connected, colorCode: silver ? 3 : 1,
                           battery: battery, detail: "")
            }
            .padding(18)
            .frame(width: 375)
            .background(Color(uiColor: .systemGroupedBackground))
            .environment(\.colorScheme, silver ? .dark : .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, 375, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 260)
            let sample = XCTAttachment(image: image)
            sample.name = silver ? "单耳 · 银色" : "双耳 · 黑色"
            sample.lifetime = .keepAlways
            add(sample)
            let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.84))
            print("XM5_RENDER_\(silver ? 1 : 0) " + data.base64EncodedString())
        }
    }
}
