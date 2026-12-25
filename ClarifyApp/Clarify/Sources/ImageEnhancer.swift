import CoreImage
import CoreML
import CoreVideo
import Foundation
import UIKit

// MARK: - 模型与增强配置

enum EnhanceError: LocalizedError {
    case modelMissing
    case modelLoadFailed(String)
    case invalidImage
    case inferenceFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelMissing: return "内置超分模型缺失，请重新安装应用。"
        case .modelLoadFailed(let s): return "模型加载失败：\(s)"
        case .invalidImage: return "无法读取这张照片，请换一张重试。"
        case .inferenceFailed(let s): return "增强失败：\(s)"
        }
    }
}

enum EnhanceLevel: String, CaseIterable, Identifiable {
    case natural, standard, strong

    var id: String { rawValue }
    var title: String {
        switch self {
        case .natural: return "自然"
        case .standard: return "标准"
        case .strong: return "强力"
        }
    }
    var subtitle: String {
        switch self {
        case .natural: return "轻度提清晰，最贴近原图"
        case .standard: return "真实纹理与清晰度平衡"
        case .strong: return "细节更突出，色彩仍锁原图"
        }
    }
    /// AI 细节保留权重（其余为 Lanczos 原图，锁住肤色与曝光）
    var aiWeight: CGFloat {
        switch self {
        case .natural: return 0.65
        case .standard: return 0.80
        case .strong: return 0.92
        }
    }
    /// 最终亮度通道轻微提清晰（只提微对比，不改色彩）
    var fineSharpness: Float {
        switch self {
        case .natural: return 0.16
        case .standard: return 0.26
        case .strong: return 0.38
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case jpeg, png

    var id: String { rawValue }
    var title: String { self == .jpeg ? "高清 JPEG" : "无损 PNG" }

    func data(from image: UIImage) -> Data? {
        self == .jpeg ? image.jpegData(compressionQuality: 0.96) : image.pngData()
    }
}

// MARK: - 顶左原点 BGRA 缓冲

private struct RawBGRA {
    let data: Data
    let width: Int
    let height: Int
    let rowBytes: Int
}

/// 八种轴对齐方向变换：把「正立输出块」像素坐标映射到 CoreML 输出缓冲的原始坐标。
private enum TileOrientation: Int, CaseIterable {
    case identity = 0
    case flipX = 1
    case flipY = 2
    case rot180 = 3
    case transpose = 4
    case transverse = 5
    case rot90 = 6
    case rot270 = 7

    func map(x: Int, y: Int, size: Int) -> (Int, Int) {
        let last = size - 1
        switch self {
        case .identity:  return (x, y)
        case .flipX:     return (last - x, y)
        case .flipY:     return (x, last - y)
        case .rot180:    return (last - x, last - y)
        case .transpose: return (y, x)
        case .transverse:return (last - y, last - x)
        case .rot90:     return (last - y, x)
        case .rot270:    return (y, last - x)
        }
    }
}

// MARK: - 离线照片超分引擎

/// 1.1.0：改用完整照片模型 RealESRGAN_x4plus（取代强降噪的 general-x4v3 小模型），
/// 恢复真机验证通过的纯字节八方向校准/无缝拼接；
/// 新增「全局 RGB 均值锁回原图 + Lanczos 底图按档位融合」，杜绝发白/塑料感，
/// 最后仅做一次亮度通道轻锐化。零网络、无水印。
final class ImageEnhancer {
    static let shared = ImageEnhancer()

    private let tileSize = 256
    private let overlap = 16
    private let scale = 4
    private let maxOutputSide = 4096
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: CGColorSpaceCreateDeviceRGB()
    ])
    private let queue = DispatchQueue(label: "com.king.clarify.enhancer", qos: .userInitiated)
    private var model: MLModel?
    private var orientation: TileOrientation?

    private init() {}

    func warmUp(completion: (() -> Void)? = nil) {
        queue.async {
            try? self.prepare()
            DispatchQueue.main.async { completion?() }
        }
    }

