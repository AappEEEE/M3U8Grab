import Foundation
import Combine

@MainActor
final class DownloadStore: ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published var concurrency: Int = 8 { didSet { persist() } }
    @Published var autoSaveToPhotos: Bool = false { didSet { persist() } }
    @Published var toast: String?

    private let stateURL: URL
    private var persistScheduled = false
    private var jobObservers: [UUID: [AnyCancellable]] = [:]
    private var pendingJobNotifications: Set<UUID> = []
    private var jobNotificationFlush: DispatchWorkItem?
    private var isSendingJobNotification = false

    private func observe(_ job: DownloadJob) {
        let id = job.id
        let changes = job.objectWillChange.sink { [weak self] _ in
            self?.scheduleJobNotification(for: id)
        }
        let lifecycle = Publishers.CombineLatest(job.$phase, job.$isConverting)
            .removeDuplicates { previous, current in
                previous.0 == current.0 && previous.1 == current.1
            }
            .dropFirst()
            .sink { [weak self] _ in
                self?.flushJobNotification(for: id)
            }
        jobObservers[id] = [changes, lifecycle]
    }

    deinit {
        jobNotificationFlush?.cancel()
    }

    /// 普通分片/进度通知全店共享一个 100ms 窗口，避免每个任务各自触发整页刷新。
    private func scheduleJobNotification(for id: UUID) {
        pendingJobNotifications.insert(id)
        scheduleJobNotificationFlush()
    }

    private func scheduleJobNotificationFlush() {
        guard !pendingJobNotifications.isEmpty, jobNotificationFlush == nil else { return }
        let flush = DispatchWorkItem { [weak self] in
            self?.flushJobNotifications()
        }
        jobNotificationFlush = flush
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: flush)
    }

    /// @Published 投影给出转换后的新值；RootView 原有的下一主线程周期读取会看到一致快照。
    private func flushJobNotification(for id: UUID) {
        pendingJobNotifications.insert(id)
        flushJobNotifications()
    }

    private func flushJobNotifications() {
        jobNotificationFlush?.cancel()
        jobNotificationFlush = nil
        guard !pendingJobNotifications.isEmpty else { return }
        guard !isSendingJobNotification else {
            scheduleJobNotificationFlush()
            return
        }
        pendingJobNotifications.removeAll()
        isSendingJobNotification = true
        objectWillChange.send()
        isSendingJobNotification = false
    }

    init() {
        Paths.migrateLegacyStorageIfNeeded()
        stateURL = Paths.stateFile
        restore()
    }

    @discardableResult
    func startRemote(playlistURL: URL, variantURL: URL? = nil, title: String, referer: String?, format: OutputFormat, saveToPhotos: Bool) -> DownloadJob {
        let job = DownloadJob(title: sanitizeFileName(title), sourceURL: playlistURL, variantURL: variantURL, referer: referer, format: format, saveToPhotos: saveToPhotos || autoSaveToPhotos, concurrency: concurrency)
        enqueue(job)
        return job
    }

    @discardableResult
    func startInline(text: String, baseURL: URL, title: String, format: OutputFormat, saveToPhotos: Bool) -> DownloadJob {
        let job = DownloadJob(title: sanitizeFileName(title), sourceURL: baseURL, inlineText: text, format: format, saveToPhotos: saveToPhotos || autoSaveToPhotos, concurrency: concurrency)
        enqueue(job)
        return job
    }

    @discardableResult
    func startDirect(url: URL, title: String, referer: String?, saveToPhotos: Bool, format: OutputFormat = .mp4) -> DownloadJob {
        let job = DownloadJob(
            title: sanitizeFileName(title),
            sourceURL: url,
            referer: referer,
            format: format,
            saveToPhotos: saveToPhotos || autoSaveToPhotos,
            concurrency: 1,
            isDirect: true
        )
        enqueue(job)
        return job
    }

    private func enqueue(_ job: DownloadJob) {
        job.onFinish = { [weak self] _ in self?.persist() }
        observe(job)
        jobs.insert(job, at: 0)
        persist()
        job.start()
    }

    func cancel(_ job: DownloadJob) { job.cancel(); persist() }
    func pause(_ job: DownloadJob) { job.pause(); persist() }
    func resume(_ job: DownloadJob) { job.resume(); persist() }

    func retry(_ job: DownloadJob) {
        guard !job.isActive else { return }
        if job.phase == .failed || job.phase == .cancelled || job.phase == .paused {
            job.resume()
            persist()
        }
    }

    func convertToMP4(_ job: DownloadJob) {
        guard job.canRepairOutput else { return }
        job.convertRetainedTS()
        persist()
    }

    func remove(_ job: DownloadJob, deleteFile: Bool = true) {
        if job.isConverting {
            job.cancelConversion()
            job.onFinish = { [weak self] finished in
                DispatchQueue.main.async { self?.remove(finished, deleteFile: deleteFile) }
            }
            return
        }
        // 活动任务自行等待在途请求/合并退出后清理，避免删除仍在写入的目录。
        if job.phase != .finished { job.cancel() }
        if deleteFile, let url = job.outputURL { try? FileManager.default.removeItem(at: url) }
        jobs.removeAll { $0.id == job.id }
        jobObservers.removeValue(forKey: job.id)
        pendingJobNotifications.remove(job.id)
        if pendingJobNotifications.isEmpty {
            jobNotificationFlush?.cancel()
            jobNotificationFlush = nil
        }
        persist()
    }

    func clearFinished() {
        for job in jobs.filter({ $0.phase == .finished && !$0.isConverting }) { remove(job, deleteFile: false) }
    }

    func saveToPhotos(_ job: DownloadJob) { job.saveToPhotoLibrary() }
    var activeCount: Int { jobs.filter { $0.isActive || $0.isConverting }.count }
    var finishedCount: Int { jobs.filter { $0.phase == .finished }.count }
    /// 所有进行中任务之和，用于列表头部展示总体速度。
    var totalSpeed: Double { jobs.reduce(0) { $0 + ($1.isActive ? $1.currentSpeed : 0) } }
    var resumableCount: Int {
        jobs.filter { $0.phase == .paused || $0.phase == .failed || $0.phase == .cancelled }.count
    }

    func resumeAll() {
        for job in jobs where job.phase == .paused || job.phase == .failed || job.phase == .cancelled { job.resume() }
        persist()
    }

    func pauseAll() {
        for job in jobs where job.canPause { job.pause() }
        persist()
    }

    private struct PersistedState: Codable {
        var concurrency: Int?
        var autoSaveToPhotos: Bool?
        var jobs: [JobRecord]
    }

    private func persist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.persistScheduled = false
            let state = PersistedState(concurrency: self.concurrency, autoSaveToPhotos: self.autoSaveToPhotos, jobs: self.jobs.map { $0.makeRecord() })
            do {
                let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(state).write(to: self.stateURL, options: .atomic)
            } catch { }
        }
    }

    private func restore() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(PersistedState.self, from: data) else { return }
        if let stored = state.concurrency { concurrency = max(1, min(16, stored)) }
        autoSaveToPhotos = state.autoSaveToPhotos ?? false

        jobs = state.jobs.compactMap { record in
            guard let url = URL(string: record.sourceURL) else { return nil }
            let variant = record.variantURL.flatMap(URL.init(string:))
            let job = DownloadJob(
                id: record.id,
                title: record.title,
                sourceURL: url,
                variantURL: variant,
                inlineText: record.inlineText,
                referer: record.referer,
                format: record.format,
                saveToPhotos: record.saveToPhotos ?? false,
                concurrency: record.isDirect == true ? 1 : concurrency,
                createdAt: record.createdAt,
                isDirect: record.isDirect ?? false
            )
            job.restoreDownloadState(segmentURLs: record.segmentURLs, retryURLs: record.retryURLs)
            if let rawPath = record.outputPath {
                if let resolved = Self.resolveOutputPath(rawPath) {
                    job.markRestoredFinished(outputPath: resolved, duration: record.duration, processingSummary: record.processingSummary)
                } else {
                    let restoredPhase: DownloadPhase = record.phase == .cancelled ? .cancelled : (record.phase == .failed ? .failed : .paused)
                    job.markRestored(outputPath: nil, duration: record.duration, phase: restoredPhase)
                }
            } else {
                let restoredPhase: DownloadPhase = record.phase == .cancelled ? .cancelled : (record.phase == .failed ? .failed : .paused)
                job.markRestored(outputPath: nil, duration: record.duration, phase: restoredPhase)
            }
            job.onFinish = { [weak self] _ in self?.persist() }
            observe(job)
            return job
        }
    }

    /// 兼容迁移前记录的旧路径（Documents/Downloads/xxx.mp4 已搬到 Documents/xxx.mp4）。
    private static func resolveOutputPath(_ rawPath: String) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: rawPath) { return rawPath }
        let name = (rawPath as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        for candidate in [Paths.documents.appendingPathComponent(name), Paths.legacyDownloads.appendingPathComponent(name)] {
            if fm.fileExists(atPath: candidate.path) { return candidate.path }
        }
        return nil
    }
}
