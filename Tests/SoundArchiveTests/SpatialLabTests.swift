import XCTest
import AVFoundation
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

    func testFLACPreviewRates() throws {
        XCTAssertEqual(try SpatialClip.previewRate(frames: 96000 * 240, rate: 96000), 48000)
        XCTAssertEqual(try SpatialClip.previewRate(frames: 44100 * 600, rate: 44100), 24000)
        XCTAssertThrowsError(try SpatialClip.previewRate(frames: 44100 * 600 + 1, rate: 44100))
    }

    // 250 ms constant test signals, left +1/8, right -1/4.
    func testFLACFiles() throws {
        for (name, encoded, expectedRate) in [
            ("test.flac", "ZkxhQwAAACISABIAAAAOAAAQCsRC8AAAKxFol4e6ZQBmGL57wu1JE21WhAAALAwAAABMYXZmNjEuNy4xMDMBAAAAFAAAAGVuY29kZXI9TGF2ZjYxLjcuMTAz//hZGABrAQARAQAPvLn/+FkYAWwBABEBAA8rzP/4eRgCBxDLAQARAQAPOYQ=", 44100.0),
            ("test.FLAC", "ZkxhQwAAACJAAEAAAAAQAAASLuADcAAAu4BBfVEp0Ku4CXLJCoYG6cgjhAAALAwAAABMYXZmNjEuNy4xMDMBAAAAFAAAAGVuY29kZXI9TGF2ZjYxLjcuMTAz//jjHABSAQAAEQEAAA8eSP/44xwBVQEAABEBAAAPbXz/+HMcAjt/QQEAABEBAAAPIZM=", 48000.0)
        ] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + name)
            defer { try? FileManager.default.removeItem(at: url) }
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
            try bytes.write(to: url)
            let clip = try SpatialClip.load(url)
            XCTAssertEqual(clip.channels.count, 2)
            XCTAssertEqual(clip.rate, expectedRate)
            XCTAssertEqual(clip.duration, 0.25, accuracy: 0.005)
            XCTAssertEqual(clip.notice.isEmpty, expectedRate == 44100)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            guard clip.frames > 5000, clip.channels.count == 2 else { return XCTFail("Short decode") }
            XCTAssertEqual(clip.channels[0].floatChannelData![0][5000], 0.125, accuracy: 0.002)
            XCTAssertEqual(clip.channels[1].floatChannelData![0][5000], -0.25, accuracy: 0.002)
        }
    }

    func testTaggedFLACWithUnknownSampleCount() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("测试片段-\(UUID().uuidString).FLAC")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = try XCTUnwrap(Data(base64Encoded: "ZkxhQwAAACISABIAAAAOAAAQCsRC8AAAKxFol4e6ZQBmGL57wu1JE21WhAAALAwAAABMYXZmNjEuNy4xMDMBAAAAFAAAAGVuY29kZXI9TGF2ZjYxLjcuMTAz//hZGABrAQARAQAPvLn/+FkYAWwBABEBAA8rzP/4eRgCBxDLAQARAQAPOYQ="))
        // FLAC STREAMINFO allows an unknown 36-bit total sample count.
        data[21] &= 0xf0
        data.replaceSubrange(22..<26, with: [0, 0, 0, 0])
        data.insert(contentsOf: [73,68,51,4,0,0,0,0,0,4,0,0,0,0], at: 0)
        try data.write(to: url)
        let clip = try SpatialClip.fallbackFLAC(url)
        XCTAssertEqual(clip.channels.count, 2)
        XCTAssertEqual(clip.frames, 11025)
        XCTAssertTrue(clip.notice.contains("备用"))
        let imported = try SpatialClip.importDocument(url)
        XCTAssertEqual(imported.title, url.deletingPathExtension().lastPathComponent)
        XCTAssertEqual(imported.frames, 11025)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testDoPMarkerCheckPrecedesRateConversion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "_DSD.flac")
        defer { try? FileManager.default.removeItem(at: url) }
        // Synthetic stereo DoP markers in a 24-bit FLAC, not a music sample.
        try XCTUnwrap(Data(base64Encoded: "ZkxhQwAAACJAAEAAAAFOAAFOKxEDcAAAAQBKUTikwL0InWMxEIdN4o7chAAALAwAAABMYXZmNjEuNy4xMDMBAAAAFAAAAGVuY29kZXI9TGF2ZjYxLjcuMTAz//iCjAAdTgVpafqWlgVpafqWlgVpafqWlgVpafqWluZSrZO5S4rfRk7Nvb27/twgdPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLtPLsAAAAAAYoA==")).write(to: url)
        XCTAssertThrowsError(try SpatialClip.importDocument(url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("DoP"))
        }
        try XCTUnwrap(Data(base64Encoded: "ZkxhQwAAACJAAEAAAAAQAAASLuADcAAAu4BBfVEp0Ku4CXLJCoYG6cgjhAAALAwAAABMYXZmNjEuNy4xMDMBAAAAFAAAAGVuY29kZXI9TGF2ZjYxLjcuMTAz//jjHABSAQAAEQEAAA8eSP/44xwBVQEAABEBAAAPbXz/+HMcAjt/QQEAABEBAAAPIZM=")).write(to: url)
        let clip = try SpatialClip.importDocument(url)
        XCTAssertEqual(clip.rate, 48000)
        XCTAssertTrue(clip.title.hasSuffix("_DSD"))
    }

    func testInvalidFLACImportMessages() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: url) }
        for (data, reason) in [(Data(), "为空"), (Data("not audio".utf8), "文件头"), (Data("fLaC".utf8), "解码器")] {
            try data.write(to: url)
            XCTAssertThrowsError(try SpatialClip.importDocument(url)) { error in
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains(url.lastPathComponent))
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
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
            let stage = try SpatialStage(mixer: SpatialMixer(clip: clip, bank: KEMAR(rate: 48000)))
            let engine = stage.engine
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            defer { stage.stop(); engine.disableManualRenderingMode() }
            stage.mixer.orient(SpatialSettings(pose: HeadPose(yaw: yaw)))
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

    func testLivePoseAndDepth() {
        var filter = TrackingFilter()
        func frame(_ t: Double, _ yaw: Double, _ d: Float? = nil) -> PoseSample {
            PoseSample(time: t, pose: HeadPose(yaw: yaw), distance: d)
        }
        XCTAssertFalse(filter.accept(frame(1, 10, 0.45)))
        XCTAssertFalse(filter.accept(frame(1, 20)))
        XCTAssertFalse(filter.accept(frame(1.01, .nan)))
        XCTAssertFalse(filter.accept(frame(1.02, 15)))
        XCTAssertTrue(filter.accept(frame(1.04, 22, 0.55)))
        XCTAssertGreaterThan(filter.pose.yaw, 0)
        XCTAssertGreaterThan(filter.offset, 0)
        XCTAssertEqual(filter.frequency, 50)
        filter.recenter()
        XCTAssertEqual(filter.pose, HeadPose())
        XCTAssertEqual(filter.offset, 0)
        XCTAssertFalse(filter.accept(frame(2, 30)))
        XCTAssertNil(filter.distance)
        XCTAssertFalse(filter.accept(frame(2.02, 25)))
        XCTAssertTrue(filter.accept(frame(2.04, 20)))
    }

    private func fixture() throws -> SpatialClip {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let channels = try [Float(1), -1].map { side -> AVAudioPCMBuffer in
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24031))
            buffer.frameLength = 24031
            for i in 0..<24031 {
                // 单频校验信号与反相宽带脉冲，检查中置提取、残差和最后一个不足窗长的块。
                let tone = 0.2 * sinf(Float(i) * .pi / 32)
                buffer.floatChannelData![0][i] = tone + (i % 107 == 0 ? side * 0.07 : 0)
            }
            return buffer
        }
        return SpatialClip(channels, title: "fixture")
    }

    func testQuickLayersReconstructStereoAndKeepSides() throws {
        let input = try fixture()
        let clip = try StemSeparator.quick(input) { _, _ in }
        let data = clip.channels.map { $0.floatChannelData![0] }
        XCTAssertEqual(data.count, 6)
        var voice: Float = 0, error: Float = 0
        for i in 0..<24031 {
            voice += data[0][i] * data[0][i]
            for channel in 0...1 {
                let sum = data[0][i] + data[1][i] + data[2 + channel][i] + data[4 + channel][i]
                error = max(error, abs(sum - input.channels[channel].floatChannelData![0][i]))
            }
        }
        XCTAssertGreaterThan(voice, 100)
        XCTAssertLessThan(error, 1e-6)
        XCTAssertEqual(data[4][0] - data[5][0], 0.14, accuracy: 0.0001)
        let mix = StageMix()
        XCTAssertLessThan(mix.offset(4, width: 120), mix.offset(5, width: 120))
    }

    func testStemJoinAndSolo() throws {
        let clip = try StemSeparator.quick(fixture()) { _, _ in }
        let values = [Float](repeating: 1, count: 10)
        try StemSeparator.blend(values, values, into: clip, channel: 2, start: 0, overlap: 0)
        try StemSeparator.blend(values.map { -$0 }, values, into: clip, channel: 2, start: 4, overlap: 6)
        XCTAssertEqual(clip.channels[2].floatChannelData![0][4], 1)
        XCTAssertEqual(clip.channels[2].floatChannelData![0][7], 0, accuracy: 1e-5)
        XCTAssertEqual(clip.channels[2].floatChannelData![0][10], -1)
        XCTAssertEqual(clip.channels[3].floatChannelData![0][10], 1)
        var mix = StageMix()
        mix.solo = .bass
        XCTAssertEqual(mix.gain(.voice), 0)
        XCTAssertEqual(mix.gain(.bass), 1)
        XCTAssertThrowsError(try StemSeparator.blend([.nan], [0], into: clip, channel: 1, start: 0, overlap: 0))
    }

    func testSystemLayoutAndCleanup() throws {
        let input = try fixture()
        let original = try SystemSpatialFile.prepare(input, mix: StageMix())
        let two = try AVAudioFile(forReading: original.url)
        XCTAssertEqual(two.processingFormat.channelCount, 2)
        let clip = try StemSeparator.quick(input) { _, _ in }
        var mix = StageMix()
        mix.solo = .voice
        var temp: URL?
        try autoreleasepool {
            let surround = try SystemSpatialFile.prepare(clip, mix: mix)
            temp = surround.url
            let file = try AVAudioFile(forReading: surround.url)
            XCTAssertEqual(file.processingFormat.channelCount, 6)
            XCTAssertEqual(file.fileFormat.channelLayout?.layoutTag, kAudioChannelLayoutTag_MPEG_5_1_A)
            XCTAssertEqual(file.length, 24031)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24031))
            try file.read(into: buffer)
            for channel in 0..<6 {
                let peak = (0..<24031).reduce(Float(0)) { max($0, abs(buffer.floatChannelData![channel][$1])) }
                if channel == 2 { XCTAssertGreaterThan(peak, 0.05) }
                else { XCTAssertLessThan(peak, 0.001) }
            }
            withExtendedLifetime(surround) {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temp).path))
    }

    @MainActor
    func testSystemFilesArePlayable() async throws {
        let clip = try fixture()
        for input in [clip, try StemSeparator.quick(clip) { _, _ in }] {
            let file = try SystemSpatialFile.prepare(input, mix: StageMix())
            let playable = try await AVURLAsset(url: file.url).load(.isPlayable)
            XCTAssertTrue(playable)
            withExtendedLifetime(file) {}
        }
    }

    func testModelIntegrityRejectsWrongSizeAndContent() throws {
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertNoThrow(try ModelIntegrity.check(file, size: 3, sha: hash))
        XCTAssertThrowsError(try ModelIntegrity.check(file, size: 4, sha: hash))
        try Data("bad".utf8).write(to: file)
        XCTAssertThrowsError(try ModelIntegrity.check(file, size: 3, sha: hash))
    }

    func testHardwareAuditionSkipsCustomSlots() {
        var eq = HeadphoneEqualizer()
        eq.updatePresets([0x10,0x11,0xA0,0xA1].map { MDREqPreset(id: UInt8($0), name: "") })
        XCTAssertTrue(EQAudition.choices(eq).isEmpty)
        eq.receive(0x10)
        XCTAssertEqual(EQAudition.choices(eq).map { $0.id }, [0x11])
        eq.updateAvailability(false)
        XCTAssertTrue(EQAudition.choices(eq).isEmpty)
    }

    @MainActor
    func testLabDefaultsToDirectTracking() {
        let lab = SpatialLab()
        XCTAssertTrue(lab.mode == .headphones)
        XCTAssertFalse(lab.tracking)
    }
}

