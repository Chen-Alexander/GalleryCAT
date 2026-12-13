// Library.swift
// 职责：封装 PhotoKit —— 枚举媒体、读取元数据、下载原图到临时文件、把收到的文件写回系统相册。
//        所有耗时方法都是同步阻塞的，必须从后台队列调用（索引流水线 / 发送队列 / 接收队列）。

import Foundation
import Photos
import UniformTypeIdentifiers

enum LibraryError: Error, CustomStringConvertible {
    case permissionDenied
    case assetNotFound(String)
    case resourceMissing(String)
    case stagingFailed(String)
    case stagingTimeout
    case saveFailed(String)

    var description: String {
        switch self {
        case .permissionDenied:
            return "没有照片库权限"
        case .assetNotFound(let assetId):
            return "本机已找不到该照片：\(assetId)"
        case .resourceMissing(let assetId):
            return "该照片没有可读取的原始资源：\(assetId)"
        case .stagingFailed(let message):
            return "读取原图失败：\(message)"
        case .stagingTimeout:
            return "从 iCloud 下载原图超时"
        case .saveFailed(let message):
            return "写入系统相册失败：\(message)"
        }
    }
}

struct AssetMetadata {
    let assetId: String
    let filename: String
    let uniformTypeIdentifier: String
    let mimeType: String
    let size: Int64
    let capturedMs: Int64
    let mtimeSeconds: Int64
    let isVideo: Bool

    func withSize(_ newSize: Int64) -> AssetMetadata {
        return AssetMetadata(
            assetId: assetId,
            filename: filename,
            uniformTypeIdentifier: uniformTypeIdentifier,
            mimeType: mimeType,
            size: newSize,
            capturedMs: capturedMs,
            mtimeSeconds: mtimeSeconds,
            isVideo: isVideo
        )
    }
}

final class Library {
    static let shared = Library()

    private init() {}

    // MARK: - 权限

    func authorizationStatus() -> PHAuthorizationStatus {
        return PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestAuthorization(_ completion: @escaping (PHAuthorizationStatus) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            completion(status)
        }
    }

    // MARK: - 枚举

