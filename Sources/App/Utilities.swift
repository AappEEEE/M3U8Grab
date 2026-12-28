import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum Paths {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// 内部工作目录与状态文件放在 Library/Application Support，绝不出现在「文件」App 里干扰用户。
    static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? documents.deletingLastPathComponent().appendingPathComponent("Library")
        let url = base.appendingPathComponent("M3U8Grab", isDirectory: true)
        createIfNeeded(url)
        return url
    }

    /// 成品统一放在 Documents 根目录：打开「文件 › 我的 iPhone › M3U8 Grab」第一眼就能看到。
    static var downloads: URL {
        createIfNeeded(documents)
        return documents
    }

    /// 旧版本使用的 Documents/Downloads 目录，仅用于一次性迁移，不再写入新文件。
    static var legacyDownloads: URL {
        documents.appendingPathComponent("Downloads", isDirectory: true)
    }

    static var workspaces: URL {
        let url = applicationSupport.appendingPathComponent("Workspaces", isDirectory: true)
        createIfNeeded(url)
        return url
    }

    static var thumbnails: URL {
        let url = applicationSupport.appendingPathComponent("Thumbnails", isDirectory: true)
        createIfNeeded(url)
        return url
    }

    static var stateFile: URL {
        applicationSupport.appendingPathComponent("state.json")
    }

    static func createIfNeeded(_ url: URL) {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// 把旧版暴露在「文件」App 里的 Workspaces、state.json 和 Downloads/ 内的成品搬到新位置。
    static func migrateLegacyStorageIfNeeded() {
        let fm = FileManager.default
        createIfNeeded(applicationSupport)

        let oldState = documents.appendingPathComponent("state.json")
        if fm.fileExists(atPath: oldState.path), !fm.fileExists(atPath: stateFile.path) {
            try? fm.moveItem(at: oldState, to: stateFile)
        }

        let oldWorkspaces = documents.appendingPathComponent("Workspaces", isDirectory: true)
        if fm.fileExists(atPath: oldWorkspaces.path) {
            if let entries = try? fm.contentsOfDirectory(at: oldWorkspaces, includingPropertiesForKeys: nil) {
                for entry in entries {
                    let target = workspaces.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: target.path) {
                        try? fm.moveItem(at: entry, to: target)
                    }
                }
            }
            try? fm.removeItem(at: oldWorkspaces)
        }

        let oldDownloads = legacyDownloads
        if fm.fileExists(atPath: oldDownloads.path) {
            if let files = try? fm.contentsOfDirectory(at: oldDownloads, includingPropertiesForKeys: nil) {
                for file in files where !file.lastPathComponent.hasPrefix(".") {
                    let base = file.deletingPathExtension().lastPathComponent
                    let ext = file.pathExtension
                    let target = ext.isEmpty
                        ? uniqueFileURL(directory: documents, baseName: base, pathExtension: "dat")
                        : uniqueFileURL(directory: documents, baseName: base, pathExtension: ext)
                    try? fm.moveItem(at: file, to: target)
                }
            }
            if let remaining = try? fm.contentsOfDirectory(atPath: oldDownloads.path), remaining.isEmpty {
                try? fm.removeItem(at: oldDownloads)
            }
        }
    }
}

func sanitizeFileName(_ raw: String) -> String {
    let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
    let cleaned = raw.components(separatedBy: illegal).joined(separator: "_")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let clipped = String(cleaned.prefix(70))
    return clipped.isEmpty ? "video" : clipped
}

func uniqueFileURL(directory: URL, baseName: String, pathExtension: String) -> URL {
    let safe = sanitizeFileName(baseName)
    var candidate = directory.appendingPathComponent("\(safe).\(pathExtension)")
    var counter = 2
    while FileManager.default.fileExists(atPath: candidate.path) {
        candidate = directory.appendingPathComponent("\(safe)-\(counter).\(pathExtension)")
        counter += 1
    }
    return candidate
}

func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useMB, .useGB, .useKB]
    return formatter.string(fromByteCount: bytes)
}

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "—" }
    let total = Int(seconds.rounded())
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%02d:%02d", minutes, secs)
}

#if canImport(UIKit)
func copyToPasteboard(_ text: String) {
    UIPasteboard.general.string = text
}

/// 在「文件」App 里打开本 App 的目录。
/// 注意：不能先调 `canOpenURL`（未声明 LSApplicationQueriesSchemes 时恒为 false，旧版因此总误跳系统设置）。
func openFolderInFiles(_ folder: URL) {
    let path = folder.path
    let allowed = CharacterSet.urlPathAllowed
    let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    if let url = URL(string: "shareddocuments://\(encoded)") {
        UIApplication.shared.open(url, options: [:]) { success in
            guard !success, let root = URL(string: "shareddocuments://") else { return }
            UIApplication.shared.open(root, options: [:], completionHandler: nil)
        }
    } else if let root = URL(string: "shareddocuments://") {
        UIApplication.shared.open(root, options: [:], completionHandler: nil)
    }
}
#endif


extension FileManager {
    func fileSize(at url: URL) -> Int64 {
        let attributes = try? attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

extension URL {
    var queryValue: [String: String] {
        guard let components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return [:] }
        var result: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { result[item.name] = value }
        }
        return result
    }
}