extension SpatialLabTests {
    func testHybridFFTIdentity() throws {
        let frames = CoreMLStems.frames
        var signal = [Float](repeating: 0, count: frames)
        for i in 4096..<(frames - 4096) { signal[i] = 0.25 * sinf(Float(i) * 0.0625) }
        var bins = [(Float,Float)](repeating: (0,0), count: 2048 * 336)
        try CoreMLStems.transform(signal) { h,b,r,i in bins[h*2048+b] = (r,i) }
        let reconstructed = try CoreMLStems.inverse { h,b in bins[h*2048+b] }
        var peak: Float = 0
        for i in 8192..<(frames - 8192) { peak = max(peak,abs(reconstructed[i]-signal[i])) }
        XCTAssertLessThan(peak, 0.0001)
    }

    #if targetEnvironment(simulator)
    func testCoreMLSixStemInferenceOnSimulator() async throws {
        let result = try await StemSeparator.separate(fixture(), allowDownload: true, six: true) { _, _ in }
        XCTAssertEqual(result.kind, .six)
        XCTAssertEqual(result.channels.count, 10)
        for part in [StagePart.guitar, .piano] {
            var mix = StageMix()
            mix.muted.insert(part)
            XCTAssertEqual(mix.gain(part), 0)
            mix.solo = part
            XCTAssertEqual(mix.gain(part), 1)
            XCTAssertEqual(mix.gain(.voice), 0)
            let first = try XCTUnwrap(StageMix.parts.firstIndex(of: part))
            var energy: Float = 0
            for channel in first...(first+1) {
                let data = result.channels[channel].floatChannelData![0]
                for i in 0..<24031 { energy += data[i]*data[i] }
            }
            XCTAssertTrue(energy.isFinite)
            XCTAssertGreaterThan(energy, 0)
            for channel in first...(first+1) { result.channels[channel].floatChannelData![0][100] = 0.5 }
            let file = try SystemSpatialFile.prepare(result, mix: mix)
            let reader = try AVAudioFile(forReading: file.url)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 1024))
            try reader.read(into: pcm)
            XCTAssertGreaterThan(pcm.floatChannelData![part == .guitar ? 4 : 5][100], 0.1)
            withExtendedLifetime(file) {}
        }
    }

    func testCoreMLFourStemInferenceOnSimulator() async throws {
        // 仅模拟器用合成波形验证真正的神经网络路径，绝不接受快速分层替代。
        let input = try fixture()
        let result = try await StemSeparator.separate(input, allowDownload: true) { _, _ in }
        XCTAssertEqual(result.kind, .model)
        XCTAssertEqual(result.channels.count, 6)
        var energy: Float = 0
        for buffer in result.channels {
            XCTAssertEqual(buffer.frameLength, 24031)
            for i in 0..<Int(buffer.frameLength) {
                let x = buffer.floatChannelData![0][i]
                energy += x*x
            }
        }
        XCTAssertTrue(energy.isFinite)
        XCTAssertGreaterThan(energy, 0.01)
    }
    #endif
}

