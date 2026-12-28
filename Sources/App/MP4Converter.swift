import Foundation
import AVFoundation
import CoreMedia
import CoreGraphics

#if canImport(ffmpegkit)
import ffmpegkit
#endif

/// 系统视角下的容器体检结果：不看文件名后缀，只看 AVFoundation 认不认、能不能解码出画面。
struct MediaContainerReport: Sendable {
    let isPlayable: Bool
    let hasVideo: Bool
    let hasAudio: Bool
    let duration: Double
    let width: Int
    let height: Int
    let canDecodeFrame: Bool

    /// 交付给用户的 MP4 必须满足的门禁：系统声明可播、有对应媒体轨，且视频能真正解码出首帧。
    func isDeliverable(expectVideo: Bool) -> Bool {
        guard isPlayable, (hasVideo || hasAudio) else { return false }
        if expectVideo {
            return hasVideo && canDecodeFrame
        }
        return true
    }

    var shortReason: String {
        "playable=\(isPlayable) 视频轨=\(hasVideo) 音频轨=\(hasAudio) 首帧解码=\(canDecodeFrame) 时长=\(String(format: "%.2f", duration))s"
    }
}

/// 跨平台（iOS + macOS）容器体检：只依赖 AVFoundation / CoreGraphics，不碰 UIKit，方便 CI 直接实测。
enum MP4ContainerDoctor {
    static func inspect(_ url: URL) async -> MediaContainerReport {
        let size = FileManager.default.fileSize(at: url)
        guard size > 0 else {
            return MediaContainerReport(isPlayable: false, hasVideo: false, hasAudio: false, duration: 0, width: 0, height: 0, canDecodeFrame: false)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var isPlayable = false
        var hasVideo = false
        var hasAudio = false
        var duration: Double = 0
        var width = 0
        var height = 0

        if #available(iOS 16.0, macOS 13.0, tvOS 16.0, *) {
            isPlayable = (try? await asset.load(.isPlayable)) ?? false
            let tracks = (try? await asset.load(.tracks)) ?? []
            let videoTracks = tracks.filter { $0.mediaType == .video }
            hasVideo = !videoTracks.isEmpty
            hasAudio = tracks.contains { $0.mediaType == .audio }
            if let loadedDuration = try? await asset.load(.duration) {
                let seconds = CMTimeGetSeconds(loadedDuration)
                if seconds.isFinite && seconds > 0 { duration = seconds }
            }
            if let firstVideo = videoTracks.first, let natural = try? await firstVideo.load(.naturalSize) {
                width = Int(natural.width.rounded())
                height = Int(natural.height.rounded())
            }
        } else {
            isPlayable = asset.isPlayable
            let tracks = asset.tracks
            let videoTracks = tracks.filter { $0.mediaType == .video }
            hasVideo = !videoTracks.isEmpty
            hasAudio = tracks.contains { $0.mediaType == .audio }
            let seconds = CMTimeGetSeconds(asset.duration)
            if seconds.isFinite && seconds > 0 { duration = seconds }
            if let natural = videoTracks.first.map({ $0.naturalSize }) {
                width = Int(natural.width.rounded())
                height = Int(natural.height.rounded())
            }
        }

        var canDecodeFrame = !hasVideo
        if hasVideo {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            generator.maximumSize = CGSize(width: 640, height: 640)
            let image = try? generator.copyCGImage(at: CMTime.zero, actualTime: nil)
            canDecodeFrame = image != nil
        }

        return MediaContainerReport(
            isPlayable: isPlayable,
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            duration: duration,
            width: width,
            height: height,
            canDecodeFrame: canDecodeFrame
        )
    }
}

struct MP4ConversionOutcome: Sendable {
    let outputURL: URL
    let producedMP4: Bool
    let summary: String
    let failureDetail: String?
}

private enum FFmpegEngineError: LocalizedError {
    case unavailable
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "内嵌 FFmpeg 引擎未链接"
        case .failed(let log): return log
        }
    }
}

