import XCTest
import AVFoundation
import SwiftUI
@testable import SoundArchive

final class SpatialRenderingTests: XCTestCase {
    // 只用脉冲、直流和程序生成的非音乐试听声，测试不依赖网络、耳机或模型缓存。
    private func input(_ frames: Int, channels: Int = 1, kind: SpatialClip.Kind = .original,
                       rate: Double = 44100, sample: (Int, Int) -> Float) throws -> SpatialClip {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let parts = try (0..<channels).map { index in
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
            b.frameLength = UInt32(frames)
            for i in 0..<frames { b.floatChannelData![0][i] = sample(index, i) }
            return b
        }
        return SpatialClip(parts, title: "../test:音频", kind: kind)
    }

    private func read(_ mixer: SpatialMixer, _ n: Int, block: Int = 8192) -> [Float] {
        let out = FloatBlock(n * 2)
        for i in stride(from: 0, to: n, by: block) {
            mixer.render(out.p + i, out.p + n + i, count: min(block, n-i))
        }
        return Array(UnsafeBufferPointer(start: out.p, count: n * 2))
    }

    private func kernel(_ bank: KEMAR, _ angle: Double, elevation: Double = 0, scale: Float = 1) -> [[Float]] {
        let dir = EarDirection(HeadPose().position(azimuth: angle, elevation: elevation))
        let out = FloatBlock(bank.length * 2), scratch = FloatBlock(bank.taps)
        bank.fill(dir, scale: scale, into: out.p, scratch: scratch.p)
        return [0, 1].map { Array(UnsafeBufferPointer(start: out.p + $0 * bank.length, count: bank.length)) }
    }

    private func energy(_ x: ArraySlice<Float>) -> Double {
        x.reduce(0) { $0 + Double($1 * $1) }
    }

    func testImpulseBankValidationAndSubGridMotion() throws {
        XCTAssertThrowsError(try KEMAR(rate: 44100, data: Data(repeating: 0, count: 266260)))
        XCTAssertThrowsError(try KEMAR(rate: 0))
        let bank = try KEMAR(rate: 44100)
        let a = kernel(bank, 16.1)
        let b = kernel(bank, 16.9)
        let diff = zip(a[0], b[0]).map { $0 - $1 }
        XCTAssertGreaterThan(energy(diff[...]), 0.00001)
        XCTAssertLessThan(energy(diff[...]), 0.08)
        XCTAssertEqual(a[0], kernel(bank, -16.1)[1])
        XCTAssertEqual(a[1], kernel(bank, -16.1)[0])
        XCTAssertEqual(kernel(bank, 180, elevation: 50), kernel(bank, -180, elevation: 50))
        XCTAssertEqual(kernel(bank, 35, elevation: 90), kernel(bank, -140, elevation: 90))
    }

    func testFrontalBassAndAdjustableInterauralDelay() throws {
        let bank = try KEMAR(rate: 44100)
        let front = kernel(bank, 0)
        XCTAssertEqual(front[0], front[1])
        func response(_ h: [Float], hz: Double) -> (Double, Double) {
            var real = 0.0, imag = 0.0
            for (i, y) in h.enumerated() {
                let phase = 2 * Double.pi * hz * Double(i) / bank.rate
                real += Double(y) * cos(phase)
                imag -= Double(y) * sin(phase)
            }
            return (hypot(real, imag), atan2(imag, real))
        }
        let amplitude = response(front[0], hz: 100).0
        XCTAssertGreaterThan(amplitude, 0.84)
        XCTAssertLessThan(amplitude, 1.1)
        func lag(_ scale: Float) -> Double {
            let h = kernel(bank, 90, scale: scale)
            let left = response(h[0], hz: 400).1
            let right = response(h[1], hz: 400).1
            let difference = atan2(sin(right-left), cos(right-left))
            return difference * 1_000_000 / (2 * .pi * 400)
        }
        XCTAssertGreaterThan(lag(1), 500)
        XCTAssertLessThan(lag(1), 900)
        XCTAssertGreaterThan(lag(1.18) - lag(0.82), 100)
    }