extension SpatialLabTests {
    func testHeadTrackerReport() throws {
        var data = Data(repeating: 0, count: 13)
        data[5] = 0xC0
        data[12] = 9
        let report = try XCTUnwrap(TrackerPacket(data))
        XCTAssertEqual(report.pose.yaw, 90, accuracy: 0.01)
        XCTAssertEqual(report.epoch, 9)
        XCTAssertNil(TrackerPacket(Data(data.dropLast())))
        XCTAssertFalse(TrackerPacket.validMap(data))
        var filter = TrackingFilter()
        for i in 0...3 {
            _ = filter.accept(PoseSample(time: Double(i)/50, pose: HeadPose(), epoch: 8))
        }
        XCTAssertFalse(filter.accept(PoseSample(time: 0.09, pose: report.pose, epoch: 9)))
        XCTAssertEqual(filter.pose, HeadPose())
    }

    func testMeasuredLocations() throws {
        let table = try KEMAR(rate: 44100)
        XCTAssertEqual(table.taps, 128)
        let left = KEMAR.direction(HeadPose().position(azimuth: -90))
        let right = KEMAR.direction(HeadPose().position(azimuth: 90))
        XCTAssertEqual(left ^ 1, right)
        XCTAssertNotEqual(KEMAR.direction(HeadPose().position(azimuth: 0, elevation: 50)),
                          KEMAR.direction(HeadPose().position(azimuth: 0)))
        let rolled = HeadPose(roll: 90).position(azimuth: 90)
        XCTAssertEqual(rolled.y, 1, accuracy: 0.001)
        for rate in [8000.0, 48000, 96000] {
            let bank = try KEMAR(rate: rate)
            XCTAssertEqual(bank.table.count, bank.taps * 14 * 37 * 2)
            XCTAssertTrue(bank.table.allSatisfy { $0.isFinite })
        }
    }
}