/// 持有当前 ffmpeg session 的可取消句柄；任务取消时立即终止正在跑的 ffmpeg。
private final class FFmpegCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    #if canImport(ffmpegkit)
    private var session: FFmpegSession?
    #endif
    private var cancelled = false
    private var lastReported = 0.0

    func attach(_ newSession: Any) {
        #if canImport(ffmpegkit)
        guard let cast = newSession as? FFmpegSession else { return }
        lock.lock()
        session = cast
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { cast.cancel() }
        #endif
    }

    func cancel() {
        lock.lock()
        cancelled = true
        #if canImport(ffmpegkit)
        let current = session
        #endif
        lock.unlock()
        #if canImport(ffmpegkit)
        current?.cancel()
        #endif
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func reportProgress(_ fraction: Double) {
        lock.lock()
        lastReported = max(lastReported, min(0.97, max(0.01, fraction)))
        let value = lastReported
        lock.unlock()
        progressHandler?(value)
    }

    var progressHandler: ((Double) -> Void)?
}

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func enter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// FormatForge 同款内嵌 FFmpeg 引擎封装（`#if canImport` 保护，单测不链接包时也能编译）。
enum EmbeddedFFmpeg {
    static var isAvailable: Bool {
        #if canImport(ffmpegkit)
        return true
        #else
        return false
        #endif
    }

    #if canImport(ffmpegkit)
    private static let encoderCacheLock = NSLock()
    private static var cachedEncoders: Set<String>?

    static var availableEncoders: Set<String> {
        encoderCacheLock.lock()
        defer { encoderCacheLock.unlock() }
        if let cachedEncoders { return cachedEncoders }
        let session = FFmpegKit.executeWithArguments(["-hide_banner", "-encoders"])
        let text = session.getOutput()
        var names = Set<String>()
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 2, let first = tokens[0].first, (first == "V" || first == "A"), tokens[0].contains(".") else { continue }
            names.insert(tokens[1])
        }
        cachedEncoders = names
        return names
    }
    #else
    static var availableEncoders: Set<String> { [] }
    #endif

    static func probeCodec(_ url: URL, selector: String) -> String? {
        #if canImport(ffmpegkit)
        let session = FFprobeKit.executeWithArguments([
            "-v", "error", "-select_streams", selector,
            "-show_entries", "stream=codec_name", "-of", "default=nw=1:nk=1", url.path
        ])
        guard session.getReturnCode()?.isValueSuccess() == true else { return nil }
        // 同时参考 getOutput 与 getLogs，严格只接受纯标识符（排除 "Statistics: ..." 等内部日志）。
        let rawText = session.getOutput() + "\n" + session.getLogs().map { log in log.getMessage() }.joined()
        let candidates: [String] = rawText.components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces) }
            .filter { line in
                guard !line.isEmpty, line.count <= 32 else { return false }
                return line.range(of: "^[a-zA-Z0-9_]+$", options: .regularExpression) != nil
            }
        return candidates.last
        #else
        return nil
        #endif
    }

    static func codecSummary(for url: URL) -> String {
        let video = probeCodec(url, selector: "v:0")?.uppercased()
        let audio = probeCodec(url, selector: "a:0")?.uppercased()
        switch (video, audio) {
        case let (.some(v), .some(a)): return "\(v) + \(a)"
        case let (.some(v), .none): return "\(v)（无音轨）"
        case let (.none, .some(a)): return "音频 \(a)"
        case (.none, .none): return ""
        }
    }

    static func probeDurationSeconds(_ url: URL) -> Double {
        #if canImport(ffmpegkit)
        let session = FFprobeKit.executeWithArguments([
            "-v", "error", "-show_entries", "format=duration",
            "-of", "default=nw=1:nk=1", url.path
        ])
        guard session.getReturnCode()?.isValueSuccess() == true else { return 0 }
        let rawText = session.getOutput() + "\n" + session.getLogs().map { log in log.getMessage() }.joined()
        for line in rawText.components(separatedBy: CharacterSet.newlines) {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            if let value = Double(trimmed), value.isFinite, value > 0 { return value }
        }
        return 0
        #else
        return 0
        #endif
    }

    static func selfCheck() -> (ok: Bool, detail: String) {
        #if canImport(ffmpegkit)
        let versionSession = FFmpegKit.executeWithArguments(["-hide_banner", "-version"])
        let rawOutput: String = versionSession.getOutput()
        let lines = rawOutput.components(separatedBy: CharacterSet.newlines).map { $0.trimmingCharacters(in: CharacterSet.whitespaces) }
        let banner = lines.first(where: { $0.hasPrefix("ffmpeg version") }) ?? (lines.first ?? "")
        guard versionSession.getReturnCode()?.isValueSuccess() == true, !banner.isEmpty else {
            return (false, "ffmpeg -version 未返回成功（returnCode=\(String(describing: versionSession.getReturnCode()))）")
        }
        let versionOutput = banner
        let encoders = availableEncoders
        let hasAAC = encoders.contains("aac")
        return (hasAAC, "\(versionOutput)；aac=\(hasAAC)；可用编码器数=\(encoders.count)")
        #else
        return (false, "未链接 ffmpegkit 包")
        #endif
    }

    static func run(arguments: [String], totalInputBytes: Int64, durationSeconds: Double = 0, progress: (@Sendable (Double) -> Void)?) async throws {
        #if canImport(ffmpegkit)
        let box = FFmpegCancelBox()
        box.progressHandler = progress
        let fullArgs = ["-hide_banner", "-nostdin", "-y", "-loglevel", "warning"] + arguments

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if box.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let gate = ContinuationGate()
                let session = FFmpegKit.executeWithArgumentsAsync(
                    fullArgs,
                    withCompleteCallback: { finished in
                        guard gate.enter() else { return }
                        if box.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        let code = finished.getReturnCode()
                        if code?.isValueSuccess() == true {
                            box.reportProgress(0.97)
                            continuation.resume(returning: ())
                        } else if code?.isValueCancel() == true {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            let log = finished.getAllLogsAsString()
                            let tail = log.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                                .suffix(18)
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                                .joined(separator: " | ")
                            continuation.resume(throwing: FFmpegEngineError.failed(tail.isEmpty ? "FFmpeg 返回非零退出码" : tail))
                        }
                    },
                    withLogCallback: nil,
                    withStatisticsCallback: { statistics in
                        let timeMs = statistics.getTime()
                        if durationSeconds > 0.1, timeMs > 0 {
                            box.reportProgress((timeMs / 1_000.0) / durationSeconds)
                        } else {
                            guard totalInputBytes > 0 else { return }
                            let size = statistics.getSize()
                            if size > 0 {
                                box.reportProgress(Double(size) / Double(totalInputBytes))
                            }
                        }
                    }
                )
                box.attach(session)
            }
        } onCancel: {
            box.cancel()
        }
        try Task.checkCancellation()
        #else
        throw FFmpegEngineError.unavailable
        #endif
    }
}

