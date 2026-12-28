import Foundation

enum NativeMP4Muxer {
    static func mux(segments: [URL], to output: URL, progress: ((Double) -> Void)? = nil) throws -> NativeMuxReport {
        let started = Date()
        guard !segments.isEmpty else { throw NativeMuxError.noMedia }
        let directory = output.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw NativeMuxError.io(error.localizedDescription)
        }
        let session = DemuxSession(directory: directory)
        for (index, segment) in segments.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            try session.consume(url: segment, label: "分片 \(index + 1)")
            progress?(Double(index + 1) / Double(segments.count))
        }
        return try session.finish(output: output, started: started)
    }
}

private final class PESAccumulator {
    private var data = Data()
    private var active = false

    init(first: Data) {
        data.removeAll(keepingCapacity: true)
        data.append(first)
        active = true
    }

    func append(_ bytes: Data) {
        if active {
            if data.count > 16_000_000 {
                data.removeAll(keepingCapacity: true)
                active = false
                return
            }
            data.append(bytes)
        }
    }

    func finish() -> Data? {
        guard active, !data.isEmpty else { return nil }
        let result = data
        data = Data()
        active = false
        return result
    }
}

private final class TSReader {
    private let handle: FileHandle
    private let name: String
    private var packetIndex = 0
    private var buffer: [UInt8] = []
    private var cursor = 0

    init(url: URL, label: String) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
            name = label
        } catch {
            throw NativeMuxError.io("\(label)：\(error.localizedDescription)")
        }
    }

    deinit { try? handle.close() }

    /// 整块读取后按 188 字节切包。逐包调用 FileHandle 会产生数百万次系统调用，
    /// 对长视频是数量级的退化；缓冲区只保留不足一包的尾部，不随文件增长。
    private func fill() throws -> Bool {
        if cursor > 0 {
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.removeFirst(cursor)
            }
            cursor = 0
        }
        do {
            let chunk = try handle.read(upToCount: 188 * 4096) ?? Data()
            guard !chunk.isEmpty else { return false }
            buffer.append(contentsOf: chunk)
            return true
        } catch {
            throw NativeMuxError.io("\(name)：\(error.localizedDescription)")
        }
    }

    func nextPacket() throws -> Data? {
        while buffer.count - cursor < 188 {
            if !(try fill()) {
                guard buffer.count - cursor == 0 else {
                    throw NativeMuxError.invalidTransportStream("\(name) 末尾存在不完整的 TS 包")
                }
                return nil
            }
        }
        let start = cursor
        cursor += 188
        guard buffer[start] == 0x47 else {
            throw NativeMuxError.invalidTransportStream("\(name) 第 \(packetIndex) 个包缺少 0x47 同步字节")
        }
        packetIndex += 1
        return Data(buffer[start..<(start + 188)])
    }
}

private enum PESTimestamp {
    static func read(_ data: Data, at offset: Int) -> Int64? {
        guard offset >= 0, offset + 5 <= data.count else { return nil }
        // ISO/IEC 13818-1: 3 flag/marker bits, then 15+15+15 timestamp bits.
        let b0 = Int64(data[offset]) & 0x0e
        let b1 = Int64(data[offset + 1])
        let b2 = Int64(data[offset + 2]) & 0xfe
        let b3 = Int64(data[offset + 3])
        let b4 = (Int64(data[offset + 4]) & 0xfe) >> 1
        return (b0 << 29) | (b1 << 22) | (b2 << 14) | (b3 << 7) | b4
    }

    static func payload(in pes: Data) -> (offset: Int, pts: Int64, dts: Int64)? {
        guard pes.count >= 9, pes[0] == 0, pes[1] == 0, pes[2] == 1 else { return nil }
        let flags = (pes[7] >> 6) & 3
        guard flags == 2 || flags == 3 else { return nil }
        let ptsOffset: Int
        switch pes[3] {
        case 0xE0...0xEF: ptsOffset = 9
        case 0xC0...0xDF: ptsOffset = 9
        default: return nil
        }
        guard let pts = read(pes, at: ptsOffset) else { return nil }
        let offset = 9 + Int(pes[8])
        guard offset <= pes.count else { return nil }
        let dts: Int64
        if flags == 3 {
            guard let decodedDTS = read(pes, at: 14) else { return nil }
            dts = decodedDTS
        } else {
            dts = pts
        }
        return (offset, pts, dts)
    }
}

