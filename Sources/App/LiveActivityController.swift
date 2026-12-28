import ActivityKit
import Combine
import Foundation

/// 与 DownloadJob 解耦的接线快照，便于下载层只提交一次一致性状态。
struct DownloadActivitySnapshot {
    let id: String
    let title: String
    let phase: DownloadPhase
    let progress: Double
    let downloadedBytes: Int64
    let totalBytes: Int64?
    let speedBytesPerSecond: Double
    let etaSeconds: TimeInterval?
    let status: String

    @MainActor
    init(job: DownloadJob) {
        id = job.id.uuidString
        title = job.title
        // 已下载 TS 的二次 MP4 转换也仍是用户可见的长任务，不能提前结束实时活动。
        phase = job.isConverting ? .merging : job.phase
        progress = job.progress
        downloadedBytes = job.downloadedBytes
        totalBytes = nil
        speedBytesPerSecond = job.currentSpeed
        etaSeconds = job.etaSeconds
        status = job.statusText
    }

    var contentState: DownloadActivityContentState {
        DownloadActivityContentState(
            progress: min(1, max(0, progress.isFinite ? progress : 0)),
            phase: phase.rawValue,
            downloadedBytes: max(0, downloadedBytes),
            totalBytes: totalBytes.flatMap { $0 >= 0 ? $0 : nil },
            speedBytesPerSecond: speedBytesPerSecond.isFinite ? max(0, speedBytesPerSecond) : 0,
            etaSeconds: etaSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
            status: String(status.prefix(180))
        )
    }

    var isTerminal: Bool {
        phase == .finished || phase == .failed || phase == .cancelled
    }
}

@MainActor
final class LiveActivityController: ObservableObject {
    static let shared = LiveActivityController()

    @Published private(set) var availabilityText = "检查中"
    @Published private(set) var detailText = "由系统设置控制是否显示。"

    // Activity 是 iOS 16.1 类型；用 AnyObject 保存可避免污染 iOS 15 的存储属性。
    private var activitiesByID: [String: AnyObject] = [:]
    private var pendingStates: [String: DownloadActivityContentState] = [:]
    private var lastStates: [String: DownloadActivityContentState] = [:]
    private var lastUpdateDates: [String: Date] = [:]
    private var updateWorkers: [String: Task<Void, Never>] = [:]
    private var requestRetryAfter: [String: Date] = [:]
    private var suppressedJobIDs: Set<String> = []
    private var lastError: String?

    private init() {
        refreshAvailability()
    }

    /// 主代理可在 DownloadStore 的结构或任务状态变化后调用。
    func synchronize(jobs: [DownloadJob]) {
        synchronize(snapshots: jobs.map { DownloadActivitySnapshot(job: $0) })
    }

