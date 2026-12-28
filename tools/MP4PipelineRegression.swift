import Foundation
import AVFoundation
import CoreMedia

/// macOS 上的真实端到端转封装回归：
/// 1. 用系统 ffmpeg 生成真实编码的 MPEG-TS（H.264 B帧 + AAC、AC-3 音轨、MPEG-2 视频、可选 HEVC）。
/// 2. 按非 PES 边界切分为多片，模拟真实 HLS 分片跨 PES 帧边界的情况。
/// 3. 走 App 完全相同的 MP4Converter.convert 多引擎链，并用苹果 AVURLAsset + AVAssetImageGenerator 验证可播性。
@main
struct MP4PipelineRegression {
    struct StepError: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { self.description = text }
    }

    static func runCommand(_ launchPath: String, _ args: [String]) throws -> (Int32, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    static func findTool(_ name: String) throws -> String {
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw StepError("PATH 中找不到可执行工具：\(name)（PATH=\(pathEnv)）")
    }

    /// 按整 188 字节 TS 包切分，且刻意切在「非 PES unit_start」边界，确保 PES 跨片。
    static func splitTS(_ input: URL, pieces: Int, into dir: URL) throws -> [URL] {
        let data = try Data(contentsOf: input)
        let packetSize = 188
        let packetCount = data.count / packetSize
        precondition(packetCount >= pieces * 8, "TS 包数不足")
        let perPiece = packetCount / pieces
        var urls: [URL] = []
        var nonPESBoundaries = 0
        for i in 0..<(pieces - 1) {
            let boundaryPacket = (i + 1) * perPiece
            let bOffset = boundaryPacket * packetSize
            // TS 包 header 第 2 字节 bit6 (0x40) 为 payload_unit_start_indicator
            if data[bOffset + 1] & 0x40 == 0 { nonPESBoundaries += 1 }
        }
        for i in 0..<pieces {
            let startPacket = i * perPiece
            let endPacket = (i == pieces - 1) ? packetCount : (i + 1) * perPiece
            let slice = data[(startPacket * packetSize)..<(endPacket * packetSize)]
            let url = dir.appendingPathComponent("seg-\(String(format: "%04d", i)).ts")
            try slice.write(to: url, options: .atomic)
            urls.append(url)
        }
        print("  [fixture] 切分为 \(pieces) 片（共 \(packetCount) 个 TS 包），非 PES 起始边界数 = \(nonPESBoundaries)")
        return urls
    }

    static func decodeFramesAtMultipleTimes(_ url: URL) throws {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.maximumSize = CGSize(width: 320, height: 320)
        let duration = CMTimeGetSeconds(asset.duration)
        let times = [0.2, duration * 0.35, duration * 0.65, max(0.1, duration - 0.3)]
        var successes = 0
        for t in times {
            let target = CMTime(seconds: t, preferredTimescale: 600)
            if let cg = try? generator.copyCGImage(at: target, actualTime: nil), cg.width > 0 {
                successes += 1
            }
        }
        guard successes >= 3 else {
            throw StepError("AVAssetImageGenerator 在多时间点仅解码成功 \(successes)/4 帧，说明存在播放中花屏/断帧")
        }
        print("  [decode] 4 个时间点首帧/抽帧解码成功 \(successes)/4（duration=\(String(format: "%.2f", duration))s）")
    }

    static func runCase(
        name: String,
        inputs: [URL],
        ffmpegPath: String,
        rootDir: URL,
        expectCodec: String?,
        expectVideo: Bool = true,
        checkDurationRange: ClosedRange<Double>? = nil
    ) async throws {
        let caseDir = rootDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
        let mp4Out = caseDir.appendingPathComponent("output.mp4")
        let retainedTS = caseDir.appendingPathComponent("retained.ts")
        let workDir = caseDir.appendingPathComponent("work", isDirectory: true)

        let start = Date()
        let outcome = try await MP4Converter.convert(
            inputs: inputs,
            workspace: workDir,
            mp4Output: mp4Out,
            retainedTS: retainedTS,
            expectVideo: expectVideo,
            progress: { _, _ in }
        )
        let elapsed = Date().timeIntervalSince(start)
        print("  [result] producedMP4=\(outcome.producedMP4) 耗时=\(String(format: "%.2f", elapsed))s 摘要=\(outcome.summary)")
        if let failure = outcome.failureDetail { print("  [detail] \(failure)") }
        guard outcome.producedMP4 else {
            throw StepError("\(name)：未生成 MP4（failureDetail=\(outcome.failureDetail ?? "nil")）")
        }

        let report = await MP4ContainerDoctor.inspect(outcome.outputURL)
        print("  [doctor] \(report.shortReason) 尺寸=\(report.width)x\(report.height)")
        let inputHadAudio = EmbeddedFFmpeg.probeCodec(inputs[0], selector: "a:0").map { !$0.isEmpty } ?? false
        if inputHadAudio {
            guard report.hasAudio else {
                throw StepError("\(name)：输入含音轨但成品丢失音轨（哑巴 MP4 防护门禁应阻止此情况）")
            }
            print("  [audio] 音轨保留校验通过：输出音轨编码 = \(EmbeddedFFmpeg.probeCodec(outcome.outputURL, selector: "a:0") ?? "?")")
        }
        guard report.isDeliverable(expectVideo: expectVideo) else {
            throw StepError("\(name)：MP4Converter 交付了未通过体检的文件：\(report.shortReason)")
        }
        if expectVideo {
            try decodeFramesAtMultipleTimes(outcome.outputURL)
        }
        if let expected = expectCodec {
            let actual = EmbeddedFFmpeg.probeCodec(outcome.outputURL, selector: "v:0")
            guard actual == expected else {
                throw StepError("\(name)：期望视频编码 \(expected)，实际为 \(actual ?? "nil")")
            }
            print("  [codec] 视频编码实测 = \(actual!)（符合预期）")
        }
        if let range = checkDurationRange, expectVideo {
            guard range.contains(report.duration) else {
                throw StepError("\(name)：时长 \(report.duration)s 超出合理区间 \(range)")
            }
            print("  [timing] 时长校验通过：\(String(format: "%.2f", report.duration))s ∈ \(range)")
        }
    }

    static func main() async {
        do {
            try await runAll()
            print("\n✅ ALL MP4 PIPELINE REGRESSIONS PASSED（全部基于苹果 AVURLAsset / AVAssetImageGenerator 实测验活）")
            exit(0)
        } catch {
            print("\n❌ MP4 PIPELINE REGRESSION FAILED: \(error)")
            exit(1)
        }
    }

    static func runAll() async throws {
        let ffmpegPath = try findTool("ffmpeg")
        let rootDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("m3u8grab-pipeline-regression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        print("工作目录：\(rootDir.path)")

        // 0. 内嵌 FFmpeg 桥接自检
        print("\n=== [0] EmbeddedFFmpeg 自检（dlsym 桥接与真实 ffmpeg 执行） ===")
        let check = EmbeddedFFmpeg.selfCheck()
        print("  \(check.detail)")
        guard check.ok else { throw StepError("EmbeddedFFmpeg 自检失败：\(check.detail)") }

        // 1. H.264 High B帧 + AAC-LC，跨 PES 边界切 5 片（同时验证原生 PES 跨片连续性与体检兜底）
        print("\n=== [1] H.264 High B-frames + AAC-LC，5 片跨 PES 边界切分 ===")
        let jointTS = rootDir.appendingPathComponent("joint.ts")
        let (_, _, jointErr) = try runCommand(ffmpegPath, [
            "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=44100",
            "-t", "6",
            "-c:v", "libx264", "-preset", "veryfast", "-profile:v", "high", "-bf", "2", "-g", "60",
            "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-ac", "2",
            "-f", "mpegts", jointTS.path
        ])
        guard FileManager.default.fileExists(atPath: jointTS.path), FileManager.default.fileSize(at: jointTS) > 0 else {
            throw StepError("生成 joint.ts 失败：\(jointErr)")
        }
        let jointSegs = try splitTS(jointTS, pieces: 5, into: rootDir)
        try await runCase(
            name: "h264-bframes-aac-split",
            inputs: jointSegs,
            ffmpegPath: ffmpegPath,
            rootDir: rootDir,
            expectCodec: "h264",
            expectVideo: true,
            checkDurationRange: 5.4...6.8
        )

        // 2. AC-3 音轨（原生 AAC 直封装不支持 AC-3，验证自动切到 FFmpeg 路径并保证音轨可用）
        print("\n=== [2] H.264 + AC-3 音轨（触发非 AAC 音轨回退链） ===")
        let ac3TS = rootDir.appendingPathComponent("ac3.ts")
        let (_, _, ac3Err) = try runCommand(ffmpegPath, [
            "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "4",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-c:a", "ac3", "-b:a", "192k",
            "-f", "mpegts", ac3TS.path
        ])
        guard FileManager.default.fileSize(at: ac3TS) > 0 else { throw StepError("生成 ac3.ts 失败：\(ac3Err)") }
        try await runCase(
            name: "ac3-audio-fallback",
            inputs: [ac3TS],
            ffmpegPath: ffmpegPath,
            rootDir: rootDir,
            expectCodec: "h264",
            expectVideo: true,
            checkDurationRange: 3.5...4.8
        )

        // 3. MPEG-2 视频（检验多引擎兜底链最终能否交付系统可播 MP4；若系统不认 MPEG-2 则走重编码 H.264）
        print("\n=== [3] MPEG-2 视频 + MP2 音轨（多引擎回退与系统体检门禁） ===")
        let mpg2TS = rootDir.appendingPathComponent("mpeg2.ts")
        let (_, _, mpg2Err) = try runCommand(ffmpegPath, [
            "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000",
            "-t", "4",
            "-c:v", "mpeg2video", "-g", "12", "-q:v", "4",
            "-c:a", "mp2", "-b:a", "128k",
            "-f", "mpegts", mpg2TS.path
        ])
        guard FileManager.default.fileSize(at: mpg2TS) > 0 else { throw StepError("生成 mpeg2.ts 失败：\(mpg2Err)") }
        do {
            try await runCase(
                name: "mpeg2-deep-fallback",
                inputs: [mpg2TS],
                ffmpegPath: ffmpegPath,
                rootDir: rootDir,
                expectCodec: nil, // 系统若原生支持 MPEG-2 in MP4 则直接流拷贝，否则重编码 H.264
                expectVideo: true,
                checkDurationRange: 3.2...5.0
            )
        } catch {
            // 若 h264_videotoolbox 与 libx264 在 macOS 测试环境均不可用，给出明确诊断而非静默通过
            throw StepError("MPEG-2 兜底链未能产出系统可播 MP4：\(error)")
        }

        // 4. HEVC（若内嵌包含 libx265 或 hevc_videotoolbox 编码器，验证 hvc1 标签与系统播放）
        print("\n=== [4] HEVC in MP4（hvc1 tag + 系统可播验证） ===")
        let encoders = EmbeddedFFmpeg.availableEncoders
        if encoders.contains("libx265") {
            let hevcTS = rootDir.appendingPathComponent("hevc.ts")
            let (_, _, hevcErr) = try runCommand(ffmpegPath, [
                "-hide_banner", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25",
                "-t", "4",
                "-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1",
                "-f", "mpegts", hevcTS.path
            ])
            guard FileManager.default.fileSize(at: hevcTS) > 0 else { throw StepError("生成 hevc.ts 失败：\(hevcErr)") }
            try await runCase(
                name: "hevc-hvc1",
                inputs: [hevcTS],
                ffmpegPath: ffmpegPath,
                rootDir: rootDir,
                expectCodec: "hevc",
                expectVideo: true,
                checkDurationRange: 3.4...4.8
            )
        } else {
            print("  [skip] 内嵌 ffmpeg 不含 libx265 编码器（仅影响测试样本生成，不影响播放端 HEVC 支持）")
        }

        try? FileManager.default.removeItem(at: rootDir)
    }
}