extension SpatialLabTests {
    func testVerifiedHIDPowerRequest() {
        let marker = Data("#AndroidHeadTracker#1.0".utf8)
        var map = Data([5,32,0x85,1,0x75,1,0x95,1])
        func usage(_ low: UInt8, _ high: UInt8) { map.append(contentsOf: [10,low,high]) }
        func control(_ identifier: UInt8, _ off: UInt8, _ on: UInt8) {
            usage(identifier,3)
            map.append(contentsOf: [0xa1,2])
            usage(off,8)
            usage(on,8)
            map.append(contentsOf: [0xb1,0,0xc0])
        }
        control(0x16,0x40,0x41)
        control(0x19,0x55,0x51)
        usage(0x0e,3)
        map.append(contentsOf: [0x75,6,0xb1,2])
        let controlBytes = map
        let input = Data([0x75,16,0x95,3,10,0x44,5,0x81,2,10,0x45,5,0x81,2,10,0x46,5,0x75,8,0x95,1,0x81,2])
        map.append(input)
        XCTAssertEqual(TrackerControl.activation(map: map, description: marker, original: Data([16])), Data([3]))
        XCTAssertNil(TrackerControl.activation(map: map, description: Data("#AndroidHeadTracker#1.01".utf8), original: Data([0])))
        XCTAssertEqual(TrackerControl.activation(map: map, description: marker + Data(repeating: 0, count: 16), original: Data([0])), Data([3]))
        for bad in [Data(), Data([3]), Data([0,0]), Data([1]), Data([2])] {
            XCTAssertNil(TrackerControl.activation(map: map, description: marker, original: bad))
        }
        XCTAssertNil(TrackerControl.activation(map: map, description: Data(), original: Data([0])))
        XCTAssertNil(TrackerControl.activation(map: map.dropLast(), description: marker, original: Data([0])))
        map = controlBytes
        map.append(contentsOf: [0x75,1,10,0x10,0xf4,0xa1,2,10,0,0xf8,10,1,0xf8,0xb1,0,0xc0])
        map.append(input)
        XCTAssertEqual(TrackerControl.activation(map: map, description: Data("#AndroidHeadTracker#2.0#3".utf8), original: Data([0,0])), Data([3,0]))
        XCTAssertNil(TrackerControl.activation(map: map, description: Data("#AndroidHeadTracker#2.0#2".utf8), original: Data([0,0])))
    }