private final class DemuxSession {
    private let directory: URL
    private var video: VideoSampleWriter?
    private var audio: AudioSampleWriter?
    private var videoPID: Int?
    private var audioPID: Int?
    private var pmtPIDs: Set<Int> = []
    private var aacPIDs: Set<Int> = []
    private var accumulators: [Int: PESAccumulator] = [:]

    init(directory: URL) { self.directory = directory }

    func consume(url: URL, label: String) throws {
        let reader = try TSReader(url: url, label: label)
        while let packet = try reader.nextPacket() {
            if packet[1] & 0x80 != 0 || packet[3] & 0xc0 != 0 { continue }
            let pid = (Int(packet[1] & 0x1f) << 8) | Int(packet[2])
            if pid == 0x1fff { continue }
            let adaptation = Int((packet[3] >> 4) & 3)
            guard adaptation == 1 || adaptation == 3 else { continue }
            var start = Int(packet[1] & 0x0f) * 4
            guard start + 4 <= 188 else { continue }
            if adaptation == 3 {
                let length = Int(packet[start])
                start += 1 + length
                guard start <= 188 else { continue }
            }
            guard start < 188 else { continue }
            let unitStart = packet[1] & 0x40 != 0
            if pid == 0 || pmtPIDs.contains(pid) {
                if unitStart { parseTableSection(Data(packet[start..<188]), isPAT: pid == 0) }
                continue
            }
            let payload = Data(packet[start..<188])
            if unitStart {
                if let existing = accumulators[pid], let completed = existing.finish() {
                    try route(completed, pid: pid)
                }
                if payload.count >= 4, payload[0] == 0, payload[1] == 0, payload[2] == 1,
                   (payload[3] >= 0xe0 || (payload[3] >= 0xc0 && payload[3] <= 0xdf)) {
                    accumulators[pid] = PESAccumulator(first: payload)
                } else {
                    accumulators.removeValue(forKey: pid)
                }
            } else if let existing = accumulators[pid] {
                existing.append(payload)
            }
        }
        // 注意：不在每个分片末尾 flush，跨分片边界的 PES 帧保留到下一分片的 unitStart 或整体结束时才完整落盘。
    }

    /// 解析 PAT / PMT（只做基本指针字段处理，识别真正的 AAC ADTS 音频 PID，避免 AC-3 / 私有流误入选）。
    private func parseTableSection(_ raw: Data, isPAT: Bool) {
        guard raw.count > 8 else { return }
        var offset = 0
        if raw[0] & 0x40 != 0 {
            let pointer = Int(raw[0])
            offset = 1 + pointer
        }
        guard offset + 8 < raw.count, raw[offset] == (isPAT ? 0x00 : 0x02) else { return }
        let sectionLength = ((Int(raw[offset + 1]) & 0x0f) << 8) | Int(raw[offset + 2])
        let end = min(raw.count, offset + 3 + sectionLength - 4) // 去掉末尾 CRC32
        guard end > offset + 12 else { return }
        if isPAT {
            var pos = offset + 8
            while pos + 4 <= end {
                let programNumber = (Int(raw[pos]) << 8) | Int(raw[pos + 1])
                let programMapPID = (Int(raw[pos + 2] & 0x1f) << 8) | Int(raw[pos + 3])
                if programNumber != 0 { pmtPIDs.insert(programMapPID) }
                pos += 4
            }
        } else {
            let programInfoLength = ((Int(raw[offset + 10]) & 0x0f) << 8) | Int(raw[offset + 11])
            var pos = offset + 12 + programInfoLength
            while pos + 5 <= end {
                let streamType = raw[pos]
                let elementaryPID = (Int(raw[pos + 1] & 0x1f) << 8) | Int(raw[pos + 2])
                let esInfoLength = (Int(raw[pos + 3] & 0x0f) << 8) | Int(raw[pos + 4])
                if streamType == 0x0f { aacPIDs.insert(elementaryPID) }
                pos += 5 + esInfoLength
            }
        }
    }

    private func flushPending() throws {
        for pid in accumulators.keys.sorted() {
            if let existing = accumulators[pid], let completed = existing.finish() {
                try route(completed, pid: pid)
            }
        }
        accumulators.removeAll()
    }