    func fetchAllMetadata() -> [AssetMetadata] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        var items: [AssetMetadata] = []
        items.reserveCapacity(result.count)
        result.enumerateObjects { (asset, _, _) in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            if let metadata = Library.metadata(for: asset) {
                items.append(metadata)
            }
        }
        return items
    }

    func metadata(forAssetId assetId: String) -> AssetMetadata? {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = result.firstObject else { return nil }
        return Library.metadata(for: asset)
    }

    func existingLocalIdentifiers(_ identifiers: [String]) -> Set<String> {
        if identifiers.isEmpty { return [] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var existing: Set<String> = []
        existing.reserveCapacity(result.count)
        result.enumerateObjects { (asset, _, _) in
            existing.insert(asset.localIdentifier)
        }
        return existing
    }

    // MARK: - 读取原图（支持 iCloud 下载 + 进度）

    /// 把某个 PHAsset 的原始资源下载/复制到 destination。
    /// - Parameter onProgress: 0.0 ... 1.0 的下载进度（iCloud 资源才有意义）。
    /// - Returns: 实际字节数以文件系统为准的元数据。
    func stage(assetId: String, to destination: URL, onProgress: ((Double) -> Void)? = nil) throws -> AssetMetadata {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = assets.firstObject else {
            throw LibraryError.assetNotFound(assetId)
        }
        guard var metadata = Library.metadata(for: asset) else {
            throw LibraryError.resourceMissing(assetId)
        }
        guard let resource = Library.bestResource(for: asset) else {
            throw LibraryError.resourceMissing(assetId)
        }

        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        }
        if fileManager.fileExists(atPath: destination.path) {
            try? fileManager.removeItem(at: destination)
        }
        guard fileManager.createFile(atPath: destination.path, contents: nil, attributes: nil) else {
            throw LibraryError.stagingFailed("无法创建临时文件 \(destination.path)")
        }
        guard let handle = FileHandle(forWritingAtPath: destination.path) else {
            throw LibraryError.stagingFailed("无法打开临时文件 \(destination.path)")
        }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        if let onProgress = onProgress {
            options.progressHandler = { progress in
                onProgress(progress)
            }
        }

        let lock = NSLock()
        var writeError: String?
        var requestError: String?
        let semaphore = DispatchSemaphore(value: 0)

        let requestId = PHAssetResourceManager.default().requestData(
            for: resource,
            options: options,
            dataReceivedHandler: { data in
                lock.lock()
                defer { lock.unlock() }
                if writeError != nil { return }
                do {
                    try handle.write(contentsOf: data)
                } catch {
                    writeError = error.localizedDescription
                }
            },
            completionHandler: { error in
                if let error = error {
                    requestError = error.localizedDescription
                }
                semaphore.signal()
            }
        )

        let waitResult = semaphore.wait(timeout: .now() + 1800)
        if waitResult == .timedOut {
            PHAssetResourceManager.default().cancelDataRequest(requestId)
            try? handle.close()
            try? fileManager.removeItem(at: destination)
            throw LibraryError.stagingTimeout
        }

        try? handle.close()

        lock.lock()
        let capturedWriteError = writeError
        lock.unlock()

        if let message = capturedWriteError {
            try? fileManager.removeItem(at: destination)
            throw LibraryError.stagingFailed(message)
        }
        if let message = requestError {
            try? fileManager.removeItem(at: destination)
            throw LibraryError.stagingFailed(message)
        }

        let attributes = try? fileManager.attributesOfItem(atPath: destination.path)
        if let number = attributes?[.size] as? NSNumber {
            metadata = metadata.withSize(number.int64Value)
        }
        return metadata
    }

    // MARK: - 写回系统相册

    /// 用 PHAssetCreationRequest 把 .part 文件写成相册资源，保留原始文件名、类型与拍摄时间。
    /// - Returns: 新建 PHAsset 的 localIdentifier（可能为空字符串）。
    ///
    /// 注意：接收端手里的文件是 `<id>.part`（没有扩展名）。Photos 在 addResource 时会参考
    /// 文件扩展名，因此这里先做一个**带正确扩展名的硬链接**（跨卷时退化为复制），
    /// 交给 Photos 的是 `import_xxx.jpg` 这种正常文件，避免真机上被拒。
    func saveToPhotoLibrary(fileURL: URL, filename: String, mimeType: String, capturedMs: Int64) throws -> String {
        let addStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if addStatus == .denied || addStatus == .restricted {
            throw LibraryError.permissionDenied
        }
        let isVideo = Proto.isVideoMime(mimeType)
        let creationOptions = PHAssetResourceCreationOptions()
        creationOptions.originalFilename = filename
        creationOptions.shouldMoveFile = false
        if let identifier = Library.uniformTypeIdentifier(forMime: mimeType) {
            creationOptions.uniformTypeIdentifier = identifier
        }

        let fileManager = FileManager.default
        let ext = Proto.fileExtension(forMime: mimeType)
        let stagedURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("import_\(UUID().uuidString).\(ext)")
        try? fileManager.removeItem(at: stagedURL)
        do {
            try fileManager.linkItem(at: fileURL, to: stagedURL)
        } catch {
            do {
                try fileManager.copyItem(at: fileURL, to: stagedURL)
            } catch {
                throw LibraryError.saveFailed("无法准备待入库文件：\(error.localizedDescription)")
            }
        }
        defer {
            try? fileManager.removeItem(at: stagedURL)
        }

        var createdIdentifier: String?
        var saveError: String?
        let semaphore = DispatchSemaphore(value: 0)

        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: isVideo ? .video : .photo, fileURL: stagedURL, options: creationOptions)
            if capturedMs > 0 {
                request.creationDate = Date(timeIntervalSince1970: Double(capturedMs) / 1000.0)
            }
            createdIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { success, error in
            if !success {
                saveError = error?.localizedDescription ?? "未知错误"
            }
            semaphore.signal()
        })

        if semaphore.wait(timeout: .now() + 120) == .timedOut {
            throw LibraryError.saveFailed("写入相册超时")
        }
        if let message = saveError {
            throw LibraryError.saveFailed(message)
        }
        return createdIdentifier ?? ""
    }

    // MARK: - 元数据辅助

    private static func metadata(for asset: PHAsset) -> AssetMetadata? {
        guard let resource = bestResource(for: asset) else { return nil }
        let filename = normalizedFilename(resource: resource, asset: asset)
        let uti = resource.uniformTypeIdentifier
        let mime = mimeType(uti: uti, filename: filename)
        let created = asset.creationDate ?? Date(timeIntervalSince1970: 0)
        let modified = asset.modificationDate ?? asset.creationDate ?? Date(timeIntervalSince1970: 0)
        return AssetMetadata(
            assetId: asset.localIdentifier,
            filename: filename,
            uniformTypeIdentifier: uti,
            mimeType: mime,
            size: Int64(resource.fileSize),
            capturedMs: Int64((created.timeIntervalSince1970 * 1000.0).rounded()),
            mtimeSeconds: Int64(modified.timeIntervalSince1970),
            isVideo: asset.mediaType == .video
        )
    }

    private static func normalizedFilename(resource: PHAssetResource, asset: PHAsset) -> String {
        let raw = resource.originalFilename
        if !raw.isEmpty {
            return Proto.sanitizeFileName(raw)
        }
        let extensionName = Proto.fileExtension(forMime: mimeType(uti: resource.uniformTypeIdentifier, filename: raw))
        let stamp = Int64(Date().timeIntervalSince1970)
        return "IMG_\(stamp).\(extensionName)"
    }

    private static func bestResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        if resources.isEmpty { return nil }
        var preferred: [PHAssetResourceType] = []
        switch asset.mediaType {
        case .video:
            preferred = [.video, .fullSizeVideo]
        case .image:
            preferred = [.photo, .fullSizePhoto]
        default:
            preferred = []
        }
        for type in preferred {
            if let match = resources.first(where: { $0.type == type }) {
                return match
            }
        }
        return resources.first
    }

    static func mimeType(uti: String, filename: String) -> String {
        switch uti {
        case "public.jpeg":
            return "image/jpeg"
        case "public.heic", "public.heif":
            return "image/heic"
        case "public.png":
            return "image/png"
        case "public.tiff":
            return "image/tiff"
        case "com.compuserve.gif":
            return "image/gif"
        case "org.webmproject.webp":
            return "image/webp"
        case "public.mpeg-4":
            return "video/mp4"
        case "com.apple.quicktime-movie":
            return "video/quicktime"
        case "public.3gpp":
            return "video/3gpp"
        default:
            break
        }
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    static func uniformTypeIdentifier(forMime mime: String) -> String? {
        if let type = UTType(mimeType: mime) {
            return type.identifier
        }
        let ext = Proto.fileExtension(forMime: mime)
        if let type = UTType(filenameExtension: ext) {
            return type.identifier
        }
        return nil
    }
}