    func testGyroVelocityAndBoundedPrediction() throws {
        var data = Data(repeating: 0, count: 13)
        data[11] = 0x10
        let packet = try XCTUnwrap(TrackerPacket(data))
        XCTAssertEqual(packet.velocity.z, 4, accuracy: 0.001)
        var filter = TrackingFilter()
        for i in 1...3 {
            _ = filter.accept(PoseSample(time: Double(i) * 0.01, pose: packet.pose, yawRate: -229))
        }
        XCTAssertEqual(filter.projected(latency: 0.2).yaw, -10, accuracy: 0.001)
        filter.recenter()
        XCTAssertEqual(filter.projected(latency: 0.2).yaw, 0)
    }
}

extension SpatialLabTests {
    func testMotionFailoverAndRecovery() {
        var selector = MotionSelector()
        func frame(_ time: Double, _ epoch: UInt8? = nil) -> PoseSample {
            PoseSample(time: time, pose: HeadPose(), epoch: epoch)
        }
        XCTAssertNotNil(selector.read(coreMotion: frame(1), bluetooth: nil, now: 1))
        for t in [1.40, 1.43] {
            XCTAssertNil(selector.read(coreMotion: frame(1), bluetooth: frame(t, 7), now: t))
        }
        XCTAssertEqual(selector.read(coreMotion: nil, bluetooth: frame(1.47, 7), now: 1.47)?.epoch, 7)
        XCTAssertTrue(selector.usingHID)
        for t in [1.94, 1.96] {
            XCTAssertNil(selector.read(coreMotion: frame(t), bluetooth: frame(1.47, 7), now: t))
        }
        XCTAssertNotNil(selector.read(coreMotion: frame(1.98), bluetooth: nil, now: 1.98))
        XCTAssertFalse(selector.usingHID)
    }