    func testNoTailInOpeningAndNoHistoryAfterSeek() throws {
        let clip = try input(4096) { _, i in i == 4095 ? 1 : 0 }
        let bank = try KEMAR(rate: clip.rate)
        let mixer = try SpatialMixer(clip: clip, bank: bank)
        for room in ListeningRoom.allCases {
            let settings = SpatialSettings(reflections: room.preset.wet, room: room)
            mixer.orient(settings)
            mixer.seek(to: 0)
            let n = clip.frames + mixer.tailFrames(for: settings)
            let audio = read(mixer, n, block: 383)
            XCTAssertTrue(mixer.finished)
            XCTAssertEqual(energy(audio[..<4095]), 0)
            XCTAssertEqual(energy(audio[n..<(n+4095)]), 0)
            let late = energy(audio[(4096 + bank.length)..<n])
            XCTAssertGreaterThan(late, 0.00001)
            XCTAssertLessThan(energy(audio[(n-512)..<n]), late * 0.0001)
            XCTAssertTrue(read(mixer, 128).allSatisfy { $0 == 0 })
            mixer.seek(to: 0)
            XCTAssertTrue(read(mixer, 3000).allSatisfy { $0 == 0 })
            XCTAssertFalse(mixer.finished)
        }
    }

    func testDryComparePreservesSixPartsPositionAndSettings() throws {
        let bank = try KEMAR(rate: 44100)
        let music = try input(12000, channels: 2) { i, j in Float((i+1) * (j%101)) / 210 }
        let layers = try input(12000, channels: 10, kind: .six) { i, j in Float((10-i) * (j%20)) / 1500 }
        let mixer = try SpatialMixer(clip: layers, reference: music, bank: bank)
        let control = try SpatialMixer(clip: layers, reference: music, bank: bank)
        var settings = SpatialSettings(center: 30, width: 164)
        settings.mix.solo = .piano
        mixer.orient(settings)
        control.orient(settings)
        _ = read(mixer, 1031)
        mixer.original = true
        _ = read(mixer, 1300)
        let dry = read(mixer, 512)
        for i in [0, 19, 511] {
            let j = 2331 + i - bank.referenceDelay
            XCTAssertEqual(dry[i], music.channels[0].floatChannelData![0][j] * 0.65, accuracy: 1e-6)
            XCTAssertEqual(dry[512+i], music.channels[1].floatChannelData![0][j] * 0.65, accuracy: 1e-6)
        }
        mixer.original = false
        _ = read(mixer, 1300)
        XCTAssertEqual(mixer.frame, 4143)
        _ = read(control, 4143)
        let difference = zip(read(mixer, 512), read(control, 512)).map { abs($0-$1) }
        XCTAssertLessThan(difference.max() ?? 1, 0.00001)
    }

    func testShortLoopLimitAndChannelValidation() throws {
        let bank = try KEMAR(rate: 44100)
        let single = try input(1) { _, _ in 9 }
        let mixer = try SpatialMixer(clip: single, bank: bank, looping: true)
        let out = read(mixer, 731)
        XCTAssertTrue(out.allSatisfy { $0.isFinite && abs($0) <= 1 })
        XCTAssertGreaterThan(out.max() ?? 0, 0.9)
        XCTAssertFalse(mixer.finished)
        mixer.looping = false
        mixer.orient(SpatialSettings(reflections: 0))
        mixer.seek(to: Int.max)
        _ = read(mixer, 512)
        XCTAssertTrue(mixer.finished)
        let invalid = try input(32, channels: 6, kind: .six) { _, _ in 0 }
        XCTAssertThrowsError(try SpatialMixer(clip: invalid, bank: bank))
        let other = try input(16) { _, _ in 0 }
        XCTAssertThrowsError(try SpatialMixer(clip: single, reference: other, bank: bank))
        let wrongRate = try input(10, rate: 48000) { _, _ in 0 }
        XCTAssertThrowsError(try SpatialMixer(clip: wrongRate, bank: bank))
    }

