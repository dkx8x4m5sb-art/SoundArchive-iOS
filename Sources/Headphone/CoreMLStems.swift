import Foundation
import Accelerate
import CoreML

enum CoreMLStems {
    static let root = URL.cachesDirectory.appendingPathComponent("SpatialModels", isDirectory: true)
    static let compiled = root.appendingPathComponent("HTDemucs-730418d.mlmodelc", isDirectory: true)
    static let legacy = root.appendingPathComponent("htdemucs.safetensors")
    static let files: [(String, Int, String)] = [
        ("Manifest.json",617,"80d694c50681027c1ef1650dbcea7518f1caa20c913cec2cde3ce86ee3872e77"),
        ("Data/com.apple.CoreML/model.mlmodel",609766,"790ed91e443ff3e446f1bac328a389b377f3656f0b09ac526817caa467aceeac"),
        ("Data/com.apple.CoreML/weights/weight.bin",104599040,"508b3a0e3f9fd69db1e252ee120d5fc5cff742cad4a3bea9ccab42248f80efb3")
    ]

    static let sixCompiled = root.appendingPathComponent("HTDemucs6-f7f11bf.mlmodelc", isDirectory: true)
    static let sixFiles: [(String, Int, String)] = [
        ("Manifest.json",617,"b807b2a4f902c3a42e5c7cca1cc85541c3e1afdbd6865b8d1d5bda376b3c48c4"),
        ("Data/com.apple.CoreML/model.mlmodel",627359,"af1a4646165cbc37ab20d9d133e824974946a25c047569c9266f1dea1cfae917"),
        ("Data/com.apple.CoreML/weights/weight.bin",76492120,"dbd1f866f3cf590563ed72aebff3c7fc6d7f7a022b874d792fe486854ec1054f")
    ]

    static func install(six: Bool, progress: @escaping StemSeparator.Progress) async throws {
        let base = six ?
            "https://huggingface.co/GOVO/HTDemucs_6S_CoreML/resolve/f7f11bf599d5aa5fd5af0355ea7bffec72c0b7b8/HTDemucs_6S_Split_F16.mlpackage/" :
            "https://huggingface.co/mlboydaisuke/HTDemucs-CoreML/resolve/730418d2866d3028d97401b6a4707ef483570fc7/HTDemucs_SourceSeparation_F32.mlpackage/"
        let fm = FileManager.default
        let package = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mlpackage", isDirectory: true)
        defer { try? fm.removeItem(at: package) }
        for (path, size, sha) in (six ? sixFiles : files) {
            try Task.checkCancellation()
            let target = package.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (url, response) = try await URLSession.shared.download(from: URL(string: base + path)!,
                                                                       delegate: ModelTransfer(size: size, progress: progress))
            defer { try? fm.removeItem(at: url) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw SeparationIssue("Core ML 模型下载失败，请检查网络。")
            }
            try ModelIntegrity.check(url, size: size, sha: sha)
            try fm.moveItem(at: url, to: target)
        }
        try Task.checkCancellation()
        progress("编译 Core ML 模型", 0)
        let folder = try await MLModel.compileModel(at: package)
        defer { try? fm.removeItem(at: folder) }
        try Task.checkCancellation()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.moveItem(at: folder, to: six ? sixCompiled : compiled)
        try? fm.removeItem(at: legacy)
    }

    static let frames = 343980
    static let bins = 2048
    static let hops = 336