    /// 同步入口本身不 await；每个任务的 Activity 更新在各自串行队列中合并。
    func synchronize(snapshots: [DownloadActivitySnapshot]) {
        guard #available(iOS 16.1, *) else {
            refreshAvailability()
            return
        }
        reconcile(snapshots: snapshots)
    }

    /// 清理本 App 创建的所有下载活动，包括进程重启后恢复发现的活动。
    func endAll(immediately: Bool = false) {
        guard #available(iOS 16.1, *) else { return }
        adoptExistingActivities()
        let dismissalDate = immediately ? nil : Date().addingTimeInterval(4)
        for id in Array(activitiesByID.keys) {
            endActivity(for: id, state: lastStates[id], dismissalDate: dismissalDate)
        }
        refreshAvailability()
    }

    func refreshAvailability() {
        guard #available(iOS 16.1, *) else {
            availabilityText = "需要 iOS 16.1+"
            detailText = "当前系统仍可使用应用内下载进度，不显示锁屏实时活动。"
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            availabilityText = "系统已停用"
            detailText = "可在系统设置中允许实时活动；下载本身不受影响。"
            return
        }
        availabilityText = activitiesByID.isEmpty ? "系统允许" : "\(activitiesByID.count) 个活动"
        detailText = lastError ?? "灵动岛仅出现在支持的机型；其他 iOS 16.1+ 设备使用锁屏实时活动。"
    }

    @available(iOS 16.1, *)
    private func reconcile(snapshots: [DownloadActivitySnapshot]) {
        adoptExistingActivities()
        var snapshotsByID: [String: DownloadActivitySnapshot] = [:]
        for snapshot in snapshots { snapshotsByID[snapshot.id] = snapshot }

        // 被删除的任务不会出现在新快照里，应立即撤下对应活动。
        for id in Array(activitiesByID.keys) where snapshotsByID[id] == nil {
            endActivity(for: id, state: lastStates[id], dismissalDate: nil)
        }

        for snapshot in snapshotsByID.values {
            let id = snapshot.id
            let state = snapshot.contentState
            if snapshot.isTerminal {
                endActivity(for: id, state: state, dismissalDate: Date().addingTimeInterval(8))
                continue
            }

            if let activity = activitiesByID[id] as? Activity<DownloadActivityAttributes> {
                if activity.activityState == .active {
                    enqueue(state: state, for: id)
                    continue
                }
                // 用户撤下或系统结束后保持抑制，直到该任务终止/删除，不能在下一次进度刷新时重建。
                activitiesByID[id] = nil
                updateWorkers[id]?.cancel()
                updateWorkers[id] = nil
                pendingStates[id] = nil
                suppressedJobIDs.insert(id)
            }

            // 暂停任务不会新建活动；已撤下任务也保持安静。
            guard !suppressedJobIDs.contains(id) else { continue }
            guard snapshot.phase.isActive else { continue }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                refreshAvailability()
                continue
            }
            if let retryDate = requestRetryAfter[id], retryDate > Date() { continue }
            requestActivity(for: snapshot)
        }
        refreshAvailability()
    }

    @available(iOS 16.1, *)
    private func adoptExistingActivities() {
        for activity in Activity<DownloadActivityAttributes>.activities {
            let id = activity.attributes.jobID
            if activitiesByID[id] == nil { activitiesByID[id] = activity }
        }
    }

    @available(iOS 16.1, *)
    private func requestActivity(for snapshot: DownloadActivitySnapshot) {
        let attributes = DownloadActivityAttributes(
            jobID: snapshot.id,
            title: String(snapshot.title.prefix(140))
        )
        let state = snapshot.contentState
        do {
            let activity: Activity<DownloadActivityAttributes>
            if #available(iOS 16.2, *) {
                let content = ActivityContent<DownloadActivityAttributes.ContentState>(
                    state: state,
                    staleDate: nil
                )
                activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            } else {
                activity = try Activity.request(attributes: attributes, contentState: state, pushType: nil)
            }
            activitiesByID[snapshot.id] = activity
            lastStates[snapshot.id] = state
            lastUpdateDates[snapshot.id] = Date()
            requestRetryAfter[snapshot.id] = nil
            lastError = nil
        } catch {
            lastError = "实时活动启动失败：\(error.localizedDescription)"
            requestRetryAfter[snapshot.id] = Date().addingTimeInterval(30)
        }
    }

    @available(iOS 16.1, *)
    private func enqueue(state: DownloadActivityContentState, for id: String) {
        guard state != lastStates[id] else { return }
        pendingStates[id] = state
        guard updateWorkers[id] == nil else { return }
        updateWorkers[id] = Task { @MainActor [weak self] in
            await self?.drainUpdates(for: id)
        }
    }

    @available(iOS 16.1, *)
    private func drainUpdates(for id: String) async {
        defer {
            updateWorkers[id] = nil
            if pendingStates[id] != nil { enqueue(state: pendingStates[id]!, for: id) }
        }

        while !Task.isCancelled, let state = pendingStates[id] {
            guard let activity = activitiesByID[id] as? Activity<DownloadActivityAttributes>,
                  activity.activityState == .active else {
                pendingStates[id] = nil
                break
            }
            if state == lastStates[id] {
                pendingStates[id] = nil
                continue
            }

            let now = Date()
            if let previous = lastStates[id], let lastDate = lastUpdateDates[id] {
                let phaseChanged = previous.phase != state.phase
                let progressJump = abs(state.progress - previous.progress) >= 0.02
                // 阶段变化立即发；大进度变化最快 0.75 秒，其余状态最多每 2 秒一次。
                let interval: TimeInterval = phaseChanged ? 0 : (progressJump ? 0.75 : 2.0)
                let delay = interval - now.timeIntervalSince(lastDate)
                if delay > 0.01 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        break
                    }
                    continue
                }
            }

            pendingStates[id] = nil
            if #available(iOS 16.2, *) {
                let content = ActivityContent<DownloadActivityAttributes.ContentState>(
                    state: state,
                    staleDate: nil
                )
                await activity.update(content)
            } else {
                await activity.update(using: state)
            }
            lastStates[id] = state
            lastUpdateDates[id] = Date()
        }
    }

    @available(iOS 16.1, *)
    private func endActivity(for id: String, state: DownloadActivityContentState?, dismissalDate: Date?) {
        let activity = activitiesByID.removeValue(forKey: id) as? Activity<DownloadActivityAttributes>
        suppressedJobIDs.remove(id)
        updateWorkers[id]?.cancel()
        updateWorkers[id] = nil
        pendingStates[id] = nil
        lastStates[id] = nil
        lastUpdateDates[id] = nil
        requestRetryAfter[id] = nil
        guard let activity else { return }

        Task { @MainActor [weak self] in
            if #available(iOS 16.2, *) {
                let content = state.map {
                    ActivityContent<DownloadActivityAttributes.ContentState>(state: $0, staleDate: nil)
                }
                if let dismissalDate {
                    await activity.end(content, dismissalPolicy: .after(dismissalDate))
                } else {
                    await activity.end(content, dismissalPolicy: .immediate)
                }
            } else {
                if let dismissalDate {
                    await activity.end(using: state, dismissalPolicy: .after(dismissalDate))
                } else {
                    await activity.end(using: state, dismissalPolicy: .immediate)
                }
            }
            self?.refreshAvailability()
        }
    }
}
