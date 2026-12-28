import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DownloadWidgetBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivityWidget()
    }
}

struct DownloadLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenActivityView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.72))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.phaseTitle, systemImage: context.state.symbolName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.percentText)
                        .font(.title3.weight(.bold))
                        .monospacedDigit()
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 7) {
                        ProgressView(value: context.state.clampedProgress)
                            .tint(context.state.tintColor)
                        HStack {
                            Text(context.state.byteText)
                            Spacer()
                            Text(context.state.rateAndETAText)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        Text(context.state.status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.symbolName)
                    .foregroundStyle(context.state.tintColor)
            } compactTrailing: {
                Text(context.state.percentText)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
            } minimal: {
                ZStack {
                    ProgressView(value: context.state.clampedProgress)
                        .progressViewStyle(.circular)
                        .tint(context.state.tintColor)
                    Image(systemName: context.state.symbolName)
                        .font(.system(size: 8, weight: .bold))
                }
            }
        }
    }
}

private struct LockScreenActivityView: View {
    let attributes: DownloadActivityAttributes
    let state: DownloadActivityContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: state.symbolName)
                    .foregroundStyle(state.tintColor)
                Text(attributes.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(state.percentText)
                    .font(.headline)
                    .monospacedDigit()
            }
            ProgressView(value: state.clampedProgress)
                .tint(state.tintColor)
            HStack {
                Text(state.phaseTitle)
                Spacer()
                Text(state.byteText)
            }
            .font(.caption)
            HStack {
                Text(state.status)
                    .lineLimit(1)
                Spacer()
                Text(state.rateAndETAText)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .foregroundStyle(.white)
    }
}

private extension DownloadActivityContentState {
    var clampedProgress: Double {
        min(1, max(0, progress.isFinite ? progress : 0))
    }

    var percentText: String {
        "\(Int((clampedProgress * 100).rounded()))%"
    }

    var phaseTitle: String {
        switch phase {
        case "queued": return "排队中"
        case "fetching": return "解析列表"
        case "downloading": return "下载中"
        case "merging": return "合并转换"
        case "finished": return "已完成"
        case "failed": return "下载失败"
        case "cancelled": return "已取消"
        case "paused": return "已暂停"
        default: return status.isEmpty ? "下载" : status
        }
    }

    var symbolName: String {
        switch phase {
        case "finished": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        case "cancelled": return "xmark.circle.fill"
        case "paused": return "pause.circle.fill"
        case "merging": return "square.stack.3d.down.right.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    var tintColor: Color {
        switch phase {
        case "finished": return .green
        case "failed", "cancelled": return .red
        case "paused": return .orange
        default: return .cyan
        }
    }

    var byteText: String {
        let downloaded = ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)
        guard let totalBytes, totalBytes > 0 else { return downloaded }
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(downloaded) / \(total)"
    }

    var rateAndETAText: String {
        var parts: [String] = []
        if speedBytesPerSecond.isFinite, speedBytesPerSecond > 0 {
            let rate = ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSecond), countStyle: .file)
            parts.append("\(rate)/s")
        }
        if let etaSeconds, etaSeconds.isFinite, etaSeconds > 0 {
            if etaSeconds < 60 {
                parts.append("约 \(Int(etaSeconds.rounded())) 秒")
            } else if etaSeconds < 3600 {
                parts.append("约 \(Int(etaSeconds / 60)) 分钟")
            } else {
                parts.append("约 \(Int(etaSeconds / 3600)) 小时")
            }
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}
