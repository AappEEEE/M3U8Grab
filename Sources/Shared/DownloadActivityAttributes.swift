import ActivityKit
import Foundation

/// App 与 Widget 共同编译的小型状态；不要在这里引用 App 的下载模型。
struct DownloadActivityContentState: Codable, Hashable {
    var progress: Double
    var phase: String
    var downloadedBytes: Int64
    var totalBytes: Int64?
    var speedBytesPerSecond: Double
    var etaSeconds: TimeInterval?
    var status: String
}

@available(iOS 16.1, *)
struct DownloadActivityAttributes: ActivityAttributes {
    typealias ContentState = DownloadActivityContentState

    /// 创建后不变的字段；高频指标全部放在 ContentState。
    var jobID: String
    var title: String
}
