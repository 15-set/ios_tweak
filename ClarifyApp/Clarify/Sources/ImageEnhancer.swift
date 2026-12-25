import CoreImage
import Foundation
import UIKit

// MARK: - 增强配置

enum EnhanceError: LocalizedError {
    case invalidImage
    case processingFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "无法读取这张照片，请换一张重试。"
        case .processingFailed(let s): return "增强失败：\(s)"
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
        case .natural: return "轻度提清晰，几乎不改原貌"
        case .standard: return "清晰自然，保留原图色彩与曝光"
        case .strong: return "细节更利落，不重绘画面"
        }
    }
    /// 细腻锐度（亮度通道，输出半径 1.8px）：发丝、蕾丝、边缘轮廓
    var fineSharpness: Float {
        switch self {
        case .natural: return 0.35
        case .standard: return 0.60
        case .strong: return 0.90
        }
    }
    /// 皮肤/材质纹理（亮度通道，输出半径 4.0px）：毛孔、织物、颗粒微起伏
    var textureSharpness: Float {
        switch self {
        case .natural: return 0.28
        case .standard: return 0.48
        case .strong: return 0.72
        }
    }
    /// 立体层次（亮度通道，输出半径 9.0px）：局部对比通透感，不改全局曝光
    var structureSharpness: Float {
        switch self {
        case .natural: return 0.10
        case .standard: return 0.18
        case .strong: return 0.28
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

// MARK: - 原生保真清晰引擎

/// 1.0.9：停用 GAN 超分输出（Real-ESRGAN 会重画纹理、抬亮画面，产生油画/塑料感）。
/// 完全以原图像素为准：3× Lanczos 等比放大 + 亮度通道三级多尺度 USM（细边缘 / 皮肤纹理 / 立体层次），
/// 把原图真实存在的微对比充分提出来，不改色相、不改曝光、不生成不存在的细节，无水印。
final class ImageEnhancer {
    static let shared = ImageEnhancer()

    private let maxOutputSide = 5120
    private let maxUpscale = 3.0
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: CGColorSpaceCreateDeviceRGB()
    ])
    private let queue = DispatchQueue(label: "com.king.clarify.enhancer", qos: .userInitiated)

    private init() {}

    func warmUp(completion: (() -> Void)? = nil) {
        DispatchQueue.main.async { completion?() }
    }

    /// 在后台串行队列处理，进度与回调始终位于主队列。
    func enhance(
        _ image: UIImage,
        level: EnhanceLevel,
        progress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<UIImage, Error>) -> Void
    ) {
        queue.async {
            do {
                DispatchQueue.main.async { progress(0.10, "正在以原图为准提清晰…") }
                let normalized = self.normalizeOrientation(image)
                guard let source = normalized.cgImage else { throw EnhanceError.invalidImage }

                let fit = min(self.maxUpscale,
                              Double(self.maxOutputSide) / Double(max(source.width, source.height)))
                let factor = max(1.0, fit)
                let outW = max(1, Int(round(Double(source.width) * factor)))
                let outH = max(1, Int(round(Double(source.height) * factor)))

                guard let result = self.clarityPass(source, width: outW, height: outH, level: level) else {
                    throw EnhanceError.processingFailed("图像渲染失败")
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

    /// 亮度通道三级多尺度清晰增强；色彩与全局曝光保持原图。
    private func clarityPass(_ cg: CGImage, width: Int, height: Int, level: EnhanceLevel) -> UIImage? {
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        var ci = CIImage(cgImage: cg)

        let factor = CGFloat(width) / CGFloat(cg.width)
        if abs(factor - 1.0) > 0.001 {
            let scaler = CIFilter(name: "CILanczosScaleTransform")
            scaler?.setValue(ci, forKey: kCIInputImageKey)
            scaler?.setValue(factor, forKey: kCIInputScaleKey)
            scaler?.setValue(1.0, forKey: kCIInputAspectRatioKey)
            ci = (scaler?.outputImage ?? ci).cropped(to: extent)
        }

        let passes: [(Float, Float)] = [
            (1.8, level.fineSharpness),
            (4.0, level.textureSharpness),
            (9.0, level.structureSharpness)
        ]
        for (radius, sharpness) in passes {
            let filter = CIFilter(name: "CISharpenLuminance")
            filter?.setValue(ci, forKey: kCIInputImageKey)
            filter?.setValue(radius, forKey: kCIInputRadiusKey)
            filter?.setValue(sharpness, forKey: kCIInputSharpnessKey)
            if let out = filter?.outputImage { ci = out }
        }

        guard let rendered = ciContext.createCGImage(ci, from: extent) else { return nil }
        return UIImage(cgImage: rendered, scale: 1.0, orientation: .up)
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
}
