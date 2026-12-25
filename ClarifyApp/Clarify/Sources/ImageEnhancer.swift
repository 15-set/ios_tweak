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
        case .natural: return "轻度去噪，保留原始质感"
        case .standard: return "清晰度与细节平衡"
        case .strong: return "强化纹理与边缘细节"
        }
    }
    var sharpness: Float {
        switch self {
        case .natural: return 0.22
        case .standard: return 0.52
        case .strong: return 0.88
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

// MARK: - 离线 Core ML 超分引擎

/// 完全在本机运行 Real-ESRGAN (realesr-general-x4v3) Core ML 模型。
/// 固定 128×128 输入、4× 输出，带上下文的无缝分块拼接。
/// 1.0.4 修复 1.0.3 全黑：
///  1) 输入块由顶左原点 BGRA 直接构造（不走 CIContext→CVPixelBuffer 渲染，杜绝空缓冲）；
///  2) 模型输出强制补 alpha=255（CoreML 图像输出 alpha 可能为 0，透明合成即全黑）；
///  3) 方向自校准真正把四色测试图写进输入缓冲，且翻转矩阵顺序修正（1.0.3 的
///     scale.translatedBy 会把图像整体移出画布，只要触发翻转就必然全黑）。
/// 不请求网络、不添加任何水印或标识。
final class ImageEnhancer {
    static let shared = ImageEnhancer()

    private let tileSize = 128
    private let overlap = 16
    private let scale = 4
    private let maxOutputSide = 4096
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "com.king.clarify.enhancer", qos: .userInitiated)
    private var model: MLModel?
    private var calibration: (flipX: Bool, flipY: Bool)?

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
                let cal = try self.calibrate(model: model)
                let normalized = self.normalizeOrientation(image)
                guard let source = normalized.cgImage else { throw EnhanceError.invalidImage }

                DispatchQueue.main.async { progress(0.04, "正在加载离线超分模型…") }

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

                let stride = self.tileSize - 2 * self.overlap
                let xs = self.tileStarts(total: workW, stride: stride)
                let ys = self.tileStarts(total: workH, stride: stride)
                let total = xs.count * ys.count
                var done = 0

                // 按行合成并即时渲染成 CGImage，避免整图 filter 链过长占用内存
                var rowImages: [CGImage] = []
                rowImages.reserveCapacity(ys.count)

                for y in ys {
                    let validH = min(stride, workH - y)
                    let rowH = validH * self.scale
                    var rowComposite: CIImage?

                    for x in xs {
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
                        guard var outCI = self.opaqueTileCI(from: outPB, size: expected) else {
                            throw EnhanceError.inferenceFailed("无法读取模型输出")
                        }
                        outCI = self.align(outCI, size: expected, cal: cal)

                        let validW = min(stride, workW - x)
                        let copyW = validW * self.scale
                        let copyH = validH * self.scale
                        // 输入块顶部/左侧各多取 overlap，故有效区从 (pad, pad) 开始；
                        // 换算到 CI 左下原点：y = 总高 - pad - 有效高
                        let cropBottom = expected - pad - copyH
                        let validCI = outCI.cropped(to: CGRect(
                            x: pad, y: cropBottom, width: copyW, height: copyH
                        ))
                        // 放到行画布的 (x*scale, 行顶部) —— 行内所有块顶部对齐
                        let dx = CGFloat(x * self.scale - pad)
                        let dy = CGFloat(rowH - copyH - cropBottom)
                        let placed = validCI.transformed(by: CGAffineTransform(translationX: dx, y: dy))
                        rowComposite = self.composite(placed, over: rowComposite)

                        done += 1
                        let ratio = 0.08 + 0.84 * Double(done) / Double(max(1, total))
                        DispatchQueue.main.async {
                            progress(ratio, "AI 分块增强中 · \(done)/\(total)")
                        }
                    }

                    guard let rowCI = rowComposite?.cropped(to: CGRect(x: 0, y: 0, width: outW, height: rowH)),
                          let rowCG = self.ciContext.createCGImage(rowCI, from: rowCI.extent) else {
                        throw EnhanceError.inferenceFailed("无法合成增强行")
                    }
                    rowImages.append(rowCG)
                }

                // 把各行按纵向位置合成到完整画布
                var fullComposite: CIImage?
                for (idx, y) in ys.enumerated() {
                    let validH = min(stride, workH - y)
                    let rowH = validH * self.scale
                    let rowCI = CIImage(cgImage: rowImages[idx])
                    let dy = CGFloat(outH - y * self.scale - rowH)
                    let placed = rowCI.transformed(by: CGAffineTransform(translationX: 0, y: dy))
                    fullComposite = self.composite(placed, over: fullComposite)
                }

                guard let finalCI = fullComposite?.cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH)),
                      let stitched = self.ciContext.createCGImage(finalCI, from: finalCI.extent) else {
                    throw EnhanceError.invalidImage
                }
                let result = self.postProcess(stitched, level: level)
                DispatchQueue.main.async {
                    progress(1.0, "完成 · 无水印输出")
                    completion(.success(result))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - 方向自校准（只跑一次）

    /// 用「左上红 / 右上绿 / 左下蓝 / 右下黄」四色块走一次完整模型链路，
    /// 看输出里红色落在哪个象限，即可精确判定是否存在上下/左右翻转。
    private func calibrate(model: MLModel) throws -> (flipX: Bool, flipY: Bool) {
        if let cached = calibration { return cached }
        let result: (flipX: Bool, flipY: Bool)
        if let inputPB = quadrantTestPixelBuffer(),
           let outPB = try? predict(model: model, inputPB: inputPB),
           CVPixelBufferGetWidth(outPB) == tileSize * scale,
           CVPixelBufferGetHeight(outPB) == tileSize * scale,
           let outCI = opaqueTileCI(from: outPB, size: tileSize * scale) {
            let size = CGFloat(tileSize * scale)
            let half = size / 2
            let tl = averageRed(outCI, CGRect(x: 0, y: half, width: half, height: half)) ?? 0
            let tr = averageRed(outCI, CGRect(x: half, y: half, width: half, height: half)) ?? 0
            let bl = averageRed(outCI, CGRect(x: 0, y: 0, width: half, height: half)) ?? 0
            let br = averageRed(outCI, CGRect(x: half, y: 0, width: half, height: half)) ?? 0
            // 红色只存在于输入左上角；完全找不到红色说明校准无效，按不翻转处理
            if max(tl, tr, bl, br) < 0.08 {
                result = (false, false)
            } else {
                let flipX = (tr - tl) > 0.15 || (br - bl) > 0.15
                let flipY = (bl - tl) > 0.15 || (br - tr) > 0.15
                result = (flipX, flipY)
            }
        } else {
            result = (false, false)
        }
        calibration = result
        return result
    }

    /// 顶左原点直接填充四色块（alpha=255），不依赖任何坐标换算。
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
                row.advanced(by: o + 3).storeBytes(of: 255, as: UInt8.self)
            }
        }
        return pb
    }

    private func averageRed(_ ci: CIImage, _ rect: CGRect) -> CGFloat? {
        guard let filter = CIFilter(name: "CIAreaAverage") else { return nil }
        filter.setValue(ci.cropped(to: rect), forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgRect: rect), forKey: kCIInputExtentKey)
        guard let out = filter.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        self.ciContext.render(out, toBitmap: &px, rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return CGFloat(px[0]) / 255.0
    }

    private func align(_ ci: CIImage, size: Int, cal: (flipX: Bool, flipY: Bool)) -> CIImage {
        var out = ci
        let s = CGFloat(size)
        // 必须「先平移后缩放」：T * S，否则 scale 把平移量一起取负，图像整体移出画布
        if cal.flipX {
            out = out.transformed(by: CGAffineTransform(translationX: s, y: 0).scaledBy(x: -1, y: 1))
        }
        if cal.flipY {
            out = out.transformed(by: CGAffineTransform(translationX: 0, y: s).scaledBy(x: 1, y: -1))
        }
        return out.cropped(to: CGRect(x: 0, y: 0, width: s, height: s))
    }

    // MARK: - Core Image / Core ML 基础工具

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

    /// 把 CoreML 输出的 32BGRA 缓冲转成不透明 CIImage（强制 alpha=255）。
    /// 对非 BGRA 格式退回 CIImage(cvPixelBuffer:) 并铺在不透明黑底上。
    private func opaqueTileCI(from pb: CVPixelBuffer, size: Int) -> CIImage? {
        if CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let srcRow = CVPixelBufferGetBytesPerRow(pb)
            let dstRow = size * 4
            var data = Data(count: size * dstRow)
            data.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress else { return }
                for y in 0..<size {
                    let s = base.advanced(by: y * srcRow)
                    let d = dstBase.advanced(by: y * dstRow)
                    for x in 0..<size {
                        let o = x * 4
                        d.advanced(by: o + 0).copyMemory(from: s.advanced(by: o + 0), byteCount: 1)
                        d.advanced(by: o + 1).copyMemory(from: s.advanced(by: o + 1), byteCount: 1)
                        d.advanced(by: o + 2).copyMemory(from: s.advanced(by: o + 2), byteCount: 1)
                        d.advanced(by: o + 3).storeBytes(of: UInt8(255), as: UInt8.self)
                    }
                }
            }
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            guard let cg = CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: dstRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ) else { return nil }
            return CIImage(cgImage: cg)
        }
        let raw = CIImage(cvPixelBuffer: pb).cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        let bg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        return self.composite(raw, over: bg)
    }

    private func composite(_ top: CIImage, over bottom: CIImage?) -> CIImage {
        guard let bottom = bottom else { return top }
        let filter = CIFilter(name: "CISourceOverCompositing")
        filter?.setValue(top, forKey: kCIInputImageKey)
        filter?.setValue(bottom, forKey: kCIInputBackgroundImageKey)
        return filter?.outputImage ?? top
    }

    /// Core Image 等比缩放；CGImage → CIImage → CGImage 往返保证方向一致。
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

    /// 从工作图取 128×128 顶左原点输入块，越界以边缘像素延展。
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
                    dstBase.advanced(by: d + 0).copyMemory(from: srcBase.advanced(by: so + 0), byteCount: 4)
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

    /// 轻度锐化/对比度整理；不绘制任何文字或水印。
    private func postProcess(_ cg: CGImage, level: EnhanceLevel) -> UIImage {
        let input = CIImage(cgImage: cg)
        let filter = CIFilter(name: "CISharpenLuminance")
        filter?.setValue(input, forKey: kCIInputImageKey)
        filter?.setValue(level.sharpness, forKey: kCIInputSharpnessKey)
        let out = filter?.outputImage ?? input
        if let result = self.ciContext.createCGImage(out, from: input.extent) {
            return UIImage(cgImage: result, scale: 1.0, orientation: .up)
        }
        return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
    }
}
