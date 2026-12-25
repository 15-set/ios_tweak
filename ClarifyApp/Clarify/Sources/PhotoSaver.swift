import Photos
import UIKit

/// 将增强结果以无水印原图写入系统相册。
enum PhotoSaver {
    enum SaveError: LocalizedError {
        case denied
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .denied: return "未获得相册写入权限，请在「设置 → 照片」中允许「添加照片」。"
            case .failed(let s): return "保存失败：\(s)"
            }
        }
    }

    static func save(_ image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            performSave(image, completion: completion)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                DispatchQueue.main.async {
                    if status == .authorized || status == .limited {
                        self.performSave(image, completion: completion)
                    } else {
                        completion(.failure(SaveError.denied))
                    }
                }
            }
        default:
            completion(.failure(SaveError.denied))
        }
    }

    private static func performSave(_ image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { success, error in
            DispatchQueue.main.async {
                if success {
                    completion(.success(()))
                } else {
                    completion(.failure(SaveError.failed(error?.localizedDescription ?? "未知错误")))
                }
            }
        }
    }
}
