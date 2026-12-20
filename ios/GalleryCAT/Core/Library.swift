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
    /// 该条在配对中的角色：普通文件 `.none`；Live Photo 的静态主图 `.main`；配对视频 `.companion`。
    let pairRole: PairRole
    /// 配对组标识（同一个 Live Photo 的两条相同）；普通文件为空串。
    let pairGroup: String

    func withSize(_ newSize: Int64) -> AssetMetadata {
        return AssetMetadata(
            assetId: assetId,
            filename: filename,
            uniformTypeIdentifier: uniformTypeIdentifier,
            mimeType: mimeType,
            size: newSize,
            capturedMs: capturedMs,
            mtimeSeconds: mtimeSeconds,
            isVideo: isVideo,
            pairRole: pairRole,
            pairGroup: pairGroup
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
            guard let primary = Library.metadata(for: asset) else { return }
            items.append(primary)
            // Live Photo 的配对视频不是独立 PHAsset，但必须作为独立条目参与发送，
            // 对端才能重建成真正的 Live Photo（Android 端至少能把视频存下来）。
            if let companion = Library.pairedVideoMetadata(for: asset) {
                items.append(companion)
            }
        }
        return items
    }

    func metadata(forAssetId assetId: String) -> AssetMetadata? {
        let key = Library.decodeAssetKey(assetId)
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [key.localIdentifier], options: nil)
        guard let asset = result.firstObject else { return nil }
        if key.isPairedVideo {
            return Library.pairedVideoMetadata(for: asset)
        }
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

    // MARK: - 配对资源（Live Photo）

    /// 配对视频不是独立的 PHAsset，但发送流水线以 "assetId" 作为 outgoing 表主键，
    /// 因此给它一个稳定的合成主键：`<localIdentifier>#pairedVideo`。
    static let pairedVideoSuffix: String = "#pairedVideo"

    /// 合成主键的拆解结果。
    struct AssetKey {
        let localIdentifier: String
        let isPairedVideo: Bool
    }

    /// 合成主键 ⇄ (PHAsset.localIdentifier, 是否配对视频) 的**唯一**解码入口。
    /// 所有需要区分主资源 / 配对视频的地方都必须走这个函数，避免后缀判断散落各处。
    static func decodeAssetKey(_ raw: String) -> AssetKey {
        if raw.hasSuffix(pairedVideoSuffix) {
            let base = String(raw.dropLast(pairedVideoSuffix.count))
            if !base.isEmpty {
                return AssetKey(localIdentifier: base, isPairedVideo: true)
            }
        }
        return AssetKey(localIdentifier: raw, isPairedVideo: false)
    }

    static func pairedVideoAssetId(for localIdentifier: String) -> String {
        return localIdentifier + pairedVideoSuffix
    }

    // MARK: - 读取原图（支持 iCloud 下载 + 进度）

    /// 把某个 PHAsset 的原始资源下载/复制到 destination。
    /// 合成主键（`<id>#pairedVideo`）会解析成同一 PHAsset 的 `.pairedVideo` 资源。
    /// - Parameter onProgress: 0.0 ... 1.0 的下载进度（iCloud 资源才有意义）。
    /// - Returns: 实际字节数以文件系统为准的元数据。
    /// - Parameter allowNetwork: false 时只读本机已有的原图；若该资源仅存在于 iCloud，会立即失败（不下载）。
    /// - Parameter timeout: 等待 requestData 完成的秒数；本地探测阶段用较短超时，避免个别资源卡死整批。
    func stage(assetId: String, to destination: URL, onProgress: ((Double) -> Void)? = nil, allowNetwork: Bool = true, timeout: TimeInterval = 1800) throws -> AssetMetadata {
        let key = Library.decodeAssetKey(assetId)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [key.localIdentifier], options: nil)
        guard let asset = assets.firstObject else {
            throw LibraryError.assetNotFound(assetId)
        }
        let resource: PHAssetResource
        let baseMetadata: AssetMetadata
        if key.isPairedVideo {
            guard let companion = Library.pairedVideoMetadata(for: asset, assetId: assetId),
                  let pairedVideo = Library.pairedVideoResource(for: asset) else {
                throw LibraryError.resourceMissing(assetId)
            }
            baseMetadata = companion
            resource = pairedVideo
        } else {
            guard let primary = Library.metadata(for: asset),
                  let best = Library.bestResource(for: asset) else {
                throw LibraryError.resourceMissing(assetId)
            }
            baseMetadata = primary
            resource = best
        }
        var metadata = baseMetadata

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
        options.isNetworkAccessAllowed = allowNetwork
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

        let waitResult = semaphore.wait(timeout: .now() + timeout)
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

    /// 把「静态照片 + 配对视频」合成一个真正的 Live Photo。
    /// - Returns: 新建 PHAsset 的 localIdentifier（拿不到时为空字符串，调用方不应再创建第二份）。
    ///
    /// 与 saveToPhotoLibrary 一样，先把两个文件做成**带正确扩展名**的硬链接（跨卷退化为复制），
    /// Photos 会参考扩展名决定能否作为 photo / pairedVideo 导入。原始文件名通过
    /// `PHAssetResourceCreationOptions.originalFilename` 保留（取自暂存文件名）。
    func saveLivePhoto(stillURL: URL, videoURL: URL, capturedMs: Int64) throws -> String {
        let addStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if addStatus == .denied || addStatus == .restricted {
            throw LibraryError.permissionDenied
        }
        let fileManager = FileManager.default
        let stillMime = Library.mimeType(filename: stillURL.lastPathComponent, fallback: "image/jpeg")
        let videoMime = Library.mimeType(filename: videoURL.lastPathComponent, fallback: "video/quicktime")

        let stillImport = try prepareImportCopy(of: stillURL, mimeType: stillMime, fallbackExtension: "jpg")
        defer {
            try? fileManager.removeItem(at: stillImport)
        }
        let videoImport = try prepareImportCopy(of: videoURL, mimeType: videoMime, fallbackExtension: "mov")
        defer {
            try? fileManager.removeItem(at: videoImport)
        }

        let photoOptions = PHAssetResourceCreationOptions()
        photoOptions.originalFilename = Proto.sanitizeFileName(stillURL.lastPathComponent)
        photoOptions.shouldMoveFile = false
        if let identifier = Library.uniformTypeIdentifier(forMime: stillMime) {
            photoOptions.uniformTypeIdentifier = identifier
        }

        let videoOptions = PHAssetResourceCreationOptions()
        videoOptions.originalFilename = Proto.sanitizeFileName(videoURL.lastPathComponent)
        videoOptions.shouldMoveFile = false
        if let identifier = Library.uniformTypeIdentifier(forMime: videoMime) {
            videoOptions.uniformTypeIdentifier = identifier
        } else {
            videoOptions.uniformTypeIdentifier = "com.apple.quicktime-movie"
        }

        var createdIdentifier: String?
        var saveError: String?
        let semaphore = DispatchSemaphore(value: 0)

        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: stillImport, options: photoOptions)
            request.addResource(with: .pairedVideo, fileURL: videoImport, options: videoOptions)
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

        if semaphore.wait(timeout: .now() + 180) == .timedOut {
            throw LibraryError.saveFailed("合成 Live Photo 超时")
        }
        if let message = saveError {
            throw LibraryError.saveFailed(message)
        }
        return createdIdentifier ?? ""
    }

    /// 在源文件所在目录准备一个带正确扩展名的导入副本（优先硬链接，跨卷退化为复制）。
    private func prepareImportCopy(of fileURL: URL, mimeType: String, fallbackExtension: String) throws -> URL {
        let fileManager = FileManager.default
        var ext = Proto.fileExtension(forMime: mimeType)
        if ext.isEmpty || ext == "bin" {
            ext = fallbackExtension
        }
        let directory = fileURL.deletingLastPathComponent()
        let stagedURL = directory.appendingPathComponent("import_\(UUID().uuidString).\(ext)")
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
        return stagedURL
    }

    // MARK: - 元数据辅助

    private static func metadata(for asset: PHAsset) -> AssetMetadata? {
        guard let resource = bestResource(for: asset) else { return nil }
        let paired = isLivePhotoAsset(asset) && pairedVideoResource(for: asset) != nil
        return makeMetadata(
            asset: asset,
            resource: resource,
            assetId: asset.localIdentifier,
            pairRole: paired ? PairRole.main : PairRole.none,
            pairGroup: paired ? asset.localIdentifier : "",
            fallbackMime: "application/octet-stream"
        )
    }

    /// 配对视频的元数据；主键用合成 key，组标识是主资源的 localIdentifier。
    private static func pairedVideoMetadata(for asset: PHAsset) -> AssetMetadata? {
        return pairedVideoMetadata(for: asset, assetId: pairedVideoAssetId(for: asset.localIdentifier))
    }

    private static func pairedVideoMetadata(for asset: PHAsset, assetId: String) -> AssetMetadata? {
        guard isLivePhotoAsset(asset) else { return nil }
        guard let resource = pairedVideoResource(for: asset) else { return nil }
        return makeMetadata(
            asset: asset,
            resource: resource,
            assetId: assetId,
            pairRole: PairRole.companion,
            pairGroup: asset.localIdentifier,
            fallbackMime: "video/quicktime"
        )
    }

    private static func makeMetadata(
        asset: PHAsset,
        resource: PHAssetResource,
        assetId: String,
        pairRole: PairRole,
        pairGroup: String,
        fallbackMime: String
    ) -> AssetMetadata {
        let uti = resource.uniformTypeIdentifier
        var filename = normalizedFilename(resource: resource, asset: asset, fallbackMime: fallbackMime)
        var mime = mimeType(uti: uti, filename: filename)
        if mime == "application/octet-stream" {
            mime = fallbackMime
        }
        if pairRole == PairRole.companion {
            // 配对视频必须是视频类型，否则接收端会把它当图片入库。
            if !Proto.isVideoMime(mime) {
                mime = "video/quicktime"
            }
            // 容器扩展名必须正确，否则 Photos 拒绝作为 pairedVideo 导入。
            let ext = (filename as NSString).pathExtension.lowercased()
            if ext.isEmpty || ext == "bin" || ext == "dat" {
                filename += "." + Proto.fileExtension(forMime: mime)
            }
        }
        let created = asset.creationDate ?? Date(timeIntervalSince1970: 0)
        let modified = asset.modificationDate ?? asset.creationDate ?? Date(timeIntervalSince1970: 0)
        return AssetMetadata(
            assetId: assetId,
            filename: filename,
            uniformTypeIdentifier: uti,
            mimeType: mime,
            // PHAssetResource 没有公开的 fileSize 属性（SDK 里不存在），这里先记 0；
            // stage() 落盘后会用文件的实际字节数回填（内容指纹也按实际字节计算）。
            size: 0,
            capturedMs: Int64((created.timeIntervalSince1970 * 1000.0).rounded()),
            mtimeSeconds: Int64(modified.timeIntervalSince1970),
            isVideo: asset.mediaType == .video || pairRole == PairRole.companion,
            pairRole: pairRole,
            pairGroup: pairGroup
        )
    }

    private static func normalizedFilename(resource: PHAssetResource, asset: PHAsset, fallbackMime: String) -> String {
        let raw = resource.originalFilename
        if !raw.isEmpty {
            return Proto.sanitizeFileName(raw)
        }
        let inferred = mimeType(uti: resource.uniformTypeIdentifier, filename: raw)
        let effective = inferred == "application/octet-stream" ? fallbackMime : inferred
        let extensionName = Proto.fileExtension(forMime: effective)
        let stamp = Int64(Date().timeIntervalSince1970)
        return "IMG_\(stamp).\(extensionName)"
    }

    /// Live Photo 判定：只有图片且带 `.photoLive` 子类型才可能有配对视频。
    private static func isLivePhotoAsset(_ asset: PHAsset) -> Bool {
        return asset.mediaType == .image && asset.mediaSubtypes.contains(.photoLive)
    }

    /// 该媒体（含 Live Photo 配对视频）的原图是否已在本机。
    /// 返回 nil 表示无法判断（调用方退回"带超时的本地探测"）。
    ///
    /// PhotoKit 没有公开的本地/iCloud 判定 API；这里读 PHAssetResource 的
    /// 私有键（isLocallyAvailable / locallyAvailable），Sideloadly 分发可用。
    /// 这比用 isNetworkAccessAllowed=false 去请求一次快得多——后者对云端资源
    /// 不会立刻失败，而是迟迟不回调，会把整批卡住。
    static func isLocallyAvailable(assetId: String) -> Bool? {
        let key = Library.decodeAssetKey(assetId)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [key.localIdentifier], options: nil)
        guard let asset = assets.firstObject else { return nil }
        let resource: PHAssetResource?
        if key.isPairedVideo {
            resource = Library.pairedVideoResource(for: asset)
        } else {
            resource = Library.bestResource(for: asset)
        }
        guard let r = resource else { return nil }
        for name in ["isLocallyAvailable", "locallyAvailable"] {
            let sel = NSSelectorFromString(name)
            if r.responds(to: sel), let number = r.value(forKey: name) as? NSNumber {
                return number.boolValue
            }
        }
        return nil
    }

    private static func pairedVideoResource(for asset: PHAsset) -> PHAssetResource? {
        guard isLivePhotoAsset(asset) else { return nil }
        // 只用 iOS 16 就有的 `.pairedVideo`；不要引用更新系统才有的枚举值。
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.type == .pairedVideo })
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

    /// 只按文件名扩展名推断 MIME；推断不出来时用 fallback。
    /// 用于接收端暂存文件（只保留文件名，不再有 UTI）在入库前补齐类型。
    static func mimeType(filename: String, fallback: String) -> String {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), let mime = type.preferredMIMEType {
            return mime
        }
        return fallback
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
