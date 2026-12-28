import Foundation
import Combine

/// 嗅探结果仓库：负责 JS 回传消息的解析、canonical URL 去重、元数据合并与批量发布。
@MainActor
final class Sniffer: ObservableObject {
    @Published private(set) var streams: [SniffedStream] = []
    @Published var currentPageURL: URL?
    @Published var currentPageTitle: String = ""
    @Published var isSniffingEnabled: Bool = true
    @Published var lastRejected: String?

    /// 内部按发现先后保存；公开 streams 仍保持最新在前，兼容既有 SwiftUI。
    private var storedStreams: [SniffedStream] = []
    /// canonical URL -> storedStreams 下标，查询和元数据更新均为 O(1)。
    private var index: [String: Int] = [:]

    private struct Candidate {
        var url: URL
        var kind: StreamKind
        var pageURL: URL?
        var pageTitle: String?
        var category: SniffedResourceCategory?
        var contentType: String?
        var contentLength: Int64?
        var contentDisposition: String?
        var fileName: String?
        var acceptRanges: String?
        var source: String?
    }

    func resetForNewPage(url: URL?, title: String) {
        currentPageURL = url
        currentPageTitle = title.isEmpty ? (url?.host ?? "") : title
    }

    func clear() {
        storedStreams.removeAll()
        index.removeAll()
        streams.removeAll()
    }

    /// 处理单个 WKScriptMessage；同时接受 version 2 的 { type: "batch", streams: [...] }。
    func ingest(message: [String: Any]) {
        if let rawBatch = message["streams"] as? [Any] {
            let batch = rawBatch.compactMap { $0 as? [String: Any] }
            ingest(messages: batch)
            return
        }
        ingest(messages: [message])
    }

    /// 一批事件只在最后发布一次 SwiftUI 快照，重复项仍会合并非空的新元数据。
    func ingest(messages: [[String: Any]]) {
        guard isSniffingEnabled, !messages.isEmpty else { return }
        let candidates = messages.compactMap { parseCandidate(from: $0) }
        apply(candidates)
    }

    /// 保留既有公开签名，供深链、剪贴板和 BrowserEngine 使用。
    func add(urlString: String, kind: StreamKind, pageURLString: String?, pageTitle: String) {
        guard let url = Self.normalizedHTTPURL(urlString) else {
            lastRejected = urlString
            return
        }
        let title = Self.nonEmptyString(pageTitle, limit: 1024)
        let pageURL = Self.normalizedHTTPURL(pageURLString ?? currentPageURL?.absoluteString)
        apply([Candidate(
            url: url,
            kind: kind,
            pageURL: pageURL,
            pageTitle: title,
            category: Self.defaultCategory(for: kind),
            contentType: nil,
            contentLength: nil,
            contentDisposition: nil,
            fileName: nil,
            acceptRanges: nil,
            source: "native"
        )])
    }

    var hlsCount: Int { streams.reduce(0) { $0 + ($1.kind == .hls ? 1 : 0) } }

    func remove(_ stream: SniffedStream) {
        let key = Self.normalizedHTTPURL(stream.url.absoluteString)?.absoluteString ?? stream.url.absoluteString
        let position = index[key] ?? storedStreams.firstIndex(where: { $0.id == stream.id })
        guard let position, storedStreams[position].id == stream.id else { return }
        storedStreams.remove(at: position)
        rebuildIndex()
        streams = Array(storedStreams.reversed())
    }

    /// 给下载任务用的 Referer：优先取该流所在页面。
    func referer(for stream: SniffedStream) -> String? {
        if let pageURL = stream.pageURL, let host = pageURL.host {
            return "\(pageURL.scheme ?? "https")://\(host)/"
        }
        return currentPageURL?.host.map { _ in currentPageURL!.absoluteString }
    }

    // MARK: - 解析与合并