    func testStereoFocusConservesSignalsAndRejectsAntiPhase() {
        let stereo = StereoFocus(rate: 48000)
        let l = FloatBlock(512), r = FloatBlock(512)
        l.p.update(repeating: 0.3, count: 512)
        for b: Float in [0.3, -0.3, 0] {
            stereo.reset()
            r.p.update(repeating: b, count: 512)
            for _ in 0..<16 { stereo.separate(l.p, r.p, count: 512, focus: 1) }
            XCTAssertEqual(stereo.center.p[511], b == 0.3 ? 0.3 : 0, accuracy: 0.001)
            XCTAssertEqual(stereo.left.p[511] + stereo.center.p[511], 0.3, accuracy: 1e-6)
            XCTAssertEqual(stereo.right.p[511] + stereo.center.p[511], b, accuracy: 1e-6)
        }
    }

    func testWAVRoundTripMatchesNeutralRenderAndCleansTemporaryFile() throws {
        let clip = try input(1234, channels: 2) { c, i in Float((c+1) * ((i%31)-15)) / 100 }
        let settings = SpatialSettings(pose: HeadPose(yaw: 65), center: -20, width: 90,
                                       reflections: 0.3, distance: -0.15, room: .studio, timing: 1.06)
        let mixer = try SpatialMixer(clip: clip, bank: KEMAR(rate: clip.rate))
        mixer.orient(settings.forExport())
        let n = clip.frames + mixer.tailFrames(for: settings)
        let expected = read(mixer, n)
        var file: SpatialExport? = try SpatialExport.render(clip, settings: settings)
        let url = try XCTUnwrap(file?.url)
        XCTAssertFalse(url.lastPathComponent.contains(":"))
        XCTAssertEqual(url.pathExtension, "wav")
        let decoded = try SpatialClip.load(url)
        XCTAssertEqual(decoded.channels.count, 2)
        XCTAssertEqual(decoded.rate, clip.rate)
        XCTAssertEqual(decoded.frames, n)
        guard decoded.frames == n, decoded.channels.count == 2 else { return }
        for c in 0...1 {
            let data = decoded.channels[c].floatChannelData![0]
            var error: Float = 0
            for i in 0..<n { error = max(error, abs(data[i] - expected[c*n+i])) }
            XCTAssertLessThan(error, 0.00001)
        }
        file = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOrbitAndNoFrameDeadlines() {
        XCTAssertEqual(SpatialClip.orbitAngle(at: 0), 0)
        XCTAssertEqual(SpatialClip.orbitAngle(at: 3), 90)
        XCTAssertEqual(SpatialClip.orbitAngle(at: 6), 180)
        XCTAssertEqual(SpatialClip.orbitAngle(at: 9), -90)
        XCTAssertEqual(SpatialClip.orbitAngle(at: 12), 0)
        var window = MotionWindow(start: 12, searching: true)
        XCTAssertTrue(window.stale(at: 12.5))
        XCTAssertFalse(window.expired(at: 20))
        XCTAssertTrue(window.expired(at: 28))
        window.received(at: 29)
        XCTAssertFalse(window.stale(at: 29.1))
        XCTAssertTrue(window.expired(at: 37))
        XCTAssertFalse(MotionWindow(start: 0, searching: false).expired(at: 7.99))
        XCTAssertTrue(MotionWindow(start: 0, searching: false).expired(at: 8))
    }

    @MainActor func testCompassDarkAndLightLayoutWithoutTracking() async throws {
        let lab = SpatialLab()
        lab.load(nil)
        defer { lab.close() }
        for _ in 0..<300 {
            if !lab.loading { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let rain = try XCTUnwrap(lab.clip)
        XCTAssertEqual(rain.duration, 12, accuracy: 0.001)
        for dark in [false, true] {
            lab.seek(dark ? 3 : 9)
            let content = SoundCompass(lab: lab).padding(16)
                .frame(width: dark ? 320 : 280)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, dark ? 320 : 280, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 232)
            let sample = XCTAttachment(image: image)
            sample.name = dark ? "右侧雨声 · 深色" : "左侧雨声 · 浅色"
            sample.lifetime = .keepAlways
            add(sample)
        }
        XCTAssertFalse(lab.tracking)
        XCTAssertNil(lab.source)
        XCTAssertTrue(lab.mode == .headphones)
    }
}