    private func prepare() throws {
        if model != nil { return }
        guard let url = Bundle.main.url(forResource: "ClarifySR", withExtension: "mlmodelc") else {
            throw EnhanceError.modelMissing
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        do {
            model = try MLModel(contentsOf: url, configuration: config)
        } catch {
            throw EnhanceError.modelLoadFailed(error.localizedDescription)
        }
    }

    /// 在后台串行队列执行超分，进度回调始终位于主队列。
    func enhance(
        _ image: UIImage,
        level: EnhanceLevel,
        progress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<UIImage, Error>) -> Void
    ) {
        queue.async {
            do {
                try self.prepare()
                guard let model = self.model else { throw EnhanceError.modelMissing }
                let ori = try self.calibrate(model: model)
                let normalized = self.normalizeOrientation(image)
                guard let source = normalized.cgImage else { throw EnhanceError.invalidImage }

                DispatchQueue.main.async { progress(0.04, "正在加载离线照片超分模型…") }

                let srcW = source.width
                let srcH = source.height
                let downscale = min(1.0, Double(self.maxOutputSide) / (Double(max(srcW, srcH)) * Double(self.scale)))
                let workW = max(1, Int(round(Double(srcW) * downscale)))
                let workH = max(1, Int(round(Double(srcH) * downscale)))
                guard let scaledCG = self.scaled(source, width: workW, height: workH),
                      let src = self.rawBGRA(from: scaledCG) else {
                    throw EnhanceError.invalidImage
                }
                let outW = workW * self.scale
                let outH = workH * self.scale
                let expected = self.tileSize * self.scale
                let pad = self.overlap * self.scale
                let dstRow = outW * 4
                var outData = Data(count: outH * dstRow)

                let stride = self.tileSize - 2 * self.overlap
                let xs = self.tileStarts(total: workW, stride: stride)
                let ys = self.tileStarts(total: workH, stride: stride)
                let total = xs.count * ys.count
                var done = 0

                try outData.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.baseAddress else { throw EnhanceError.invalidImage }
                    for y in ys {
                        let validH = min(stride, workH - y)
                        for x in xs {
                            let validW = min(stride, workW - x)
                            guard let inputPB = self.makeTileBuffer(
                                from: src, x: x - self.overlap, y: y - self.overlap
                            ) else { throw EnhanceError.invalidImage }

                            let outPB: CVPixelBuffer
                            do {
                                outPB = try self.predict(model: model, inputPB: inputPB)
                            } catch {
                                throw EnhanceError.inferenceFailed(error.localizedDescription)
                            }
                            guard CVPixelBufferGetWidth(outPB) == expected,
                                  CVPixelBufferGetHeight(outPB) == expected else {
                                throw EnhanceError.inferenceFailed("模型输出尺寸异常")
                            }
                            CVPixelBufferLockBaseAddress(outPB, .readOnly)
                            let tileBase = CVPixelBufferGetBaseAddress(outPB)
                            let tileRow = CVPixelBufferGetBytesPerRow(outPB)
                            let copyW = validW * self.scale
                            let copyH = validH * self.scale
                            if let tileBase = tileBase {
                                for oy in 0..<copyH {
                                    let ty = pad + oy
                                    // 1.0.6 实证：顶左字节造 CGImage 时需统一翻一次行序
                                    let dRow = (outH - 1 - (y * self.scale + oy)) * dstRow + x * self.scale * 4
                                    for ox in 0..<copyW {
                                        let tx = pad + ox
                                        let (rx, ry) = ori.map(x: tx, y: ty, size: expected)
                                        let s = tileBase.advanced(by: ry * tileRow + rx * 4)
                                        let d = dstBase.advanced(by: dRow + ox * 4)
                                        d.advanced(by: 0).copyMemory(from: s.advanced(by: 0), byteCount: 1)
                                        d.advanced(by: 1).copyMemory(from: s.advanced(by: 1), byteCount: 1)
                                        d.advanced(by: 2).copyMemory(from: s.advanced(by: 2), byteCount: 1)
                                        d.advanced(by: 3).storeBytes(of: UInt8(255), as: UInt8.self)
                                    }
                                }
                            }
                            CVPixelBufferUnlockBaseAddress(outPB, .readOnly)
                            guard tileBase != nil else {
                                throw EnhanceError.inferenceFailed("无法读取模型输出")
                            }

                            done += 1
                            let ratio = 0.08 + 0.84 * Double(done) / Double(max(1, total))
                            DispatchQueue.main.async {
                                progress(ratio, "AI 分块增强中 · \(done)/\(total)")
                            }
                        }
                    }
                }

                guard let stitched = self.cgImage(from: outData, width: outW, height: outH) else {
                    throw EnhanceError.invalidImage
                }
                guard let result = self.postProcess(stitched, original: scaledCG, level: level) else {
                    throw EnhanceError.invalidImage
                }
                DispatchQueue.main.async {
                    progress(1.0, "完成 · 无水印输出")
                    completion(.success(result))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - 方向自校准（只跑一次，纯字节）

    private func calibrate(model: MLModel) throws -> TileOrientation {
        if let cached = orientation { return cached }
        let chosen: TileOrientation
        if let inputPB = quadrantTestPixelBuffer(),
           let outPB = try? predict(model: model, inputPB: inputPB),
           CVPixelBufferGetWidth(outPB) == tileSize * scale,
           CVPixelBufferGetHeight(outPB) == tileSize * scale,
           let measured = quadrantRGB(outPB) {
            let expected: [(CGFloat, CGFloat, CGFloat)] = [
                (1, 0, 0), // 左上 红
                (0, 1, 0), // 右上 绿
                (0, 0, 1), // 左下 蓝
                (1, 1, 0)  // 右下 黄
            ]
            let size = tileSize * scale
            let q = size / 4
            var best = TileOrientation.identity
            var bestErr = CGFloat.infinity
            for ori in TileOrientation.allCases {
                var err: CGFloat = 0
                for qi in 0..<4 {
                    let ux = (qi == 0 || qi == 2) ? q : (3 * q)
                    let uy = (qi == 0 || qi == 1) ? q : (3 * q)
                    let (rx, ry) = ori.map(x: ux, y: uy, size: size)
                    let ri = (rx < size / 2) ? ((ry < size / 2) ? 0 : 2) : ((ry < size / 2) ? 1 : 3)
                    let m = measured[ri]
                    let e = expected[qi]
                    err += (m.0 - e.0) * (m.0 - e.0)
                        + (m.1 - e.1) * (m.1 - e.1)
                        + (m.2 - e.2) * (m.2 - e.2)
                }
                if err < bestErr { bestErr = err; best = ori }
            }
            if bestErr > 1.2 {
                throw EnhanceError.inferenceFailed("模型输出异常，请重试")
            }
            chosen = best
        } else {
            chosen = .identity
        }
        orientation = chosen
        return chosen
    }

    private func quadrantTestPixelBuffer() -> CVPixelBuffer? {
        guard let pb = makePixelBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        let half = tileSize / 2
        for y in 0..<tileSize {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<tileSize {
                var b: UInt8
                var g: UInt8
                var r: UInt8
                switch (x < half, y < half) {
                case (true, true):    (b, g, r) = (0, 0, 255)    // 左上 红
                case (false, true):   (b, g, r) = (0, 255, 0)    // 右上 绿
                case (true, false):   (b, g, r) = (255, 0, 0)    // 左下 蓝
                default:              (b, g, r) = (0, 255, 255)  // 右下 黄
                }
                let o = x * 4
                row.advanced(by: o + 0).storeBytes(of: b, as: UInt8.self)
                row.advanced(by: o + 1).storeBytes(of: g, as: UInt8.self)
                row.advanced(by: o + 2).storeBytes(of: r, as: UInt8.self)
                row.advanced(by: o + 3).storeBytes(of: UInt8(255), as: UInt8.self)
            }
        }
        return pb
    }

    private func quadrantRGB(_ pb: CVPixelBuffer) -> [(CGFloat, CGFloat, CGFloat)]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        var sums = [(0.0, 0.0, 0.0), (0.0, 0.0, 0.0), (0.0, 0.0, 0.0), (0.0, 0.0, 0.0)]
        var counts = [0, 0, 0, 0]
        let step = max(4, w / 64)
        var y = 0
        while y < h {
            let row = base.advanced(by: y * rowBytes)
            var x = 0
            while x < w {
                let qi = (x < w / 2) ? ((y < h / 2) ? 0 : 2) : ((y < h / 2) ? 1 : 3)
                let o = x * 4
                sums[qi].0 += Double(row.advanced(by: o + 2).load(as: UInt8.self))
                sums[qi].1 += Double(row.advanced(by: o + 1).load(as: UInt8.self))
                sums[qi].2 += Double(row.advanced(by: o + 0).load(as: UInt8.self))
                counts[qi] += 1
                x += step
            }
            y += step
        }
        return sums.enumerated().map { i, s in
            let n = Double(max(1, counts[i]))
            return (CGFloat(s.0 / n / 255.0), CGFloat(s.1 / n / 255.0), CGFloat(s.2 / n / 255.0))
        }
    }

    // MARK: - Core ML / 位图基础工具

    private func predict(model: MLModel, inputPB: CVPixelBuffer) throws -> CVPixelBuffer {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "inputImage": MLFeatureValue(pixelBuffer: inputPB)
        ])
        let prediction = try model.prediction(from: input)
        guard let pb = prediction.featureValue(for: "outputImage")?.imageBufferValue else {
            throw EnhanceError.inferenceFailed("模型未返回图像结果")
        }
        return pb
    }