    private func parseCandidate(from message: [String: Any]) -> Candidate? {
        guard let rawURL = message["url"] as? String,
              let url = Self.normalizedHTTPURL(rawURL) else {
            lastRejected = (message["url"] as? String) ?? "无效资源地址"
            return nil
        }

        let rawKind = (message["kind"] as? String)?.lowercased()
        let kind: StreamKind
        switch rawKind {
        case nil, "hls", "m3u8", "m3u": kind = .hls
        case "dash", "mpd": kind = .dash
        case "file", "media", "video", "audio", "subtitle": kind = .file
        default:
            lastRejected = rawURL
            return nil
        }

        let categoryString = (message["category"] as? String)?.lowercased()
        let category = categoryString.flatMap { SniffedResourceCategory(rawValue: $0) }
        let pageURL = Self.normalizedHTTPURL(message["pageURL"] as? String)

        return Candidate(
            url: url,
            kind: kind,
            pageURL: pageURL,
            pageTitle: Self.nonEmptyString(message["pageTitle"] as? String, limit: 1024),
            category: category ?? Self.defaultCategory(for: kind),
            contentType: Self.nonEmptyString(message["contentType"] as? String, limit: 255),
            contentLength: Self.int64(message["contentLength"]),
            contentDisposition: Self.nonEmptyString(message["contentDisposition"] as? String, limit: 4096),
            fileName: Self.nonEmptyString(message["fileName"] as? String, limit: 1024),
            acceptRanges: Self.nonEmptyString(message["acceptRanges"] as? String, limit: 64),
            source: Self.nonEmptyString(message["source"] as? String, limit: 64)
        )
    }

    private func apply(_ candidates: [Candidate]) {
        var changed = false

        for candidate in candidates {
            let key = candidate.url.absoluteString
            if let position = index[key] {
                let previous = storedStreams[position]
                var merged = previous

                // 无后缀资源可能先按直链入列；响应确认清单后允许升级，但不因后续 DOM 事件降级。
                if candidate.kind != .file || previous.kind == .file {
                    merged.kind = candidate.kind
                }

                // kind/category/contentType 必须随同一个类型判定更新。
                // 尤其在被拒绝的 hls/dash -> file 降级中，不能让 video/mp4 污染已确认清单。
                let candidateWinsType = merged.kind == candidate.kind
                if candidateWinsType {
                    if let value = candidate.category {
                        merged.category = value
                    } else if merged.kind != previous.kind {
                        merged.category = Self.defaultCategory(for: merged.kind)
                    }

                    let categoryChanged = merged.category != previous.category
                    if let value = candidate.contentType {
                        merged.contentType = value
                    } else if merged.kind != previous.kind || categoryChanged {
                        // 新 winner 没给 MIME 时，不继承旧类型留下的不相容 MIME。
                        merged.contentType = nil
                    }
                }
                if let value = candidate.pageURL { merged.pageURL = value }
                if let value = candidate.pageTitle { merged.pageTitle = value }
                if let value = candidate.contentLength { merged.contentLength = value }
                if let value = candidate.contentDisposition { merged.contentDisposition = value }
                if let value = candidate.fileName { merged.fileName = value }
                if let value = candidate.acceptRanges { merged.acceptRanges = value }
                if let value = candidate.source { merged.source = value }

                if merged != previous {
                    storedStreams[position] = merged
                    changed = true
                }
            } else {
                let stream = SniffedStream(
                    url: candidate.url,
                    pageURL: candidate.pageURL ?? currentPageURL,
                    pageTitle: candidate.pageTitle,
                    kind: candidate.kind,
                    discoveredAt: Date(),
                    category: candidate.category ?? Self.defaultCategory(for: candidate.kind),
                    contentType: candidate.contentType,
                    contentLength: candidate.contentLength,
                    contentDisposition: candidate.contentDisposition,
                    fileName: candidate.fileName,
                    acceptRanges: candidate.acceptRanges,
                    source: candidate.source
                )
                index[key] = storedStreams.count
                storedStreams.append(stream)
                changed = true
            }
        }

        // 内部追加/原位更新为 O(1)；每个批次最多做一次 O(n) 的逆序快照。
        if changed {
            streams = Array(storedStreams.reversed())
        }
    }

    private func rebuildIndex() {
        index.removeAll(keepingCapacity: true)
        for (position, stream) in storedStreams.enumerated() {
            let key = Self.normalizedHTTPURL(stream.url.absoluteString)?.absoluteString ?? stream.url.absoluteString
            index[key] = position
        }
    }

    private static func defaultCategory(for kind: StreamKind) -> SniffedResourceCategory? {
        switch kind {
        case .hls, .dash: return .manifest
        case .file: return nil
        }
    }

    private static func normalizedHTTPURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }

        components.scheme = scheme
        components.host = host.lowercased()
        components.fragment = nil
        // WHATWG URL 与 Swift URL 对空 path 的文本表现不同；统一补 "/" 后再移除 . / ..。
        if components.path.isEmpty { components.path = "/" }
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        // standardized 仅标准化路径，保留原始 query 顺序及签名参数。
        return components.url?.standardized
    }

    private static func nonEmptyString(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            let result = number.int64Value
            return result >= 0 ? result : nil
        }
        if let text = value as? String, let result = Int64(text), result >= 0 {
            return result
        }
        return nil
    }
}