    private func route(_ pes: Data, pid: Int) throws {
        guard let parsed = PESTimestamp.payload(in: pes), parsed.offset < pes.count else { return }
        let streamID = pes[3]
        let elementary = pes.subdata(in: parsed.offset..<pes.count)
        if streamID >= 0xe0, streamID <= 0xef {
            guard videoPID == nil || videoPID == pid else { return }
            videoPID = pid
            if video == nil { video = try VideoSampleWriter(directory: directory) }
            try video!.append(elementary: elementary, pts: parsed.pts, dts: parsed.dts)
        } else if streamID >= 0xc0, streamID <= 0xdf {
            // PMT 已声明 AAC PID 时只接受 AAC，避免把 MP3/AC-3 喂给 ADTS 解析器后整体报错。
            if !aacPIDs.isEmpty && !aacPIDs.contains(pid) { return }
            guard audioPID == nil || audioPID == pid else { return }
            audioPID = pid
            if audio == nil { audio = try AudioSampleWriter(directory: directory) }
            try audio!.append(elementary: elementary)
        }
    }

    func finish(output: URL, started: Date) throws -> NativeMuxReport {
        try flushPending()
        try video?.finish()
        try audio?.finish()
        var activeTracks: [MP4SampleWriter] = []
        if let videoTrack = video?.output { activeTracks.append(videoTrack) }
        if let audioTrack = audio?.output { activeTracks.append(audioTrack) }
        guard !activeTracks.isEmpty else { throw NativeMuxError.noMedia }
        let finalURL = output.deletingLastPathComponent().appendingPathComponent(".m3u8grab-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: finalURL) }
        do { try Data().write(to: finalURL, options: .atomic) } catch { throw NativeMuxError.io(error.localizedDescription) }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: finalURL)
            defer { try? handle.close() }
            let ftyp = NativeMP4Layout.ftyp(handlers: activeTracks.map(\.handler))
            let movieTimescale: UInt32 = 1000
            // 先写占位 moov 计算精确长度，再把 moov 放在 mdat 前面（faststart），保证 Quick Look 边下边播。
            let placeholderMoov = try NativeMP4Layout.moov(tracks: activeTracks, payloadOffset: 0, movieTimescale: movieTimescale, movieDuration: 0)
            let mdatHeaderSize: UInt64 = 16
            let payloadOffset = UInt64(ftyp.count) + UInt64(placeholderMoov.count) + mdatHeaderSize
            let movieDuration = activeTracks.map { track -> UInt64 in
                let duration = UInt64(max(0, track.totalDuration))
                return (duration * UInt64(movieTimescale) + UInt64(track.timescale) / 2) / UInt64(track.timescale)
            }.max() ?? 0
            let moov = try NativeMP4Layout.moov(tracks: activeTracks, payloadOffset: payloadOffset, movieTimescale: movieTimescale, movieDuration: movieDuration)
            guard moov.count == placeholderMoov.count else { throw NativeMuxError.io("moov 尺寸不稳定") }
            try handle.write(contentsOf: ftyp)
            try handle.write(contentsOf: moov)
            let payloadBytes = activeTracks.reduce(UInt64(0)) { $0 + $1.payloadBytes }
            var mdatHeader = be32(1)
            mdatHeader.append("mdat".data(using: .ascii)!)
            mdatHeader.append(be64(payloadBytes + 16))
            try handle.write(contentsOf: mdatHeader)
            for track in activeTracks {
                try track.closeTemporaryFile()
                let source = try FileHandle(forReadingFrom: track.tempURL)
                defer { try? source.close() }
                var remaining = track.payloadBytes
                while remaining > 0 {
                    guard let chunk = try source.read(upToCount: Int(min(remaining, 1_048_576))), !chunk.isEmpty else {
                        throw NativeMuxError.io("临时样本文件不完整")
                    }
                    try handle.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
            }
            try handle.synchronize()
        } catch let error as NativeMuxError {
            throw error
        } catch {
            throw NativeMuxError.io(error.localizedDescription)
        }
        do {
            if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
            try FileManager.default.moveItem(at: finalURL, to: output)
            let attrs = try FileManager.default.attributesOfItem(atPath: output.path)
            let bytes = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            return NativeMuxReport(videoCodec: video?.codecName ?? "none", audioCodec: audio == nil ? nil : "AAC-LC",
                                   videoSamples: (video?.output)?.samples.count ?? 0, audioSamples: (audio?.output)?.samples.count ?? 0,
                                   bytes: bytes, elapsed: Date().timeIntervalSince(started))
        } catch {
            throw NativeMuxError.io(error.localizedDescription)
        }
    }
}