/// 多引擎 MP4 转换器：FFmpeg 流拷贝优先，配合原生直封装与系统 AVAssetWriter，逐级用系统可播性实测把关。
enum MP4Converter {
    /// 判断文件是否为 MPEG-TS（支持标准 188 字节包和蓝光 192 字节 M2TS 包）。
    static func looksLikeMPEGTS(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024), head.count >= 188 else { return false }
        let bytes = [UInt8](head)
        if bytes[0] == 0x47 && (bytes.count < 377 || bytes[188] == 0x47) { return true }
        if bytes.count > 388, bytes[4] == 0x47, bytes[196] == 0x47 { return true }
        return false
    }

    private static func detachedValue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func removeIfPresent(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func acceptCandidate(_ candidate: URL, expectVideo: Bool, expectAudio: Bool, label: String) async -> (MediaContainerReport, String)? {
        let report = await MP4ContainerDoctor.inspect(candidate)
        // 音轨保护：输入明明有音轨时，绝不允许交付被静默丢掉音轨的“哑巴 MP4”（如 MP2 音轨写进 MP4 后系统不识别）。
        let audioOK = !expectAudio || report.hasAudio
        if report.isDeliverable(expectVideo: expectVideo), audioOK {
            return (report, label)
        }
        removeIfPresent(candidate)
        return nil
    }

    /// 将一组 HLS 分片或单个本地媒体文件转成系统确认可播的 MP4；全失败时返回完整保留的 TS（不丢数据）。
    static func convert(
        inputs: [URL],
        workspace: URL,
        mp4Output: URL,
        retainedTS: URL,
        expectVideo: Bool = true,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> MP4ConversionOutcome {
        guard !inputs.isEmpty else { throw NativeMuxError.noMedia }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        removeIfPresent(mp4Output)
        var failures: [String] = []
        let sourceHasAudio: Bool = {
            guard EmbeddedFFmpeg.isAvailable else { return false }
            if let codec = EmbeddedFFmpeg.probeCodec(inputs[0], selector: "a:0"), !codec.isEmpty { return true }
            return false
        }()

        // 1. 原生直封装（纯 TS → H.264/AAC MP4，不落盘中间 TS，最快）。产出必须过系统体检。
        if looksLikeMPEGTS(inputs[0]) {
            do {
                progress(0.02, "原生直封装 MP4…")
                let nativeTemp = workspace.appendingPathComponent(".native-candidate-\(UUID().uuidString).mp4")
                removeIfPresent(nativeTemp)
                defer { removeIfPresent(nativeTemp) }
                let report = try await detachedValue {
                    try NativeMP4Muxer.mux(segments: inputs, to: nativeTemp, progress: { fraction in
                        progress(0.05 + 0.40 * fraction, "原生直封装 MP4 · \(Int(fraction * 100))%")
                    })
                }
                try Task.checkCancellation()
                progress(0.50, "正在用系统播放器实测封装结果…")
                if await acceptCandidate(nativeTemp, expectVideo: expectVideo, expectAudio: sourceHasAudio, label: "原生直封装") != nil {
                    try FileManager.default.moveItem(at: nativeTemp, to: mp4Output)
                    let codec = EmbeddedFFmpeg.isAvailable ? EmbeddedFFmpeg.codecSummary(for: mp4Output) : report.videoCodec
                    return MP4ConversionOutcome(
                        outputURL: mp4Output,
                        producedMP4: true,
                        summary: "原生直封装 · \(codec.isEmpty ? report.videoCodec : codec) · 已通过系统可播性验证",
                        failureDetail: nil
                    )
                }
                failures.append("原生直封装产物未通过系统可播/首帧解码校验")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                failures.append("原生直封装：\(error.localizedDescription)")
            }
        }

        // 2. 准备单一连续源文件供 FFmpeg / AVAssetWriter 使用（多分片拼为 merged.ts，失败时也直接作为保留 TS 交付）。
        try Task.checkCancellation()
        let streamInput: URL
        if inputs.count == 1 {
            streamInput = inputs[0]
        } else {
            streamInput = retainedTS
            removeIfPresent(retainedTS)
            let mergeFiles = inputs
            progress(0.12, "正在合并 TS 流以进行系统级转封装…")
            try await detachedValue {
                try FileMerger.merge(files: mergeFiles, into: retainedTS)
            }
            try Task.checkCancellation()
        }

        let totalBytes = max(1, FileManager.default.fileSize(at: streamInput))
        let durationSeconds = EmbeddedFFmpeg.probeDurationSeconds(streamInput)
        let inputFormatArgs = looksLikeMPEGTS(streamInput) ? ["-f", "mpegts"] : []
        let vCodec = EmbeddedFFmpeg.isAvailable ? EmbeddedFFmpeg.probeCodec(streamInput, selector: "v:0") : nil
        let videoTagArgs: [String] = (vCodec == "hevc" || vCodec == "h265") ? ["-tag:v", "hvc1"] : []

        // 定义一个本地可取消的后台任务跑同步 AVFoundation 封装。
        func runFFmpegStage(
            _ label: String,
            fractionRange: ClosedRange<Double>,
            extraArgs: [String]
        ) async throws -> MP4ConversionOutcome? {
            guard EmbeddedFFmpeg.isAvailable else { return nil }
            try Task.checkCancellation()
            let candidate = workspace.appendingPathComponent(".ffmpeg-candidate-\(UUID().uuidString).mp4")
            removeIfPresent(candidate)
            progress(fractionRange.lowerBound, "\(label)…")
            do {
                try await EmbeddedFFmpeg.run(
                    arguments: inputFormatArgs + ["-i", streamInput.path] + extraArgs + ["-movflags", "+faststart", "-f", "mp4", candidate.path],
                    totalInputBytes: totalBytes,
                    durationSeconds: durationSeconds
                ) { fraction in
                    let scaled = fractionRange.lowerBound + (fractionRange.upperBound - fractionRange.lowerBound) * fraction
                    progress(scaled, "\(label) · \(Int((fraction * 100).rounded()))%")
                }
                try Task.checkCancellation()
                progress(fractionRange.upperBound, "正在验证 \(label) 产物…")
                if await acceptCandidate(candidate, expectVideo: expectVideo, expectAudio: sourceHasAudio, label: label) != nil {
                    removeIfPresent(mp4Output)
                    try FileManager.default.moveItem(at: candidate, to: mp4Output)
                    let codec = EmbeddedFFmpeg.codecSummary(for: mp4Output)
                    let modeText: String
                    if label.contains("兼容重编码") {
                        modeText = "兼容重编码视频"
                    } else if label.contains("音轨转 AAC") {
                        modeText = "视频无损拷贝 · 音轨转 AAC"
                    } else {
                        modeText = "音视频流拷贝（未重新编码）"
                    }
                    return MP4ConversionOutcome(
                        outputURL: mp4Output,
                        producedMP4: true,
                        summary: "\(label) · \(codec.isEmpty ? "MP4" : codec) · \(modeText)",
                        failureDetail: nil
                    )
                }
                failures.append("\(label)：产物未通过系统可播/首帧校验")
            } catch is CancellationError {
                removeIfPresent(candidate)
                throw CancellationError()
            } catch {
                removeIfPresent(candidate)
                try Task.checkCancellation()
                failures.append("\(label)：\(error.localizedDescription)")
            }
            return nil
        }

        // 2a. FFmpeg 无损流拷贝（moov 前置 +faststart，HEVC 自动打 hvc1 标签）。
        if let outcome = try await runFFmpegStage(
            "FFmpeg 无损转封装",
            fractionRange: 0.20...0.85,
            extraArgs: ["-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn", "-c", "copy"] + videoTagArgs
        ) {
            return outcome
        }

        // 2b. 视频无损拷贝 + 音轨转 AAC（解决 AC-3/MP3/Opus 音轨或封装容器不兼容）。
        if let outcome = try await runFFmpegStage(
            "FFmpeg 转封装（音轨转 AAC）",
            fractionRange: 0.30...0.88,
            extraArgs: ["-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn", "-c:v", "copy", "-c:a", "aac", "-b:a", "192k"] + videoTagArgs
        ) {
            return outcome
        }

        // 3. 系统 AVAssetReader/Writer（Apple 自家封装器，原生 H.264/HEVC 轨道非常稳）。
        do {
            try Task.checkCancellation()
            let systemTemp = workspace.appendingPathComponent(".system-candidate-\(UUID().uuidString).mp4")
            removeIfPresent(systemTemp)
            progress(0.55, "系统兼容引擎转封装…")
            try await detachedValue {
                try Remuxer.remuxToMP4(input: streamInput, output: systemTemp)
            }
            try Task.checkCancellation()
            progress(0.86, "正在验证系统封装产物…")
            if await acceptCandidate(systemTemp, expectVideo: expectVideo, expectAudio: sourceHasAudio, label: "系统兼容封装") != nil {
                removeIfPresent(mp4Output)
                try FileManager.default.moveItem(at: systemTemp, to: mp4Output)
                return MP4ConversionOutcome(
                    outputURL: mp4Output,
                    producedMP4: true,
                    summary: "系统兼容封装 · 已通过系统可播性验证",
                    failureDetail: nil
                )
            }
            removeIfPresent(systemTemp)
            failures.append("系统兼容封装：产物未通过系统可播校验")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            failures.append("系统兼容封装：\(error.localizedDescription)")
        }

        // 4. 终极兜底：FFmpeg 重编码视频为系统可解码格式 + AAC 音轨（处理 MPEG-2 / VC-1 / 非标准流）。
        if EmbeddedFFmpeg.isAvailable {
            let encoders = EmbeddedFFmpeg.availableEncoders
            let videoCodecArgs: [String]
            if encoders.contains("h264_videotoolbox") {
                videoCodecArgs = ["-c:v", "h264_videotoolbox", "-b:v", "5M", "-tag:v", "avc1"]
            } else if encoders.contains("libx264") {
                videoCodecArgs = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-tag:v", "avc1"]
            } else {
                videoCodecArgs = ["-c:v", "mpeg4", "-q:v", "3"]
            }
            if let outcome = try await runFFmpegStage(
                "FFmpeg 兼容重编码 MP4",
                fractionRange: 0.35...0.96,
                extraArgs: ["-map", "0:v:0?", "-map", "0:a:0?", "-sn", "-dn"] + videoCodecArgs + ["-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"]
            ) {
                return outcome
            }
        }

        // 5. 所有引擎均未通过系统体检：绝不交付打不开的假 MP4，完整保留 TS 并说明原因。
        try Task.checkCancellation()
        if streamInput != retainedTS {
            removeIfPresent(retainedTS)
            do {
                try FileManager.default.copyItem(at: streamInput, to: retainedTS)
            } catch {
                try FileManager.default.moveItem(at: streamInput, to: retainedTS)
            }
        }
        progress(1, "已保留完整 TS")
        let detail = failures.joined(separator: "；")
        return MP4ConversionOutcome(
            outputURL: retainedTS,
            producedMP4: false,
            summary: "已保留完整 TS（可点「转 MP4」重试或用其他工具播放）",
            failureDetail: detail
        )
    }

    /// 供应用内对已交付的单个文件（保留的 TS、直链下载的 TS/MP4 等）做修复或转封装，结果写到新的临时 MP4。
    static func convertFile(
        input: URL,
        workspace: URL,
        expectVideo: Bool = true,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> MP4ConversionOutcome {
        let mp4Out = workspace.appendingPathComponent("converted.mp4")
        let retained = workspace.appendingPathComponent("retained.ts")
        return try await convert(
            inputs: [input],
            workspace: workspace,
            mp4Output: mp4Out,
            retainedTS: retained,
            expectVideo: expectVideo,
            progress: progress
        )
    }
}