    // 模型输入为复频谱（左右声道各实部、虚部）和立体声时域信号。
    // 周期 Hann 窗，正交 FFT，首窗中心位于 512，边界镜像填充。
    static func transform(_ input: [Float], _ write: (Int, Int, Float, Float) -> Void) throws {
        let n = bins * 2
        guard input.count == frames,
              let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .FORWARD) else { throw LabError.separation }
        defer { vDSP_DFT_DestroySetup(setup) }
        let window = (0..<n).map { (1 - cosf(2 * .pi * Float($0) / Float(n))) / 128 }
        var x = [Float](repeating: 0, count: n)
        let zero = x
        var real = x, imag = x
        for h in 0..<hops {
            try Task.checkCancellation()
            for i in 0..<n {
                let j = abs(h * 1024 - 1536 + i)
                x[i] = input[j < frames ? j : 2 * frames - 2 - j] * window[i]
            }
            vDSP_DFT_Execute(setup, x, zero, &real, &imag)
            for b in 0..<bins { write(h, b, real[b], imag[b]) }
        }
    }

    static func inverse(_ read: (Int, Int) -> (Float, Float)) throws -> [Float] {
        let n = bins * 2
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .INVERSE) else { throw LabError.separation }
        defer { vDSP_DFT_DestroySetup(setup) }
        let window = (0..<n).map { (1 - cosf(2 * .pi * Float($0) / Float(n))) / 192 }
        var output = [Float](repeating: 0, count: frames)
        var real = [Float](repeating: 0, count: n)
        var imag = real, x = real, discard = real
        for h in 0..<hops {
            try Task.checkCancellation()
            real[0] = read(h, 0).0
            for b in 1..<bins {
                let (r, i) = read(h, b)
                real[b] = r
                real[n-b] = r
                imag[b] = i
                imag[n-b] = -i
            }
            vDSP_DFT_Execute(setup, real, imag, &x, &discard)
            let start = h * 1024 - 1536
            for i in max(0,-start)..<min(n,frames-start) { output[start+i] += x[i] * window[i] }
        }
        return output
    }

    static func resample(_ data: [Float], count: Int) -> [Float] {
        if data.count == count { return data }
        let scale = Double(data.count) / Double(count)
        return (0..<count).map { i in
            let at = Double(i) * scale
            let j = Int(at)
            return data[j] + (data[min(j+1,data.count-1)] - data[j]) * Float(at - Double(j))
        }
    }

    static func predict(_ model: MLModel, left: [Float], right: [Float], rate: Int, six: Bool) throws -> [[Float]] {
        let count = Int((Double(left.count) * 44100 / Double(rate)).rounded(.up))
        guard count > 0, count <= frames else { throw LabError.separation }
        let pad = (frames - count) / 2
        let spectrum = try MLMultiArray(shape: [1,4,2048,336], dataType: .float16)
        let wave = try MLMultiArray(shape: [1,2,343980], dataType: .float16)
        let spec = spectrum.dataPointer.assumingMemoryBound(to: Float16.self)
        let pcm = wave.dataPointer.assumingMemoryBound(to: Float16.self)
        defer { withExtendedLifetime((wave, spectrum)) {} }
        for channel in 0..<2 {
            let signal = resample(channel == 0 ? left : right, count: count)
            var padded = [Float](repeating: 0, count: frames)
            padded.replaceSubrange(pad..<(pad+count), with: signal)
            for i in 0..<frames { pcm[channel*frames+i] = Float16(padded[i]) }
            try transform(padded) { h,b,r,i in
                let at = (2 * channel * bins + b) * hops + h
                spec[at] = Float16(r)
                spec[at + bins*hops] = Float16(i)
            }
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["audio_waveform":wave, "spectral_magnitude":spectrum])
        let prediction = try model.prediction(from: features)
        let channels = six ? 12 : 8
        let frequencyShape: [NSNumber] = [1,NSNumber(value: channels * 2),2048,336]
        let timeShape: [NSNumber] = [1,NSNumber(value: channels),343980]
        guard let f = prediction.featureValue(for: "freq_output")?.multiArrayValue,
              let t = prediction.featureValue(for: "time_output")?.multiArrayValue,
              f.shape == frequencyShape, t.shape == timeShape,
              f.dataType == .float16, t.dataType == .float16 else {
            throw SeparationIssue("Core ML 输出格式不匹配。")
        }
        let fs = f.strides.map { $0.intValue }, ts = t.strides.map { $0.intValue }
        let freq = f.dataPointer.assumingMemoryBound(to: Float16.self)
        let time = t.dataPointer.assumingMemoryBound(to: Float16.self)
        defer { withExtendedLifetime((f,t)) {} }
        var result = [[Float]]()
        // 模型声道顺序为鼓、贝斯、伴奏、人声，六声部另有吉他和钢琴，每组先左后右。
        for channel in 0..<channels {
            let restored = try inverse { h,b in
                let at = channel * 2 * fs[1] + b * fs[2] + h * fs[3]
                return (Float(freq[at]), Float(freq[at + fs[1]]))
            }
            var samples = [Float](repeating: 0, count: count)
            for i in 0..<count {
                samples[i] = restored[i+pad] + Float(time[channel * ts[1] + (i+pad) * ts[2]])
            }
            result.append(resample(samples, count: left.count))
        }
        return result
    }
}