private final class VideoSampleWriter {
    let output: MP4SampleWriter
    private var codec: String?
    private(set) var codecName = "H.264"
    private var parameterSets: [Data] = []
    private var width = 0
    private var height = 0
    private var previousDTS: Int64?
    private var anchorDTS: Int64?
    private var anchorPTS: Int64?
    private var frameDuration: Int64 = 3_000
    private var pending: (data: Data, pts: Int64, dts: Int64, sync: Bool)?
    private var configWritten = false

    init(directory: URL) throws {
        output = try MP4SampleWriter(temporaryDirectory: directory, trackID: 1, handler: "vide", timescale: 90_000)
    }

    func append(elementary: Data, pts: Int64, dts: Int64) throws {
        let units = VideoUnitSplitter.split(elementary)
        guard !units.isEmpty else { return }
        var sample = Data()
        var isKeyframe = false
        for unit in units {
            guard let first = unit.first else { continue }
            if codec == nil {
                if first & 0x80 != 0 { throw NativeMuxError.unsupported("不支持的起始码单元") }
                if (1...23).contains(first & 0x1f) {
                    codec = "avc1"; codecName = "H.264"
                } else {
                    throw NativeMuxError.unsupported("直接封装仅支持 H.264")
                }
            }
            if codec == "avc1" {
                let type = first & 0x1f
                if type == 9 || type == 12 { continue }
                if type == 7 || type == 8 {
                    if !parameterSets.contains(unit) { parameterSets.append(unit) }
                    if type == 7, width == 0 {
                        if let size = SPSParser.h264Dimensions(unit) { width = size.width; height = size.height }
                    }
                    continue
                }
                guard (1...5).contains(type) || type == 6 else { continue }
                if type == 5 { isKeyframe = true }
            }
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { sample.append(contentsOf: $0) }
            sample.append(unit)
        }
        guard !sample.isEmpty else { return }
        if !configWritten {
            guard isKeyframe, width > 0, height > 0,
                  parameterSets.contains(where: { $0.first.map { $0 & 0x1f == 7 } == true }),
                  parameterSets.contains(where: { $0.first.map { $0 & 0x1f == 8 } == true })
            else {
                if isKeyframe { throw NativeMuxError.unsupported("视频关键帧缺少可解析的 SPS/PPS") }
                return // Wait for the first keyframe/configuration instead of writing undecodable samples.
            }
            output.setVideoConfig(MP4VideoConfig(width: width, height: height, codec: codec!, nalLengthSize: 4, parameterSets: parameterSets))
            configWritten = true
        }
        if anchorDTS == nil { anchorDTS = dts; anchorPTS = pts }
        if let previous = previousDTS {
            let delta = dts - previous
            // A timestamp jump must invoke the system fallback, never silently drop frames.
            guard delta > 0, delta <= 5_400_000 else {
                throw NativeMuxError.unsupported("视频时间戳不连续或顺序异常")
            }
            if let sample = pending {
                try output.append(sample.data, duration: delta, compositionOffset: try compositionOffset(for: sample), sync: sample.sync)
            }
            frameDuration = delta
        }
        // Hold one sample so its duration is the measured DTS delta to the next frame.
        pending = (sample, pts, dts, isKeyframe)
        previousDTS = dts
    }

    func finish() throws {
        guard configWritten, let sample = pending else { throw NativeMuxError.noMedia }
        try output.append(sample.data, duration: frameDuration, compositionOffset: try compositionOffset(for: sample), sync: sample.sync)
        pending = nil
    }

    /// B-frames are decoded out of presentation order: PTS-DTS can be negative.
    /// Anchor both clocks to the first decoded sample so presentation starts at zero.
    private func compositionOffset(for sample: (data: Data, pts: Int64, dts: Int64, sync: Bool)) throws -> Int32 {
        guard let anchorDTS, let anchorPTS else { throw NativeMuxError.noMedia }
        let offset = (sample.pts - anchorPTS) - (sample.dts - anchorDTS)
        guard offset >= Int64(Int32.min), offset <= Int64(Int32.max) else {
            throw NativeMuxError.unsupported("视频合成时间偏移超出范围")
        }
        return Int32(offset)
    }
}

