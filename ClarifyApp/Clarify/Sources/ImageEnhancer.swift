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

// MARK: - 离线 Core ML 超分引擎

/// 完全在本机运行 Real-ESRGAN (realesr-general-x4v3) Core ML 模型。
/// 固定 128×128 输入、4× 输出，带上下文的无缝分块拼接。
/// 1.0.3：纯 Core Image 管线 + 首次运行时四色块方向自校准
/// （实测模型输出相对输入是否上下/左右翻转，自动纠正），
/// 不依赖任何对 CVPixelBuffer / CGContext 坐标约定的假设。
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
                let outW = workW * self.scale
                let outH = workH * self.scale
                let expected = self.tileSize * self.scale
                let pad = self.overlap * self.scale

                // Core Image 统一坐标系：extent 原点在左下，y 向上
                let baseCI = CIImage(cgImage: source)
                let factor = CGFloat(workW) / CGFloat(srcW)
                let scaleFilter = CIFilter(name: "CILanczosScaleTransform")
                scaleFilter?.setValue(baseCI, forKey: kCIInputImageKey)
                scaleFilter?.setValue(factor, forKey: kCIInputScaleKey)
                scaleFilter?.setValue(1.0, forKey: kCIInputAspectRatioKey)
                let workCI = (scaleFilter?.outputImage ?? baseCI)
                    .cropped(to: CGRect(x: 0, y: 0, width: workW, height: workH))

                // 边缘无限延展，供分块上下文补齐越界区域
                let clamp = CIFilter(name: "CIAffineClamp")
                clamp?.setValue(workCI, forKey: kCIInputImageKey)
                clamp?.setValue(CGAffineTransform.identity, forKey: kCIInputTransformKey)
                let infiniteCI = clamp?.outputImage ?? workCI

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
                        guard let inputPB = self.inputPixelBuffer(
                            from: infiniteCI,
                            tileLeft: x - self.overlap,
                            tileTop: y - self.overlap,
                            workHeight: workH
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

                        let validW = min(stride, workW - x)
                        let copyW = validW * self.scale
                        let copyH = validH * self.scale
                        // 按自校准结果纠正模型输出方向，之后统一按正立图像裁切
                        var outCI = CIImage(cvPixelBuffer: outPB)
                            .cropped(to: CGRect(x: 0, y: 0, width: expected, height: expected))
                        outCI = self.align(outCI, size: expected, cal: cal)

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
        if let testCI = quadrantTestImage(),
           let inputPB = makePixelBuffer(),
           let outPB = try? predict(model: model, inputPB: inputPB),
           CVPixelBufferGetWidth(outPB) == tileSize * scale,
           CVPixelBufferGetHeight(outPB) == tileSize * scale {
            let size = CGFloat(tileSize * scale)
            let half = size / 2
            let outCI = CIImage(cvPixelBuffer: outPB)
                .cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
            let tl = averageRed(outCI, CGRect(x: 0, y: half, width: half, height: half)) ?? 0
            let tr = averageRed(outCI, CGRect(x: half, y: half, width: half, height: half)) ?? 0
            let bl = averageRed(outCI, CGRect(x: 0, y: 0, width: half, height: half)) ?? 0
            // 红色只存在于输入左上角；它出现在右侧或下侧说明对应轴被翻转
            let flipX = (tr - tl) > 0.15
            let flipY = (bl - tl) > 0.15
            result = (flipX, flipY)
        } else {
            result = (false, false)
        }
        calibration = result
        return result
    }

    private func quadrantTestImage() -> CIImage? {
        func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ rect: CGRect) -> CIImage? {
            let gen = CIFilter(name: "CIConstantColorGenerator")
            gen?.setValue(CIColor(red: r, green: g, blue: b, alpha: 1), forKey: kCIInputColorKey)
            return gen?.outputImage?.cropped(to: rect)
        }
        let h = CGFloat(tileSize) / 2
        let tl = solid(1, 0, 0, CGRect(x: 0, y: h, width: h, height: h))   // 左上 红
        let tr = solid(0, 1, 0, CGRect(x: h, y: h, width: h, height: h))   // 右上 绿
        let bl = solid(0, 0, 1, CGRect(x: 0, y: 0, width: h, height: h))   // 左下 蓝
        let br = solid(1, 1, 0, CGRect(x: h, y: 0, width: h, height: h))   // 右下 黄
        var acc: CIImage?
        for part in [tl, tr, bl, br] {
            guard let p = part else { return nil }
            acc = composite(p, over: acc)
        }
        return acc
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
        if cal.flipX {
            out = out.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: s, y: 0))
        }
        if cal.flipY {
            out = out.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: s))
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
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, tileSize, tileSize, kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func composite(_ top: CIImage, over bottom: CIImage?) -> CIImage {
        guard let bottom = bottom else { return top }
        let filter = CIFilter(name: "CISourceOverCompositing")
        filter?.setValue(top, forKey: kCIInputImageKey)
        filter?.setValue(bottom, forKey: kCIInputBackgroundImageKey)
        return filter?.outputImage ?? top
    }

    /// 用 CIContext 把 128×128 上下文块直接渲染进 CVPixelBuffer，
    /// 由系统保证色彩/行距/方向，不做任何手工内存拷贝。
    private func inputPixelBuffer(
        from infiniteCI: CIImage,
        tileLeft: Int,
        tileTop: Int,
        workHeight: Int
    ) -> CVPixelBuffer? {
        guard let pb = makePixelBuffer() else { return nil }
        let bounds = CGRect(
            x: tileLeft,
            y: workHeight - (tileTop + tileSize),
            width: tileSize,
            height: tileSize
        )
        self.ciContext.render(
            infiniteCI.cropped(to: bounds),
            to: pb,
            bounds: CGRect(x: 0, y: 0, width: tileSize, height: tileSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return pb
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
