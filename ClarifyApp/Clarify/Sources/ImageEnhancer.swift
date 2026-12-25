import CoreML
import CoreImage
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

// MARK: - 离线 Core ML 超分引擎

/// 完全在本机运行 Real-ESRGAN (realesr-general-x4v3) Core ML 模型。
/// 固定 128×128 输入、4× 输出，带上下文的无缝分块拼接。
/// 所有像素搬运统一使用「顶左原点、BGRA、逐行紧排」字节缓冲，
/// 不混用 Quartz 底左坐标与 CGImage 顶左坐标，杜绝分块上下翻转/错位。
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

    /// 顶左原点、BGRA（内存序 B,G,R,A）、rowBytes = width * 4
    private struct RawImage {
        let data: Data
        let width: Int
        let height: Int
        let rowBytes: Int
    }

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
                guard self.model != nil else { throw EnhanceError.modelMissing }
                let normalized = self.normalizeOrientation(image)
                guard let source = normalized.cgImage else { throw EnhanceError.invalidImage }

                DispatchQueue.main.async { progress(0.04, "正在加载离线超分模型…") }

                let srcW = source.width
                let srcH = source.height
                let downscale = min(1.0, Double(self.maxOutputSide) / (Double(max(srcW, srcH)) * Double(self.scale)))
                let workW = max(1, Int(round(Double(srcW) * downscale)))
                let workH = max(1, Int(round(Double(srcH) * downscale)))
                let outW = workW * self.scale
                let outH = workH * self.scale

                guard let workCG = self.scaled(source, width: workW, height: workH),
                      let workRaw = self.rawBGRA(from: workCG) else {
                    throw EnhanceError.invalidImage
                }

                var outData = Data(count: outW * outH * 4)
                let stride = self.tileSize - 2 * self.overlap
                let xs = self.tileStarts(total: workW, stride: stride)
                let ys = self.tileStarts(total: workH, stride: stride)
                let total = xs.count * ys.count
                var done = 0
                let pad = self.overlap * self.scale

                try outData.withUnsafeMutableBytes { outBuf in
                    guard let dstBase = outBuf.baseAddress else { throw EnhanceError.invalidImage }
                    for y in ys {
                        for x in xs {
                            guard let inputPB = self.makeTileBuffer(
                                from: workRaw, x: x - self.overlap, y: y - self.overlap
                            ) else { throw EnhanceError.invalidImage }

                            let prediction: MLFeatureProvider
                            do {
                                let input = try MLDictionaryFeatureProvider(dictionary: [
                                    "inputImage": MLFeatureValue(pixelBuffer: inputPB)
                                ])
                                prediction = try self.model!.prediction(from: input)
                            } catch {
                                throw EnhanceError.inferenceFailed(error.localizedDescription)
                            }
                            guard let outPB = prediction.featureValue(for: "outputImage")?.imageBufferValue else {
                                throw EnhanceError.inferenceFailed("模型未返回图像结果")
                            }
                            let expected = self.tileSize * self.scale
                            guard CVPixelBufferGetWidth(outPB) == expected,
                                  CVPixelBufferGetHeight(outPB) == expected else {
                                throw EnhanceError.inferenceFailed("模型输出尺寸异常")
                            }
                            let ci = CIImage(cvPixelBuffer: outPB)
                            guard let tileCG = self.ciContext.createCGImage(ci, from: ci.extent),
                                  let tileRaw = self.rawBGRA(from: tileCG) else {
                                throw EnhanceError.inferenceFailed("无法读取分块结果")
                            }

                            let validW = min(stride, workW - x)
                            let validH = min(stride, workH - y)
                            let copyW = validW * self.scale
                            let copyH = validH * self.scale
                            guard pad + copyW <= tileRaw.width && pad + copyH <= tileRaw.height else {
                                throw EnhanceError.inferenceFailed("分块边界无效")
                            }

                            // 顶左坐标系逐行拷贝：从 tile 的 (pad,pad) 到输出画布的 (x*scale, y*scale)
                            try tileRaw.data.withUnsafeBytes { srcBuf in
                                guard let srcBase = srcBuf.baseAddress else { throw EnhanceError.invalidImage }
                                for r in 0..<copyH {
                                    let sr = (pad + r) * tileRaw.rowBytes + pad * 4
                                    let dr = ((y * self.scale + r) * outW + x * self.scale) * 4
                                    dstBase.advanced(by: dr).copyMemory(
                                        from: srcBase.advanced(by: sr), byteCount: copyW * 4
                                    )
                                }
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

    /// 按 EXIF 方向把照片烘焙为朝上的位图，避免分块后出现旋转/镜像。
    private func normalizeOrientation(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up { return image }
        let rect = CGRect(origin: .zero, size: image.size)
        UIGraphicsBeginImageContextWithOptions(image.size, false, image.scale)
        image.draw(in: rect)
        let out = UIGraphicsGetImageFromCurrentImageContext() ?? image
        UIGraphicsEndImageContext()
        return out
    }

    // MARK: - 统一顶左坐标系的像素工具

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

    /// 从任意朝上的 CGImage 提取顶左原点 BGRA 原始字节。
    /// Quartz 位图上下文默认底左原点，绘制 CGImage 时需先翻转 CTM，
    /// 这样得到的数据第 0 行正好对应图像顶行。
    private func rawBGRA(from cg: CGImage) -> RawImage? {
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
        return RawImage(data: Data(bytes: buf, count: h * rowBytes),
                        width: w, height: h, rowBytes: rowBytes)
    }

    /// 从顶左原点 BGRA 数据直接构造朝上的 CGImage（不经任何 CGContext 绘制）。
    private func cgImage(from data: Data, width: Int, height: Int) -> CGImage? {
        let rowBytes = width * 4
        guard data.count == height * rowBytes,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    // MARK: 分块几何

    private func tileStarts(total: Int, stride: Int) -> [Int] {
        var result: [Int] = []
        var pos = 0
        while pos < total {
            result.append(pos)
            pos += stride
        }
        return result
    }

    /// 从工作图中取固定 tileSize 的方块（顶左坐标），越界以边缘像素延展。
    private func makeTileBuffer(from src: RawImage, x: Int, y: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, tileSize, tileSize, kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess, let pb = buffer else { return nil }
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

    /// 轻度锐化/对比度整理；不绘制任何文字或水印。
    private func postProcess(_ cg: CGImage, level: EnhanceLevel) -> UIImage {
        let input = CIImage(cgImage: cg)
        let filter = CIFilter(name: "CISharpenLuminance")
        filter?.setValue(input, forKey: kCIInputImageKey)
        filter?.setValue(level.sharpness, forKey: kCIInputSharpnessKey)
        let out = filter?.outputImage ?? input
        if let result = ciContext.createCGImage(out, from: input.extent) {
            return UIImage(cgImage: result, scale: 1.0, orientation: .up)
        }
        return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
    }
}
