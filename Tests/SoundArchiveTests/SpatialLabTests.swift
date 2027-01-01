import XCTest
import AVFAudio
import simd
@testable import SoundArchive

final class SpatialLabTests: XCTestCase {
    func testFaceAndRoomCoordinates() {
        let face = simd_float4x4(simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(0, 1, 0)))
        let right = HeadPose.fromFace(face)
        XCTAssertEqual(right.yaw, 90, accuracy: 0.001)
        XCTAssertEqual(right.position(azimuth: 0).x, -1, accuracy: 0.001)
        XCTAssertEqual(right.position(azimuth: 90).z, -1, accuracy: 0.001)
        XCTAssertEqual(HeadPose(pitch: 30).position(azimuth: 0).y, -0.5, accuracy: 0.001)
        XCTAssertEqual(right.relative(to: right), HeadPose())
    }

    func testCrossingSeam() {
        let first = HeadPose(yaw: 179)
        let next = HeadPose(yaw: -179)
        XCTAssertEqual(next.relative(to: first).yaw, 2)
        let step = first.smoothed(toward: next, interval: 0.016).relative(to: first)
        XCTAssertTrue((0...1).contains(step.yaw))
    }

    func testStereoFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9000))
            buffer.frameLength = 9000
            for i in 0..<9000 {
                buffer.floatChannelData![0][i] = 0.125
                buffer.floatChannelData![1][i] = -0.25
            }
            try file.write(from: buffer)
        }
        let clip = try SpatialClip.load(url)
        XCTAssertEqual(clip.channels.count, 2)
        XCTAssertEqual(clip.channels.first?.frameLength, 9000)
        XCTAssertEqual(clip.channels.first?.floatChannelData?[0][8999], 0.125)
        XCTAssertEqual(clip.channels.last?.floatChannelData?[0][8999], -0.25)
    }

    func testOfflineBinauralDirection() throws {
        let clip = try SpatialClip.demo()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        func energy(_ yaw: Double) throws -> (Double, Double) {
            let stage = try SpatialStage(clip: clip, sampleRate: 48000)
            let engine = stage.engine
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            defer { stage.stop(); engine.disableManualRenderingMode() }
            stage.orient(HeadPose(yaw: yaw), center: 0, width: 60)
            try stage.start()
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            var sums = [0.0, 0.0]
            var rendered = 0
            for n in 0..<32 {
                let status = try engine.renderOffline(1024, to: buffer)
                guard status == .success, n >= 8 else { continue }
                rendered += Int(buffer.frameLength)
                for channel in 0..<2 {
                    for i in 0..<Int(buffer.frameLength) {
                        let x = Double(buffer.floatChannelData![channel][i])
                        sums[channel] += x * x
                    }
                }
            }
            XCTAssertGreaterThan(rendered, 8192)
            return (sums[0], sums[1])
        }
        let right = try energy(80)
        let left = try energy(-80)
        XCTAssertGreaterThan(right.0, right.1 * 1.1)
        XCTAssertGreaterThan(left.1, left.0 * 1.1)
    }
}
