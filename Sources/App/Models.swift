import Foundation

// MARK: - 嗅探结果

enum StreamKind: String, Codable {
    case hls
    case dash
    case file

    var displayName: String {
        switch self {
        case .hls: return "HLS"
        case .dash: return "DASH"
        case .file: return "文件"
        }
    }

    /// 列表角标文案。
    var badge: String {
        switch self {
        case .hls: return "M3U8"
        case .dash: return "DASH"
        case .file: return "文件"
        }
    }

    var symbol: String {
        switch self {
        case .hls: return "list.bullet.rectangle.play"
        case .dash: return "waveform.path"
        case .file: return "doc.fill"
        }
    }

    /// 需要解析播放列表的类型（HLS 才能完整下载）。
    var isPlaylist: Bool { self != .file }
}

/// 资源的细分类。下载能力仍由 StreamKind 决定，避免新增枚举值破坏旧 UI / 持久化数据。
enum SniffedResourceCategory: String, Codable {
    case manifest
    case video
    case audio
    case subtitle
    case file
}

struct SniffedStream: Identifiable, Hashable, Codable {
    var id: UUID = UUID()
    var url: URL
    var pageURL: URL?
    var pageTitle: String?
    var kind: StreamKind = .hls
    var discoveredAt: Date = Date()
    // 可选字段让旧 JSON 无需迁移即可解码；保持既有成员顺序与默认构造器兼容。
    var category: SniffedResourceCategory? = nil
    var contentType: String? = nil
    var contentLength: Int64? = nil
    var contentDisposition: String? = nil
    var fileName: String? = nil
    var acceptRanges: String? = nil
    var source: String? = nil

    var displayTitle: String {
        if let title = pageTitle, !title.isEmpty { return title }
        if let fileName, !fileName.isEmpty { return fileName }
        return url.lastPathComponent.isEmpty ? url.host ?? "未知来源" : url.lastPathComponent
    }

    var hostText: String {
        guard let host = url.host else { return url.absoluteString }
        return host
    }
}

// MARK: - 清晰度选项

struct VariantOption: Identifiable, Hashable {
    let id: String
    let url: URL
    let label: String
    let detail: String

    init(variant: HLSVariant) {
        self.id = variant.url.absoluteString
        self.url = variant.url
        self.label = variant.resolution ?? "未知分辨率"
        var parts: [String] = []
        if let bandwidth = variant.bandwidth {
            parts.append(String(format: "%.1f Mbps", Double(bandwidth) / 1_000_000))
        }
        if let frameRate = variant.frameRate {
            parts.append(String(format: "%.0f fps", frameRate))
        }
        if let codecs = variant.codecs {
            parts.append(codecs)
        }
        self.detail = parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

// MARK: - 输出格式

enum OutputFormat: String, CaseIterable, Identifiable, Codable {
    case mp4
    case ts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mp4: return "MP4"
        case .ts: return "TS"
        }
    }

    var detail: String {
        switch self {
        case .mp4: return "多引擎自动转封装为系统确认可播的 MP4（优先无损流拷贝，必要时转音轨或重编码），可直接播放 / 存相册"
        case .ts: return "只合并分片，保留原始 MPEG-TS，不做转封装"
        }
    }
}

// MARK: - 任务状态

enum DownloadPhase: String, Codable, Equatable {
    case queued
    case fetching
    case downloading
    case merging
    case finished
    case failed
    case cancelled
    case paused

    var displayName: String {
        switch self {
        case .queued: return "排队中"
        case .fetching: return "解析列表"
        case .downloading: return "下载分片"
        case .merging: return "合并转换"
        case .finished: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .paused: return "已暂停"
        }
    }

    var isActive: Bool {
        switch self {
        case .queued, .fetching, .downloading, .merging: return true
        default: return false
        }
    }
}

// MARK: - 错误

enum DownloadError: LocalizedError {
    case http(Int, String)
    case badPlaylist
    case emptyPlaylist
    case emptySegment(String)
    case badKey
    case sampleAES
    case cancelled
    case network(String)
    case remux(String)

    var errorDescription: String? {
        switch self {
        case let .http(code, url):
            return "HTTP \(code)：\(url)"
        case .badPlaylist:
            return "播放列表内容无法解析（不是合法的 m3u8）"
        case .emptyPlaylist:
            return "播放列表里没有任何分片"
        case let .emptySegment(url):
            return "分片返回空数据：\(url)"
        case .badKey:
            return "AES-128 密钥长度不正确（应为 16 字节）"
        case .sampleAES:
            return "该视频使用 SAMPLE-AES 加密，需要额外解密流程，暂不支持"
        case .cancelled:
            return "任务已取消"
        case let .network(message):
            return "网络错误：\(message)"
        case let .remux(message):
            return "转封装失败：\(message)"
        }
    }
}