private enum VideoUnitSplitter {
    static func split(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var units: [Data] = []
        var start: Int?
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                var prefix = 0
                if bytes[i + 2] == 1 { prefix = 3 }
                else if i + 3 < bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 { prefix = 4 }
                if prefix > 0 {
                    if let s = start, i > s { units.append(Data(bytes[s..<i])) }
                    i += prefix
                    start = i
                    continue
                }
            }
            i += 1
        }
        if let s = start, s < bytes.count { units.append(Data(bytes[s...] )) }
        return units
    }
}

private final class AudioSampleWriter {
    var output: MP4SampleWriter? { sampleWriter }
    private var sampleWriter: MP4SampleWriter?
    private let directory: URL
    private var buffer = Data()
    private var sampleRate: Int?
    private var channels: Int?
    private var objectType: Int?
    private var configWritten = false

    init(directory: URL) throws {
        self.directory = directory
    }

    func append(elementary: Data) throws {
        buffer.append(elementary)
        try drain(final: false)
    }

    private func drain(final: Bool) throws {
        let bytes = [UInt8](buffer)
        var cursor = 0
        while true {
            while cursor + 7 <= bytes.count, !(bytes[cursor] == 0xff && bytes[cursor + 1] & 0xf6 == 0xf0) { cursor += 1 }
            if cursor + 7 > bytes.count { break }
            let protectionAbsent = bytes[cursor + 1] & 1 == 1
            let header = protectionAbsent ? 7 : 9
            let object = Int((bytes[cursor + 2] >> 6) & 3) + 1
            let rateIndex = Int((bytes[cursor + 2] >> 2) & 0x0f)
            let channelConfiguration = Int(((bytes[cursor + 2] & 1) << 2) | ((bytes[cursor + 3] >> 6) & 3))
            let frameLength = (Int(bytes[cursor + 3] & 3) << 11) | (Int(bytes[cursor + 4]) << 3) | (Int(bytes[cursor + 5]) >> 5)
            guard rateIndex < 13, channelConfiguration > 0, channelConfiguration <= 7, frameLength >= header else {
                if final { break }
                throw NativeMuxError.unsupported("ADTS 帧头无效或使用了不支持的配置")
            }
            guard object == 2 else { throw NativeMuxError.unsupported("ADTS 音频不是 AAC-LC") }
            let rate = AudioSpecificConfig.sampleRate(for: rateIndex)
            guard rate <= 65_535 else { throw NativeMuxError.unsupported("AAC 采样率超过 65535 Hz") }
            let channelCount = channelConfiguration == 7 ? 8 : channelConfiguration
            if cursor + frameLength > bytes.count { break }
            if let oldRate = sampleRate, let oldChannels = channels, oldRate != rate || oldChannels != channelCount {
                throw NativeMuxError.unsupported("音频中途改变了采样率或声道数")
            }
            if sampleWriter == nil {
                sampleRate = rate; channels = channelCount; objectType = object
                let writer = try MP4SampleWriter(temporaryDirectory: directory, trackID: 2, handler: "soun", timescale: UInt32(rate))
                sampleWriter = writer
            }
            if !configWritten {
                let ascBits = (UInt16(object) << 11) | (UInt16(rateIndex) << 7) | (UInt16(channelConfiguration) << 3)
                let asc = Data([UInt8(ascBits >> 8), UInt8(ascBits & 0xff)])
                let esds = AudioSpecificConfig.esds(objectType: object, asc: asc, sampleRate: rate, channels: channelCount)
                sampleWriter!.setAudioConfig(MP4AudioConfig(codec: "mp4a", channels: channelCount, sampleRate: rate, audioObjectType: object, sampleCount: 1024, esds: esds))
                configWritten = true
            }
            try sampleWriter!.append(Data(bytes[(cursor + header)..<(cursor + frameLength)]), duration: 1024, sync: true)
            cursor += frameLength
        }
        if cursor > 0 { buffer = Data(bytes[cursor...]) }
    }

    func finish() throws {
        try drain(final: true)
        guard configWritten, let writer = sampleWriter, !writer.samples.isEmpty else { throw NativeMuxError.noMedia }
        buffer.removeAll(keepingCapacity: false)
    }
}
