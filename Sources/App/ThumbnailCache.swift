import Foundation
import SwiftUI
import UIKit
import AVFoundation

/// 非阻塞视频首帧缩略图缓存：三级缓存（内存 NSCache → 磁盘 JPEG → AVAssetImageGenerator 后台抽帧）。
/// 抽帧与 JPEG 压缩全部在后台线程执行，绝不阻塞 SwiftUI 主线程滚动。
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()

    private let memory = NSCache<NSString, UIImage>()
    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.m3u8grab.thumbnail.disk", qos: .utility)

    private init() {
        memory.countLimit = 120
        memory.totalCostLimit = 24 * 1024 * 1024
    }

    private func cacheKey(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let modified = Int((values?.contentModificationDate?.timeIntervalSince1970 ?? 0).rounded())
        let raw = "\(url.path)|\(size)|\(modified)|v1"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    func cachedImage(for url: URL) -> UIImage? {
        let key = cacheKey(for: url) as NSString
        if let image = memory.object(forKey: key) { return image }
        let diskURL = Paths.thumbnails.appendingPathComponent("\(key).jpg")
        guard let data = try? Data(contentsOf: diskURL, options: .mappedIfSafe),
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: key, cost: image.jpegData(compressionQuality: 0.5)?.count ?? 200_000)
        return image
    }

    func load(url: URL, maxPixel: CGFloat = 220) async -> UIImage? {
        if let hit = cachedImage(for: url) { return hit }
        let key = cacheKey(for: url)
        return await Task.detached(priority: .utility) { [memory, queue] in
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            // 避开 0 秒黑帧，优先取 0.5 秒附近的首个可解码画面，失败再退回 0 秒。
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
            generator.maximumSize = CGSize(width: maxPixel * 2, height: maxPixel * 2)

            var cgImage: CGImage?
            for seconds in [0.5, 0.0, 2.0] {
                if Task.isCancelled { return nil }
                if let frame = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) {
                    cgImage = frame
                    break
                }
            }
            guard let finalFrame = cgImage else { return nil }
            let image = UIImage(cgImage: finalFrame)
            if let jpeg = image.jpegData(compressionQuality: 0.82) {
                queue.async {
                    Paths.createIfNeeded(Paths.thumbnails)
                    let target = Paths.thumbnails.appendingPathComponent("\(key).jpg")
                    try? jpeg.write(to: target, options: .atomic)
                }
            }
            memory.setObject(image, forKey: key as NSString, cost: 400_000)
            return image
        }.value
    }

    /// 清理不再对应现存文件的缩略图，防止磁盘无限增长。
    static func pruneOrphans(existingURLs: [URL]) {
        let valid = Set(existingURLs.map { ThumbnailCache.shared.cacheKey(for: $0) + ".jpg" })
        DispatchQueue.global(qos: .utility).async {
            Paths.createIfNeeded(Paths.thumbnails)
            let items = (try? FileManager.default.contentsOfDirectory(at: Paths.thumbnails, includingPropertiesForKeys: nil)) ?? []
            for item in items where !valid.contains(item.lastPathComponent) {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

/// 列表与详情页通用的缩略图视图：占位立即渲染，图片异步解码完成后淡入，绝不卡住列表。
struct VideoThumbnailView: View {
    let url: URL
    var width: CGFloat = 64
    var height: CGFloat = 42

    @State private var image: UIImage?

    private var isPlayableExtension: Bool {
        ["mp4", "ts", "mov", "m4v", "mkv", "flv", "webm"].contains(url.pathExtension.lowercased())
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color.accentColor.opacity(0.22), Color.purple.opacity(0.14)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: isPlayableExtension ? "film" : "waveform")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(.accentColor.opacity(0.85))
            }
            if isPlayableExtension, image != nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .padding(5)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
        }
        .frame(width: width, height: height)
        .task(id: url) {
            image = await ThumbnailCache.shared.load(url: url)
        }
    }
}
