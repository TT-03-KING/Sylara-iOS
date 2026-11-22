import Photos
import UIKit

/// 每日壁纸轮换：从选定的相簿里按日期确定性挑一张。
///
/// 「确定性」是核心：同一天内无论启动多少次、切多少次页面，选中的都是同一张，
/// 到第二天才换。索引用「距纪元的天数 % 相册照片数」计算——不用随机数，随机数
/// 每次启动都会换图，壁纸就失去了「当天」的意义。
struct WallpaperAlbum: Identifiable, Hashable {
    let identifier: String
    let title: String
    let photoCount: Int

    var id: String { identifier }
}

/// AppSettings、BackgroundImageStore 都隔离在主线程上，整个服务跟着主线程走：
/// 它的操作要么是改设置，要么是一次性导出一张图，没有需要并发的地方。
@MainActor
enum WallpaperAlbumService {
    private static let dayKeyDefaultsKey = SettingKey.pageBackgroundDailyDayKey.rawValue
    private static let dailyImageDefaultsKey = SettingKey.pageBackgroundDailyImageName.rawValue

    /// 当天：距纪元的天数。一天之内恒定。
    static var currentDayKey: Int {
        Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
    }

    static func isUpToDate() -> Bool {
        UserDefaults.standard.integer(forKey: dayKeyDefaultsKey) == currentDayKey
    }

    static func lastExportedImageName() -> String? {
        UserDefaults.standard.string(forKey: dailyImageDefaultsKey)
    }

    /// 相册权限是延迟申请的：只在用户第一次打开相簿选择页时问。
    static func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func albums() -> [WallpaperAlbum] {
        let collections = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .any,
            options: nil
        )
        var result: [WallpaperAlbum] = []
        collections.enumerateObjects { collection, _, _ in
            let count = PHAsset.fetchAssets(in: collection, options: nil).count
            guard count > 0 else { return }
            result.append(
                WallpaperAlbum(
                    identifier: collection.localIdentifier,
                    title: collection.localizedTitle ?? "未命名相簿",
                    photoCount: count
                )
            )
        }
        return result.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static func albumTitle(identifier: String) -> String? {
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [identifier],
            options: nil
        )
        return collections.firstObject?.localizedTitle
    }

    /// 到了新的一天（或还没导出过今天这张）就换壁纸；同一天重复调用是空操作。
    ///
    /// 相簿为空、没授权、照片读取失败时静默返回 false——壁纸不是关键路径，
    /// 保持昨天的那张比弹错误提示更合适。
    @discardableResult
    static func exportTodayIfNeeded(settings: AppSettings) async -> Bool {
        guard let albumID = settings.pageBackgroundAlbumID, !albumID.isEmpty else { return false }
        if isUpToDate(), settings.pageBackgroundImageName == lastExportedImageName() {
            return true
        }

        guard await requestAccess() else { return false }
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [albumID],
            options: nil
        )
        guard let collection = collections.firstObject else {
            // 相簿在照片 App 里被删掉了：轮换无从谈起，安静地关掉它。
            settings.pageBackgroundAlbumID = nil
            return false
        }
        let fetch = PHAsset.fetchAssets(in: collection, options: nil)
        guard fetch.count > 0 else { return false }
        let asset = fetch.object(at: currentDayKey % fetch.count)
        guard let image = await requestFullImage(asset) else { return false }
        guard let name = try? BackgroundImageStore.save(image) else { return false }

        let previousDaily = lastExportedImageName()
        UserDefaults.standard.set(currentDayKey, forKey: dayKeyDefaultsKey)
        UserDefaults.standard.set(name, forKey: dailyImageDefaultsKey)
        settings.pageBackgroundImageName = name
        // 只清理上一次轮换生成的文件。手动选的那张不动——它属于用户，删掉
        // 就找不回来了；代价是手动图会留在目录里，一张几百 KB，可接受。
        if let previousDaily, previousDaily != name, previousDaily.hasPrefix("background-") {
            BackgroundImageStore.delete(name: previousDaily)
        }
        return true
    }

    /// 关闭轮换：清掉记账，不删已导出的文件——它可能正是当前正在显示的壁纸。
    static func disable(settings: AppSettings) {
        settings.pageBackgroundAlbumID = nil
        UserDefaults.standard.removeObject(forKey: dayKeyDefaultsKey)
        UserDefaults.standard.removeObject(forKey: dailyImageDefaultsKey)
    }

    private static func requestFullImage(_ asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.isSynchronous = false
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                // 同一个请求可能回调多次（先糊后清），只认最终那张。
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !degraded, !resumed else { return }
                resumed = true
                continuation.resume(returning: image)
            }
        }
    }
}