    private func makePixelBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, tileSize, tileSize, kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func scaled(_ cg: CGImage, width: Int, height: Int) -> CGImage? {
        let ci = CIImage(cgImage: cg)
        let factor = CGFloat(width) / CGFloat(cg.width)
        let filter = CIFilter(name: "CILanczosScaleTransform")
        filter?.setValue(ci, forKey: kCIInputImageKey)
        filter?.setValue(factor, forKey: kCIInputScaleKey)
        filter?.setValue(1.0, forKey: kCIInputAspectRatioKey)
        let out = filter?.outputImage ?? ci
        return ciContext.createCGImage(out, from: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// 从朝上的 CGImage 提取顶左原点 BGRA 原始字节。
    private func rawBGRA(from cg: CGImage) -> RawBGRA? {
        let w = cg.width
        let h = cg.height
        let rowBytes = w * 4
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let buf = ctx.data else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return RawBGRA(data: Data(bytes: buf, count: h * rowBytes),
                       width: w, height: h, rowBytes: rowBytes)
    }

    private func cgImage(from data: Data, width: Int, height: Int) -> CGImage? {
        let rowBytes = width * 4
        guard data.count == height * rowBytes,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func makeTileBuffer(from src: RawBGRA, x: Int, y: Int) -> CVPixelBuffer? {
        guard let pb = makePixelBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let dstRow = CVPixelBufferGetBytesPerRow(pb)

        return src.data.withUnsafeBytes { srcBuf -> CVPixelBuffer? in
            guard let srcBase = srcBuf.baseAddress else { return nil }
            for ty in 0..<tileSize {
                let sy = min(max(y + ty, 0), src.height - 1)
                let sRow = sy * src.rowBytes
                let dRow = ty * dstRow
                for tx in 0..<tileSize {
                    let sx = min(max(x + tx, 0), src.width - 1)
                    let so = sRow + sx * 4
                    let d = dRow + tx * 4
                    dstBase.advanced(by: d + 0).copyMemory(from: srcBase.advanced(by: so + 0), byteCount: 1)
                    dstBase.advanced(by: d + 1).copyMemory(from: srcBase.advanced(by: so + 1), byteCount: 1)
                    dstBase.advanced(by: d + 2).copyMemory(from: srcBase.advanced(by: so + 2), byteCount: 1)
                    dstBase.advanced(by: d + 3).storeBytes(of: UInt8(255), as: UInt8.self)
                }
            }
            return pb
        }
    }

    private func normalizeOrientation(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up { return image }
        let rect = CGRect(origin: .zero, size: image.size)
        UIGraphicsBeginImageContextWithOptions(image.size, false, image.scale)
        image.draw(in: rect)
        let out = UIGraphicsGetImageFromCurrentImageContext() ?? image
        UIGraphicsEndImageContext()
        return out
    }

    private func tileStarts(total: Int, stride: Int) -> [Int] {
        var result: [Int] = []
        var pos = 0
        while pos < total {
            result.append(pos)
            pos += stride
        }
        return result
    }

    // MARK: - 色彩锁定 + 真实感融合

    /// 把 AI 结果的全局 RGB 均值锁回 Lanczos 原图，再按档位与原图融合；
    /// 保留 AI 的真实纹理/边缘，杜绝 GAN 常见的整幅发白与肤色偏移。
    private func colorLockBlend(_ ai: RawBGRA, _ base: RawBGRA, weight w: CGFloat) -> Data? {
        guard ai.width == base.width, ai.height == base.height,
              ai.rowBytes == base.rowBytes else { return nil }
        let count = ai.height * ai.rowBytes
        var aiSum = [0.0, 0.0, 0.0]
        var baseSum = [0.0, 0.0, 0.0]
        var n = 0.0
        let step = 8
        return ai.data.withUnsafeBytes { aiRaw -> Data? in
            guard let a = aiRaw.baseAddress else { return nil }
            return base.data.withUnsafeBytes { baseRaw -> Data? in
                guard let b = baseRaw.baseAddress else { return nil }
                var y = 0
                while y < ai.height {
                    let row = y * ai.rowBytes
                    var x = 0
                    while x < ai.width {
                        let o = row + x * 4
                        for c in 0..<3 {
                            aiSum[c] += Double(a.advanced(by: o + c).load(as: UInt8.self))
                            baseSum[c] += Double(b.advanced(by: o + c).load(as: UInt8.self))
                        }
                        n += 1
                        x += step
                    }
                    y += step
                }
                guard n > 0 else { return nil }
                let delta = (0..<3).map { c -> Double in
                    max(-40, min(40, (baseSum[c] - aiSum[c]) / n))
                }
                var out = Data(count: count)
                out.withUnsafeMutableBytes { outRaw in
                    guard let d = outRaw.baseAddress else { return }
                    for i in stride(from: 0, to: count, by: 4) {
                        for c in 0..<3 {
                            let aiVal = min(255, max(0, Double(a.advanced(by: i + c).load(as: UInt8.self)) + delta[c]))
                            let baseVal = Double(b.advanced(by: i + c).load(as: UInt8.self))
                            let mixed = w * aiVal + (1.0 - w) * baseVal
                            d.advanced(by: i + c).storeBytes(of: UInt8(min(255, max(0, mixed.rounded()))), as: UInt8.self)
                        }
                        d.advanced(by: i + 3).storeBytes(of: UInt8(255), as: UInt8.self)
                    }
                }
                return out
            }
        }
    }

    /// 均值锁定 + 真实感融合 + 亮度通道轻锐化；不绘制任何文字或水印。
    private func postProcess(_ aiCG: CGImage, original baseCG: CGImage, level: EnhanceLevel) -> UIImage? {
        guard let ai = rawBGRA(from: aiCG), let base = rawBGRA(from: baseCG),
              let blended = colorLockBlend(ai, base, weight: level.aiWeight),
              let fusedCG = cgImage(from: blended, width: ai.width, height: ai.height) else {
            return nil
        }
        var ci = CIImage(cgImage: fusedCG)
        let sharp = CIFilter(name: "CISharpenLuminance")
        sharp?.setValue(ci, forKey: kCIInputImageKey)
        sharp?.setValue(level.fineSharpness, forKey: kCIInputSharpnessKey)
        sharp?.setValue(2.0, forKey: kCIInputRadiusKey)
        if let out = sharp?.outputImage { ci = out }
        guard let finalCG = ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: ai.width, height: ai.height)) else {
            return UIImage(cgImage: fusedCG, scale: 1.0, orientation: .up)
        }
        return UIImage(cgImage: finalCG, scale: 1.0, orientation: .up)
    }
}