    func testMotionRejectsStaleAndDuplicateSamples() {
        var selector = MotionSelector()
        let old = PoseSample(time: 1, pose: HeadPose())
        let bad = PoseSample(time: 2, pose: HeadPose(yaw: .nan))
        XCTAssertNil(selector.read(coreMotion: old, bluetooth: bad, now: 2))
        let current = PoseSample(time: 2, pose: HeadPose(), epoch: 1)
        XCTAssertNotNil(selector.read(coreMotion: nil, bluetooth: current, now: 2))
        XCTAssertNil(selector.read(coreMotion: nil, bluetooth: current, now: 2.01))
        XCTAssertTrue(selector.usingHID)
    }

    func testDropoutSlewAndReturn() {
        var recovery = PoseRecovery()
        let turned = HeadPose(yaw: 90, pitch: -30, roll: 6)
        XCTAssertEqual(recovery.step(turned, now: 1), turned)
        XCTAssertEqual(recovery.step(nil, now: 1.5).yaw, 86.4, accuracy: 0.001)
        for i in 1...60 { _ = recovery.step(nil, now: 1.5 + 0.02 * Double(i)) }
        XCTAssertEqual(recovery.step(nil, now: 2.72), HeadPose())
        XCTAssertEqual(recovery.step(turned, now: 2.74).yaw, 4.8, accuracy: 0.001)
        for i in 1...20 { _ = recovery.step(turned, now: 2.74 + 0.02 * Double(i)) }
        XCTAssertEqual(recovery.step(HeadPose(), now: 3.16), HeadPose())
    }
}

