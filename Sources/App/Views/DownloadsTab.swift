import SwiftUI
import AVKit
import AVFoundation

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

enum DownloadFilter: String, CaseIterable, Identifiable {
    case all, active, finished
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .active: return "进行中"
        case .finished: return "已完成"
        }
    }
}

struct DownloadsTab: View {
    @ObservedObject var store: DownloadStore
    // 保留 RootView 的初始化签名；下载页不展示嗅探状态，无需订阅其高频更新。
    let sniffer: Sniffer
    @State private var selectedJob: DownloadJob?
    @State private var shareItem: SharedFile?
    @State private var exportItem: SharedFile?
    @State private var playingItem: SharedFile?
    @State private var showSettings = false
    @State private var filter: DownloadFilter = .all

    var body: some View {
        NavigationView {
            Group {
                if store.jobs.isEmpty { emptyState }
                else {
                    VStack(spacing: 0) {
                        filterBar

                        if filteredJobs.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "line.3.horizontal.decrease.circle")
                                    .font(.system(size: 38, weight: .light))
                                    .foregroundColor(.secondary)
                                Text("这个分类里还没有任务")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                Button("显示全部任务") { filter = .all }
                                    .font(.footnote.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        } else {
                            List {
                                if store.activeCount > 0 {
                                    Section {
                                        HStack(spacing: 8) {
                                            ProgressView().scaleEffect(0.8)
                                            Text("\(store.activeCount) 个任务")
                                                .font(.footnote.weight(.medium))
                                            GlassStatPill(
                                                systemImage: "speedometer",
                                                text: "\(formatBytes(Int64(store.totalSpeed)))/s"
                                            )
                                            Spacer()
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .glassSurface(cornerRadius: 17, tint: .accentColor, strokeOpacity: 0.35)
                                        .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
                                        .listRowSeparator(.hidden)
                                        .listRowBackground(Color.clear)
                                    }
                                }
                                Section {
                                    ForEach(filteredJobs) { job in
                                        JobRow(
                                            job: job,
                                            showDetails: { selectedJob = job },
                                            pause: { store.pause(job) },
                                            resume: { store.resume(job) },
                                            cancel: { store.cancel(job) },
                                            convertToMP4: { store.convertToMP4(job) },
                                            saveToPhotos: { store.saveToPhotos(job) }
                                        )
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 9)
                                            .glassListCard()
                                            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                            .listRowSeparator(.hidden)
                                            .listRowBackground(Color.clear)
                                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                                Button(role: .destructive) { store.remove(job, deleteFile: true) } label: { Label("删除", systemImage: "trash") }
                                                    .disabled(job.isStopping)
                                                if job.phase == .finished, let url = job.outputURL {
                                                    Button { exportItem = SharedFile(url: url) } label: { Label("存到文件", systemImage: "folder.badge.plus") }.tint(.indigo)
                                                    Button { shareItem = SharedFile(url: url) } label: { Label("分享", systemImage: "square.and.arrow.up") }.tint(.blue)
                                                }
                                            }
                                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                                if job.phase == .finished, let url = job.outputURL,
                                                   ["mp4", "mov", "m4v", "mp3", "m4a"].contains(url.pathExtension.lowercased()) {
                                                    Button { playingItem = SharedFile(url: url) } label: { Label("播放", systemImage: "play.fill") }.tint(.green)
                                                } else {
                                                    Button {
                                                        copyToPasteboard(job.sourceURL.absoluteString)
                                                        store.toast = "已复制下载地址"
                                                    } label: { Label("复制地址", systemImage: "doc.on.doc") }.tint(.indigo)
                                                }
                                            }
                                    }
                                } footer: {
                                    Text("成品直接保存在「文件」App › 我的 iPhone › M3U8 Grab 根目录（临时分片放在 Library 工作区，不会混进文件列表）。点任务可看预览并「保存到文件…」存到任意位置。")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .listStyle(.insetGrouped)
                            .liquidGlassListScene()
                        }
                    }
                }
            }
            .navigationTitle("下载")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        if store.resumableCount > 0 {
                            Button { store.resumeAll() } label: { Label("继续全部（\(store.resumableCount)）", systemImage: "play.circle") }
                        }
                        if store.activeCount > 0 {
                            Button { store.pauseAll() } label: { Label("暂停全部", systemImage: "pause.circle") }
                        }
                        Divider()
                        Button { store.clearFinished() } label: { Label("清理已完成任务", systemImage: "trash") }
                        Button { showSettings = true } label: { Label("设置", systemImage: "gearshape") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(item: $selectedJob) { JobDetailSheet(jobID: $0.id, store: store) }
            .sheet(isPresented: $showSettings) { SettingsSheet(store: store) }
            .sheet(item: $shareItem) { ActivityView(items: [$0.url]) }
            .sheet(item: $exportItem) { DocumentExporter(urls: [$0.url]) }
            .sheet(item: $playingItem) { item in
                PlayerSheet(title: item.url.deletingPathExtension().lastPathComponent, url: item.url, referer: nil)
            }
            .overlay(alignment: .bottom) {
                if let toast = store.toast {
                    Text(toast).font(.footnote.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 9)
                        .glassSurface(cornerRadius: 20).padding(.bottom, 18).transition(.opacity)
                        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation { store.toast = nil } } }
                }
            }
        }
        .navigationViewStyle(.stack)
        .liquidGlassScene()
    }

    private var filteredJobs: [DownloadJob] {
        switch filter {
        case .all: return store.jobs
        case .active: return store.jobs.filter { $0.isActive || $0.isConverting || $0.phase == .paused || $0.phase == .failed }
        case .finished: return store.jobs.filter { $0.phase == .finished }
        }
    }

    private var filterBar: some View {
        Picker("筛选", selection: $filter) {
            ForEach(DownloadFilter.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .padding(4)
        .glassSurface(cornerRadius: 17)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.circle").font(.system(size: 52, weight: .light)).foregroundColor(.secondary)
            Text("没有下载任务").font(.headline)
            Text("从「嗅探」里选一个流，或去「工具」手动粘贴 m3u8 地址。")
                .font(.footnote).multilineTextAlignment(.center).foregroundColor(.secondary).padding(.horizontal, 40)
        }
        .padding(.vertical, 28)
        .glassSurface(cornerRadius: 24)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

struct JobRow: View {
    /// DownloadsTab 已观察 Store；这里只读取父视图本次刷新传入的任务快照。
    let job: DownloadJob
    let showDetails: () -> Void
    let pause: () -> Void
    let resume: () -> Void
    let cancel: () -> Void
    let convertToMP4: () -> Void
    let saveToPhotos: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: showDetails) {
                details
            }
            .buttonStyle(.plain)
            .accessibilityHint("查看任务详情")
            actions
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if job.phase == .finished, let url = job.outputURL {
                    VideoThumbnailView(url: url, width: 60, height: 42)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        if job.phase != .finished {
                            Image(systemName: iconName).foregroundColor(iconColor).font(.subheadline)
                        }
                        Text(job.title).font(.subheadline.weight(.medium)).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .layoutPriority(1)
                    }
                    HStack(spacing: 6) {
                        Text(actualFormatBadge).font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill)).clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text(job.statusText).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(.secondary)
            }
            if job.isConverting {
                ProgressView(value: job.conversionProgress ?? 0).progressViewStyle(.linear)
            } else if job.phase == .merging {
                // 合并阶段总字节数已知但耗时不定，用不确定进度条避免看起来卡死。
                ProgressView().progressViewStyle(.linear)
            } else if job.phase.isActive || job.phase == .paused {
                ProgressView(value: job.progress).progressViewStyle(.linear)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    // 分片数、速度、剩余时间合并成一行，数字等宽避免跳动。
                    Text(job.metricsText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(job.phase == .failed ? .red : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .truncationMode(.tail)
                    if let error = job.errorText {
                        Text(error).font(.caption2).foregroundColor(job.phase == .finished ? .orange : .red).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                if job.phase == .finished {
                    Text(job.outputSizeText).font(.caption2.monospacedDigit()).foregroundColor(.secondary).fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var actualFormatBadge: String {
        if let ext = job.outputURL?.pathExtension.lowercased(), !ext.isEmpty { return ext.uppercased() }
        return job.format.displayName
    }

    @ViewBuilder
    private var actions: some View {
        if job.isConverting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在转换 MP4…").font(.caption).foregroundColor(.secondary)
            }
        } else if job.phase.isActive || job.phase == .paused || job.phase == .failed || job.phase == .cancelled {
            HStack(spacing: 12) {
                if job.isStopping {
                    ProgressView().controlSize(.small)
                    Text("正在停止，请稍候…").font(.caption).foregroundColor(.secondary)
                } else if job.phase.isActive {
                    if job.canPause {
                        Button(action: pause) { Label("暂停", systemImage: "pause.fill").frame(minHeight: 32) }
                            .accessibilityLabel("暂停下载")
                    }
                    Button(role: .destructive, action: cancel) { Label("取消", systemImage: "xmark").frame(minHeight: 32) }
                        .accessibilityLabel("取消下载")
                } else {
                    Button(action: resume) {
                        Label(job.phase == .cancelled ? "重新下载" : "继续下载", systemImage: "play.fill").frame(minHeight: 32)
                    }
                    if job.phase == .paused {
                        Button(role: .destructive, action: cancel) { Label("取消", systemImage: "xmark").frame(minHeight: 32) }
                    }
                }
                Spacer(minLength: 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if job.phase == .finished {
            HStack(spacing: 10) {
                if job.isConverting == false, job.canConvertToMP4 {
                    Button(action: convertToMP4) {
                        Label("转 MP4", systemImage: "film").frame(minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if let url = job.outputURL {
                    let isTS = url.pathExtension.lowercased() == "ts"
                    Button {
                        if !isTS { saveToPhotos() }
                    } label: {
                        Label(job.savedToPhotos ? "已存相册" : "存相册", systemImage: "photo.on.rectangle").frame(minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isTS || job.savedToPhotos)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var iconName: String {
        switch job.phase {
        case .queued: return "clock"
        case .fetching: return "antenna.radiowaves.left.and.right"
        case .downloading: return "arrow.down.circle"
        case .merging: return "square.stack.3d.down.right"
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "slash.circle"
        case .paused: return "pause.circle.fill"
        }
    }
    private var iconColor: Color {
        switch job.phase {
        case .finished: return .green
        case .failed: return .red
        case .cancelled, .paused: return .secondary
        default: return .accentColor
        }
    }
}

struct JobDetailSheet: View {
    /// 只订阅 Store，并从其 jobs 快照解析当前任务；详情打开时同样跟随合并后的低频发布。
    let jobID: UUID
    @ObservedObject var store: DownloadStore
    @State private var share: SharedFile?
    @State private var exportURLs: [URL]?
    @State private var showPlayer = false
    @State private var inlinePlayer: AVPlayer?
    @State private var containerStatus: String?
    @Environment(\.dismiss) private var dismiss

    private var job: DownloadJob? {
        store.jobs.first { $0.id == jobID }
    }

    var body: some View {
        NavigationView {
            Group {
                if let job {
                    detailList(for: job)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 38, weight: .light))
                            .foregroundColor(.secondary)
                        Text("任务已移除")
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .liquidGlassScene()
            .navigationTitle("任务详情").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .sheet(item: $share) { ActivityView(items: [$0.url]) }
        .sheet(isPresented: Binding(
            get: { exportURLs != nil },
            set: { if !$0 { exportURLs = nil } }
        )) {
            DocumentExporter(urls: exportURLs ?? [])
        }
        .onDisappear { inlinePlayer?.pause() }
    }

    private func detailList(for job: DownloadJob) -> some View {
        List {
            if job.phase == .finished, let url = job.outputURL {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        if url.pathExtension.lowercased() != "ts" {
                            ZStack {
                                Color.black
                                if let inlinePlayer {
                                    VideoPlayer(player: inlinePlayer)
                                } else {
                                    ProgressView().progressViewStyle(.circular).tint(.white)
                                }
                            }
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .onAppear { setupInlinePlayerIfNeeded(url: url) }
                        } else {
                            HStack(spacing: 12) {
                                VideoThumbnailView(url: url, width: 96, height: 62)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("MPEG-TS 流").font(.subheadline.weight(.semibold))
                                    Text("系统相册不支持直接播放 TS；点下方「转为 MP4」即可在本机生成系统可播的 MP4（不会重新联网下载）。")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        if let containerStatus {
                            Label(containerStatus, systemImage: containerStatus.hasPrefix("✓") ? "checkmark.seal.fill" : "info.circle.fill")
                                .font(.caption2)
                                .foregroundColor(containerStatus.hasPrefix("✓") ? .green : .orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }
            Section("任务") {
                labeled("标题", job.title)
                labeled("来源", job.sourceURL.absoluteString, small: true)
                labeled("格式", job.format.displayName)
                labeled("状态", job.phase.displayName)
                if job.duration > 0 { labeled("时长", formatDuration(job.duration)) }
                if job.totalSegments > 0 { labeled("分片", "\(job.completedSegmentCount)/\(job.totalSegments)") }
                if let summary = job.processingSummary { labeled("封装", summary) }
                if job.phase.isActive || job.phase == .paused || job.phase == .failed {
                    labeled("进度", String(format: "%.1f%%", job.progress * 100))
                    ProgressView(value: job.progress).progressViewStyle(.linear)
                }
                if job.isConverting {
                    let fraction = job.conversionProgress ?? 0
                    labeled("转换为 MP4", String(format: "%.0f%% · 未重新编码", fraction * 100))
                    ProgressView(value: fraction).progressViewStyle(.linear)
                }
                labeled("详情", job.statusText)
                if job.phase == .downloading {
                    labeled("速度 · 剩余", [job.speedText, job.etaText].compactMap { $0 }.joined(separator: " · "))
                }
                if job.phase == .finished { labeled("大小", job.outputSizeText) }
                if let url = job.outputURL { labeled("保存位置", url.lastPathComponent + "（文件 App › 我的 iPhone › M3U8 Grab）", small: true) }
            }
            if let error = job.errorText {
                Section("提示") { Text(error).font(.caption).foregroundColor(.red) }
            }
            Section {
                if job.isStopping {
                    HStack { ProgressView(); Text("正在停止，请稍候…").foregroundColor(.secondary) }
                } else if job.phase.isActive {
                    if job.canPause {
                        Button { store.pause(job) } label: { Label("暂停下载", systemImage: "pause.circle") }
                    }
                    Button(role: .destructive) { store.cancel(job) } label: { Label("取消下载", systemImage: "xmark.circle") }
                } else if job.phase == .failed || job.phase == .cancelled || job.phase == .paused {
                    Button { store.resume(job) } label: { Label(job.phase == .cancelled ? "重新下载" : "继续下载", systemImage: "play.circle") }
                    if job.phase == .paused {
                        Button(role: .destructive) { store.cancel(job) } label: { Label("取消下载", systemImage: "xmark.circle") }
                    }
                }
                if job.phase == .finished, let url = job.outputURL {
                    let ext = url.pathExtension.lowercased()
                    if job.canConvertToMP4 {
                        Button { store.convertToMP4(job) } label: {
                            Label(ext == "ts" ? "将保留的 TS 转为 MP4（本地完成）" : "重新转封装 / 修复为 MP4", systemImage: "film")
                        }
                    }
                    if !job.isConverting {
                        Button {
                            inlinePlayer?.pause()
                            showPlayer = true
                        } label: { Label("全屏沉浸播放", systemImage: "play.rectangle.fill") }
                        .disabled(ext == "ts")

                        Button { store.saveToPhotos(job) } label: {
                            Label(job.savedToPhotos ? "已保存到相册" : "保存到相册", systemImage: "photo.on.rectangle")
                        }
                        .disabled(job.savedToPhotos || ext == "ts" || ext == "mkv")

                        Button { exportURLs = [url] } label: { Label("保存到文件…", systemImage: "folder.badge.plus") }
                        Button { share = SharedFile(url: url) } label: { Label("分享 / 导出到其他 App", systemImage: "square.and.arrow.up") }
                    }
                    Button { openFolderInFiles(Paths.downloads) } label: { Label("在「文件」App 中打开 M3U8 Grab 文件夹", systemImage: "folder") }
                }
                Button(role: .destructive) { store.remove(job, deleteFile: true); dismiss() } label: { Label("删除任务与文件", systemImage: "trash") }
                    .disabled(job.isStopping || job.isConverting)
            }
        }
        .listStyle(.insetGrouped)
        .liquidGlassListScene()
        .fullScreenCover(isPresented: $showPlayer) {
            if let url = job.outputURL {
                PlayerSheet(title: job.title, url: url, referer: nil)
            }
        }
        .task(id: job.outputURL) {
            if let url = job.outputURL, job.phase == .finished {
                let report = await MP4ContainerDoctor.inspect(url)
                if url.pathExtension.lowercased() == "mp4" {
                    containerStatus = report.isDeliverable(expectVideo: true)
                        ? "✓ 系统可播性检测通过（\(report.width)×\(report.height) · \(formatDuration(report.duration))）"
                        : "⚠️ 系统播放器未通过检测（\(report.shortReason)），建议点「重新转封装 / 修复为 MP4」"
                } else {
                    containerStatus = nil
                }
            }
        }
    }

    private func setupInlinePlayerIfNeeded(url: URL) {
        guard inlinePlayer == nil else { return }
        let player = AVPlayer(url: url)
        player.allowsExternalPlayback = true
        inlinePlayer = player
        player.play()
    }

    private func labeled(_ name: String, _ value: String, small: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.caption).foregroundColor(.secondary)
            Text(value).font(small ? .caption2 : .subheadline).textSelection(.enabled).lineLimit(small ? 3 : 2)
        }
        .padding(.vertical, 1)
    }
}

struct SettingsSheet: View {
    @ObservedObject var store: DownloadStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            Form {
                Section {
                    Stepper(value: $store.concurrency, in: 1...16) {
                        HStack { Text("并发分片数"); Spacer(); Text("\(store.concurrency)").foregroundColor(.secondary).monospacedDigit() }
                    }
                    Toggle("下载完成后自动存相册", isOn: $store.autoSaveToPhotos)
                } footer: { Text("默认并发 8。并发越高通常越快，但站点可能限速；遇到 403 或不稳定可降至 2–4。失败分片会在主体下载后以较低并发重试。") }
                Section { Button { openFolderInFiles(Paths.downloads) } label: { Label("在「文件」App 中打开下载目录", systemImage: "folder") } }
            }
            .liquidGlassListScene()
            .navigationTitle("下载设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .liquidGlassScene()
    }
}
