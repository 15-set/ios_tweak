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
/// 固定 128×128 输入、4× 输出，采用带上下文的无缝分块拼接，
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

                guard let workCG = self.resized(source, width: workW, height: workH),
                      let outCtx = CGContext(
                          data: nil,
                          width: outW,
                          height: outH,
                          bitsPerComponent: 8,
                          bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                      ) else { throw EnhanceError.invalidImage }

                let stride = self.tileSize - 2 * self.overlap
                let xs = self.tileStarts(total: workW, stride: stride)
                let ys = self.tileStarts(total: workH, stride: stride)
                let total = xs.count * ys.count
                var done = 0

                for y in ys {
                    for x in xs {
                        guard let inputPB = self.makeTileBuffer(from: workCG, x: x - self.overlap, y: y - self.overlap) else {
                            throw EnhanceError.invalidImage
                        }
                        let prediction: MLFeatureProvider
                        do {
                            let input = try MLDictionaryFeatureProvider(dictionary: [
                                "inputImage": MLFeatureValue(pixelBuffer: inputPB)
                            ])
                            prediction = try model.prediction(from: input)
                        } catch {
                            throw EnhanceError.inferenceFailed(error.localizedDescription)
                        }
                        guard let outPB = prediction.featureValue(for: "outputImage")?.imageBufferValue else {
                            throw EnhanceError.inferenceFailed("模型未返回图像结果")
                        }
                        let ci = CIImage(cvPixelBuffer: outPB)
                        guard let tileCG = self.ciContext.createCGImage(ci, from: ci.extent) else {
                            throw EnhanceError.inferenceFailed("无法读取分块结果")
                        }
                        let validW = min(stride, workW - x)
                        let validH = min(stride, workH - y)
                        let pad = self.overlap * self.scale
                        let cropRect = CGRect(
                            x: pad, y: pad,
                            width: validW * self.scale, height: validH * self.scale
                        )
                        guard let cropped = tileCG.cropping(to: cropRect) else {
                            throw EnhanceError.inferenceFailed("分块边界无效")
                        }
                        outCtx.draw(cropped, in: CGRect(
                            x: x * self.scale, y: y * self.scale,
                            width: validW * self.scale, height: validH * self.scale
                        ))

                        done += 1
                        let ratio = 0.08 + 0.84 * Double(done) / Double(max(1, total))
                        DispatchQueue.main.async {
                            progress(ratio, "AI 分块增强中 · \(done)/\(total)")
                        }
                    }
                }

                guard let stitched = outCtx.makeImage() else { throw EnhanceError.invalidImage }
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

    private func resized(_ cg: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = CGInterpolationQuality.high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// 从工作图中取固定 tileSize 的方块；越界区域以边缘像素延展，避免边界黑边。
    private func makeTileBuffer(from cg: CGImage, x: Int, y: Int) -> CVPixelBuffer? {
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
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb),
            width: tileSize, height: tileSize,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let sx0 = max(0, x), sy0 = max(0, y)
        let sx1 = min(cg.width, x + tileSize), sy1 = min(cg.height, y + tileSize)
        if sx1 > sx0 && sy1 > sy0,
           let part = cg.cropping(to: CGRect(x: sx0, y: sy0, width: sx1 - sx0, height: sy1 - sy0)) {
            ctx.draw(part, in: CGRect(x: sx0 - x, y: sy0 - y, width: sx1 - sx0, height: sy1 - sy0))
        }
        // 边缘延展（左右上下与四角）
        if x < 0, let edge = cg.cropping(to: CGRect(x: 0, y: sy0, width: 1, height: max(1, sy1 - sy0))) {
            ctx.draw(edge, in: CGRect(x: 0, y: sy0 - y, width: -x, height: max(1, sy1 - sy0)))
        }
        if x + tileSize > cg.width,
           let edge = cg.cropping(to: CGRect(x: cg.width - 1, y: sy0, width: 1, height: max(1, sy1 - sy0))) {
            ctx.draw(edge, in: CGRect(x: cg.width - x, y: sy0 - y, width: x + tileSize - cg.width, height: max(1, sy1 - sy0)))
        }
        if y < 0, let edge = cg.cropping(to: CGRect(x: sx0, y: 0, width: max(1, sx1 - sx0), height: 1)) {
            ctx.draw(edge, in: CGRect(x: sx0 - x, y: 0, width: max(1, sx1 - sx0), height: -y))
        }
        if y + tileSize > cg.height,
           let edge = cg.cropping(to: CGRect(x: sx0, y: cg.height - 1, width: max(1, sx1 - sx0), height: 1)) {
            ctx.draw(edge, in: CGRect(x: sx0 - x, y: cg.height - y, width: max(1, sx1 - sx0), height: y + tileSize - cg.height))
        }
        return pb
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