extension SpatialLabTests {
    func testTrackerSearchAcceptsOnlyUniqueConnectableModel() {
        var scan = TrackerDiscovery()
        let id = UUID()
        scan.observe(id: id, local: "LE_WF-1000XM5", cached: nil, canConnect: false)
        XCTAssertNil(scan.unique)
        scan.observe(id: id, local: "LE_Sony YY2963", cached: "WF-1000XM5", canConnect: true)
        XCTAssertEqual(scan.unique, id)
        scan.observe(id: id, local: nil, cached: "YY2963", canConnect: true)
        XCTAssertEqual(scan.matched.count, 1)
        scan.observe(id: UUID(), local: "WF-1000XM5", cached: nil, canConnect: false)
        XCTAssertNil(scan.unique)
    }

    func testTrackerSearchRejectsMissingConflictingAndPartialNames() {
        var scan = TrackerDiscovery()
        for name in ["WH-1000XM5", "YY29630", "Bob WF-1000XM5", "WF-1000XM50", ""] {
            scan.observe(id: UUID(), local: name, cached: nil, canConnect: true)
        }
        scan.observe(id: UUID(), local: nil, cached: nil, canConnect: true)
        scan.observe(id: UUID(), local: "YY2963", cached: "WH-1000XM5", canConnect: true)
        XCTAssertTrue(scan.matched.isEmpty)
        XCTAssertTrue(scan.connectable.isEmpty)
    }
}

extension SpatialLabTests {
    func testXM5MotionCapabilitiesOnlyIssueReads() {
        let audit = MDRMotionAudit(functions: [0xB0, 0xB2, 0xB6, 0xB7, 0xB8, 0xFF])
        XCTAssertEqual(audit.queries, [[0xB2, 0x10], [0xB6, 0x10], [0xB2, 0x21], [0xB0, 0x00]])
        XCTAssertTrue(audit.summary.contains("加速度计型（B7）"))
        XCTAssertTrue(MDRMotionAudit(functions: [0xB7, 0xFF]).queries.isEmpty)
        XCTAssertEqual(MDRMotionAudit(functions: [0xB5, 0xB3]).queries, [[0xB2, 0x20]])
    }

    func testMotionGATTSettingSeparateFromAvailability() {
        var audit = MDRMotionAudit(functions: [0xB2, 0xB6, 0xB7])
        audit.receive([0xB3, 0x10, 0])
        audit.receive([0xB7, 0x10, 1])
        audit.receive([0xB3, 0x21, 0, 1])
        XCTAssertEqual(audit.available, true)
        XCTAssertEqual(audit.enabled, false)
        XCTAssertEqual(audit.optimizationAvailable, true)
        XCTAssertEqual(audit.optimized, true)
        audit.receive([0xB9, 0x10, 0])
        audit.receive([0xB5, 0x10, 1])
        audit.receive([0xB5, 0x21, 0, 0])
        XCTAssertEqual(audit.enabled, true)
        XCTAssertEqual(audit.available, false)
        XCTAssertEqual(audit.optimized, false)
    }

    func testMotionAuditRejectsUnrelatedAndMalformedReplies() {
        var audit = MDRMotionAudit(functions: [0xB2, 0xB6])
        let packets: [[UInt8]] = [[], [0xB3, 0x10], [0xB3, 0x10, 2], [0xB3, 0x10, 0, 0],
            [0xB3, 0x20, 0, 1], [0xB5, 0x21, 1, 2], [0xB7, 0x21, 0], [0xB8, 0x10, 0]]
        for packet in packets { audit.receive(packet) }
        XCTAssertNil(audit.available)
        XCTAssertNil(audit.enabled)
        XCTAssertNil(audit.optimized)
        XCTAssertNil(audit.optimizationAvailable)
    }
}
