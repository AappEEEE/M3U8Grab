import SwiftUI

struct FileBrowserView: View {
    @State private var files: [URL] = []
    @State private var playing: LocalMedia?
    @State private var sharing: SharedFile?
    @State private var exportItem: SharedFile?

    struct LocalMedia: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        List {
            if files.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.system(size: 40, weight: .light))
                        .foregroundColor(.secondary)
                    Text("还没有导出文件")
                        .font(.subheadline.weight(.medium))
                    Text("下载完成的视频会直接保存在这里，并同步出现在「文件」App › 我的 iPhone › M3U8 Grab 中。")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                Section {
                    ForEach(files, id: \.self) { url in
                        Button {
                            if isPlayable(url) {
                                playing = LocalMedia(url: url)
                            } else {
                                exportItem = SharedFile(url: url)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                if isVideoLike(url) {
                                    VideoThumbnailView(url: url, width: 60, height: 42)
                                } else {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.accentColor.opacity(0.14))
                                        Image(systemName: "waveform")
                                            .foregroundColor(.accentColor)
                                    }
                                    .frame(width: 60, height: 42)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                        .foregroundColor(.primary)
                                    Text("\(formatBytes(FileManager.default.fileSize(at: url))) · \(modifiedText(url))")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    exportItem = SharedFile(url: url)
                                } label: {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.subheadline)
                                        .foregroundColor(.accentColor)
                                        .padding(8)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("导出 \(url.lastPathComponent)")
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                try? FileManager.default.removeItem(at: url)
                                reload()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                sharing = SharedFile(url: url)
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                            .tint(.blue)
                            Button {
                                exportItem = SharedFile(url: url)
                            } label: {
                                Label("存到文件", systemImage: "folder.badge.plus")
                            }
                            .tint(.indigo)
                        }
                    }
                } header: {
                    Text("共 \(files.count) 个文件 · 保存在 M3U8 Grab 文件夹")
                } footer: {
                    HStack {
                        Button {
                            openFolderInFiles(Paths.downloads)
                        } label: {
                            Label("在「文件」App 中打开", systemImage: "folder")
                                .font(.footnote.weight(.medium))
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .liquidGlassListScene()
        .navigationTitle("本地文件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .sheet(item: $playing) { media in
            PlayerSheet(title: media.url.deletingPathExtension().lastPathComponent, url: media.url, referer: nil)
        }
        .sheet(item: $sharing) { item in
            ActivityView(items: [item.url])
        }
        .sheet(item: $exportItem) { item in
            DocumentExporter(urls: [item.url])
        }
    }

    private func isVideoLike(_ url: URL) -> Bool {
        ["mp4", "ts", "mov", "m4v", "mkv"].contains(url.pathExtension.lowercased())
    }

    private func isPlayable(_ url: URL) -> Bool {
        ["mp4", "ts", "mov", "m4v", "mp3", "m4a"].contains(url.pathExtension.lowercased())
    }

    private func modifiedText(_ url: URL) -> String {
        guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return ""
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private func reload() {
        Paths.migrateLegacyStorageIfNeeded()
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: Paths.downloads,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let regularFiles = contents.filter { url in
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            return !isDir.boolValue && url.lastPathComponent != "state.json"
        }
        files = regularFiles.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return l > r
        }
        ThumbnailCache.pruneOrphans(existingURLs: files)
    }
}
