import Foundation

enum NativeMuxError: LocalizedError, Equatable {
    case io(String)
    case invalidTransportStream(String)
    case unsupported(String)
    case noMedia
    case outputTooLarge

    var errorDescription: String? {
        switch self {
        case .io(let message): return "读写分片失败：\(message)"
        case .invalidTransportStream(let message): return "分片不是有效的 MPEG-TS：\(message)"
        case .unsupported(let message): return "无法直接封装此流：\(message)"
        case .noMedia: return "分片内没有可识别的 H.264 视频或 AAC 音频"
        case .outputTooLarge: return "文件超过 4 GB，需要回退到系统转封装"
        }
    }
}

struct NativeMuxReport: Sendable {
    let videoCodec: String
    let audioCodec: String?
    let videoSamples: Int
    let audioSamples: Int
    let bytes: UInt64
    let elapsed: TimeInterval
}

func be16(_ value: Int) -> Data {
    Data([UInt8((value >> 8) & 0xff), UInt8(value & 0xff)])
}

func be32(_ value: UInt32) -> Data {
    var data = Data(count: 4)
    for i in 0..<4 { data[i] = UInt8((value >> UInt32(24 - i * 8)) & 0xff) }
    return data
}

func be64(_ value: UInt64) -> Data {
    var data = Data(count: 8)
    for i in 0..<8 { data[i] = UInt8((value >> UInt64(56 - i * 8)) & 0xff) }
    return data
}

func box(_ type: String, _ body: Data) -> Data {
    var data = be32(UInt32(body.count + 8))
    data.append(type.data(using: .ascii)!)
    data.append(body)
    return data
}

func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ body: Data) -> Data {
    var data = Data([version, UInt8((flags >> 16) & 0xff), UInt8((flags >> 8) & 0xff), UInt8(flags & 0xff)])
    data.append(body)
    return box(type, data)
}

/// Compact call form used while assembling MP4 tables.
func fullBox(_ type: String, _ version: Int, _ flags: Int, _ body: Data) -> Data {
    fullBox(type, version: UInt8(version), flags: UInt32(flags), body)
}

/// Writes samples in decode order to a private temporary file. Nothing is kept in RAM except metadata.
final class MP4SampleWriter {
    struct Sample {
        let duration: UInt32
        let size: UInt32
        let offset: UInt64
        let offsetDelta: Int32
        let sync: Bool
    }

    let trackID: UInt32
    let handler: String
    let timescale: UInt32
    let tempURL: URL
    private let handle: FileHandle
    private(set) var samples: [Sample] = []
    private(set) var payloadBytes: UInt64 = 0
    private var firstPayloadOffset: UInt64?
    private var nextDts: Int64 = 0

    init(temporaryDirectory: URL, trackID: UInt32, handler: String, timescale: UInt32) throws {
        self.trackID = trackID
        self.handler = handler
        self.timescale = timescale
        self.tempURL = temporaryDirectory.appendingPathComponent("m3u8grab-\(UUID().uuidString).samples")
        do {
            try Data().write(to: tempURL, options: .atomic)
            self.handle = try FileHandle(forWritingTo: tempURL)
        } catch {
            throw NativeMuxError.io(error.localizedDescription)
        }
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: tempURL)
    }

    func append(_ data: Data, duration: Int64, compositionOffset: Int32 = 0, sync: Bool) throws {
        guard !data.isEmpty else { return }
        guard data.count <= Int(UInt32.max), duration > 0, duration <= Int64(UInt32.max) else {
            throw NativeMuxError.unsupported("样本大小或时长超出范围")
        }
        let offset: UInt64
        if let first = firstPayloadOffset {
            offset = payloadBytes - first
        } else {
            firstPayloadOffset = payloadBytes
            offset = 0
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw NativeMuxError.io(error.localizedDescription)
        }
        // ctts stores each sample's PTS-DTS offset, not a delta between successive PTS values.
        samples.append(Sample(duration: UInt32(duration), size: UInt32(data.count), offset: offset, offsetDelta: compositionOffset, sync: sync))
        payloadBytes += UInt64(data.count)
        nextDts += duration
    }

    var totalDuration: Int64 { samples.reduce(0) { $0 + Int64($1.duration) } }

    /// 与 ctts v0 中使用的非负平移保持一致：配合 elst(media_time) 消除 B 帧起始偏移。
    var compositionPresentationShift: Int64 {
        guard samples.contains(where: { $0.offsetDelta != 0 }) else { return 0 }
        let shift = samples.reduce(Int64(0)) { min($0, Int64($1.offsetDelta)) }
        return max(Int64(0), -shift)
    }

    func closeTemporaryFile() throws {
        do { try handle.synchronize(); try handle.close() } catch { throw NativeMuxError.io(error.localizedDescription) }
    }

    /// `mdatPayloadOffset` is the absolute position of the first byte of the mdat payload.
    func sampleTable(mdatPayloadOffset: UInt64) throws -> Data {
        guard !samples.isEmpty, firstPayloadOffset != nil, timescale > 0 else { throw NativeMuxError.noMedia }
        var sttsEntries: [(count: UInt32, delta: UInt32)] = []
        for sample in samples {
            if let last = sttsEntries.last, last.delta == sample.duration {
                sttsEntries[sttsEntries.count - 1].count += 1
            } else {
                sttsEntries.append((1, sample.duration))
            }
        }
        var stts = Data()
        stts.append(be32(UInt32(sttsEntries.count)))
        for entry in sttsEntries { stts.append(be32(entry.count)); stts.append(be32(entry.delta)) }

        let stssSampleNumbers = samples.enumerated().compactMap { $0.element.sync ? UInt32($0.offset + 1) : nil }
        var stbl = fullBox("stsd", 0, 0, be32(1))
        if handler == "vide" {
            guard let codec = videoConfig else { throw NativeMuxError.unsupported("没有视频解码配置") }
            stbl.append(codec.sampleEntry)
        } else {
            guard let codec = audioConfig else { throw NativeMuxError.unsupported("没有音频解码配置") }
            stbl.append(codec.sampleEntry)
        }
        stbl.append(fullBox("stts", 0, 0, stts))

        if samples.contains(where: { $0.offsetDelta != 0 }) {
            // Keep composition offsets unsigned (ctts v0) for broad player support.
            // A uniform presentation shift changes no frame spacing or audio sync.
            let shift = samples.reduce(Int64(0)) { min($0, Int64($1.offsetDelta)) }
            let presentationShift = max(Int64(0), -shift)
            var cttsEntries: [(delta: UInt32, count: UInt32)] = []
            for sample in samples {
                let adjusted = presentationShift + Int64(sample.offsetDelta)
                guard adjusted >= 0, adjusted <= Int64(UInt32.max) else {
                    throw NativeMuxError.unsupported("合成时间偏移超出 MP4 范围")
                }
                let delta = UInt32(adjusted)
                if let last = cttsEntries.last, last.delta == delta {
                    cttsEntries[cttsEntries.count - 1].count += 1
                } else {
                    cttsEntries.append((delta, 1))
                }
            }
            var ctts = Data()
            ctts.append(be32(UInt32(cttsEntries.count)))
            // ISO BMFF: sample_count comes first, then sample_offset.
            for entry in cttsEntries { ctts.append(be32(entry.count)); ctts.append(be32(entry.delta)) }
            stbl.append(fullBox("ctts", version: 0, flags: 0, ctts))
        }
        if handler == "vide" {
            var stss = be32(UInt32(stssSampleNumbers.count))
            for number in stssSampleNumbers { stss.append(be32(number)) }
            stbl.append(fullBox("stss", 0, 0, stss))
        }

        var stsc = be32(1)
        stsc.append(be32(1)); stsc.append(be32(UInt32(samples.count))); stsc.append(be32(1))
        stbl.append(fullBox("stsc", 0, 0, stsc))
        var stsz = be32(0)
        stsz.append(be32(UInt32(samples.count)))
        for sample in samples { stsz.append(be32(sample.size)) }
        stbl.append(fullBox("stsz", 0, 0, stsz))

        var stco = Data()
        stco.append(be32(1))
        let first = mdatPayloadOffset + (firstPayloadOffset ?? 0)
        guard first <= UInt64(UInt32.max) else { throw NativeMuxError.outputTooLarge }
        stco.append(be32(UInt32(first)))
        stbl.append(fullBox("stco", 0, 0, stco))
        // All table boxes must be children of stbl, not appended after a closed box.
        return box("stbl", stbl)
    }

    private(set) var videoConfig: MP4VideoConfig?
    private(set) var audioConfig: MP4AudioConfig?

    func setVideoConfig(_ config: MP4VideoConfig) { videoConfig = config }
    func setAudioConfig(_ config: MP4AudioConfig) { audioConfig = config }
}

struct MP4VideoConfig {
    let width: Int
    let height: Int
    let codec: String
    let nalLengthSize: Int
    let parameterSets: [Data]

    private var avcC: Data {
        let sps = parameterSets.filter { $0.first.map { $0 & 0x1f } == 7 }
        let pps = parameterSets.filter { $0.first.map { $0 & 0x1f } == 8 }
        guard let firstSPS = sps.first, firstSPS.count >= 4 else { return Data() }
        var data = Data([1, firstSPS[1], firstSPS[2], firstSPS[3], 0xff, UInt8(0xe0 | min(sps.count, 31))])
        for set in sps.prefix(31) { data.append(be16(set.count)); data.append(set) }
        data.append(UInt8(min(pps.count, 255)))
        for set in pps.prefix(255) { data.append(be16(set.count)); data.append(set) }
        return data
    }

    private var hvcC: Data {
        let vps = parameterSets.filter { $0.first.map { ($0 >> 1) & 0x3f } == 32 }
        let sps = parameterSets.filter { $0.first.map { ($0 >> 1) & 0x3f } == 33 }
        let pps = parameterSets.filter { $0.first.map { ($0 >> 1) & 0x3f } == 34 }
        guard let first = sps.first, first.count >= 23 else { return Data() }
        var data = Data([1])
        data.append(contentsOf: first[1..<min(first.count, 13)])
        data.append(contentsOf: [0xf0, 0x00, 0xfc, 0xfd, 0xf8, 0xf8, 0x00, 0x00, 0x0f])
        data.append(UInt8((vps.isEmpty ? 0 : 1) + (sps.isEmpty ? 0 : 1) + (pps.isEmpty ? 0 : 1)))
        for (type, sets) in [(UInt8(32), vps), (UInt8(33), sps), (UInt8(34), pps)] where !sets.isEmpty {
            data.append(0x80 | type)
            data.append(be16(sets.count))
            for set in sets { data.append(be16(set.count)); data.append(set) }
        }
        return data
    }

    var sampleEntry: Data {
        var entry = Data(count: 6) // reserved
        entry.append(be16(1)) // data reference index
        entry.append(Data(count: 16)) // pre_defined / reserved / pre_defined[3]
        entry.append(be16(width)); entry.append(be16(height))
        entry.append(be32(0x00480000)); entry.append(be32(0x00480000))
        entry.append(be32(0)); entry.append(be16(1)); entry.append(Data(count: 32))
        entry.append(be16(0x0018)); entry.append(be16(0xffff))
        entry.append(box(codec == "hvc1" ? "hvcC" : "avcC", codec == "hvc1" ? hvcC : avcC))
        return box(codec, entry)
    }
}

struct MP4AudioConfig {
    let codec: String
    let channels: Int
    let sampleRate: Int
    let audioObjectType: Int
    let sampleCount: Int
    let esds: Data

    private var asc: Data {
        if audioObjectType == 5 {
            let freqIndex = AudioSpecificConfig.sampleRateIndex(sampleRate)
            let channelConfig = UInt16(min(max(channels, 1), 7))
            let extensionIndex = AudioSpecificConfig.sampleRateIndex(sampleRate * 2)
            let bits = (UInt32(5) << 27) | (UInt32(freqIndex) << 23) | (UInt32(channelConfig) << 19)
                | (UInt32(5) << 16) | (UInt32(extensionIndex) << 12) | (UInt32(audioObjectType) << 7) | UInt32(sampleRate)
            return Data([UInt8((bits >> 24) & 0xff), UInt8((bits >> 16) & 0xff), UInt8((bits >> 8) & 0xff), UInt8(bits & 0xff)])
        }
        let freqIndex = AudioSpecificConfig.sampleRateIndex(sampleRate)
        let channelConfig = min(max(channels, 1), 7)
        let bits = (UInt16(audioObjectType) << 11) | (UInt16(freqIndex) << 7) | (UInt16(channelConfig) << 3)
        return Data([UInt8(bits >> 8), UInt8(bits & 0xff)])
    }

    var sampleEntry: Data {
        var entry = Data(count: 6)
        entry.append(be16(1))
        entry.append(Data(count: 8))
        entry.append(be16(channels)); entry.append(be16(16)); entry.append(be16(0)); entry.append(be16(0))
        entry.append(be32(UInt32(sampleRate) << 16))
        entry.append(box("esds", esds))
        return box(codec, entry)
    }
}

enum AudioSpecificConfig {
    static func sampleRateIndex(_ rate: Int) -> Int {
        let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        return rates.firstIndex(of: rate) ?? 15
    }

    static func sampleRate(for index: Int) -> Int {
        let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        return rates[index]
    }

    static func parse(_ data: Data) throws -> (objectType: Int, rateIndex: Int, channels: Int, sampleRate: Int, frameLengthFlag: Bool, coreType: Int) {
        struct Bits {
            let bytes: [UInt8]; var cursor = 0
            mutating func read(_ count: Int) -> Int {
                var value = 0
                for _ in 0..<count {
                    value = (value << 1) | Int((bytes[cursor >> 3] >> (7 - (cursor & 7))) & 1)
                    cursor += 1
                }
                return value
            }
        }
        var bits = Bits(bytes: Array(data))
        guard data.count >= 2 else { throw NativeMuxError.unsupported("AAC 配置过短") }
        var type = bits.read(5)
        if type == 31 { type = 32 + bits.read(6) }
        let index = bits.read(4)
        let rate: Int
        if index == 15 {
            guard data.count >= 5 else { throw NativeMuxError.unsupported("AAC 显式采样率不完整") }
            rate = bits.read(24)
        } else {
            guard index < 13 else { throw NativeMuxError.unsupported("AAC 采样率无效") }
            rate = Array([96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350])[index]
        }
        let channels = bits.read(4)
        let coreType = type
        var frameLengthFlag = false
        if type == 5 || type == 29 {
            guard data.count >= 4 else { throw NativeMuxError.unsupported("SBR 配置不完整") }
            let extensionIndex = bits.read(4)
            guard extensionIndex != 15 else { throw NativeMuxError.unsupported("不支持显式 SBR 采样率") }
            type = bits.read(5)
            if type == 31 { type = 32 + bits.read(6) }
        }
        guard type == 2 else { throw NativeMuxError.unsupported("仅支持解码后的 AAC-LC 流") }
        frameLengthFlag = bits.read(1) != 0
        return (type, index, channels, rate, frameLengthFlag, coreType)
    }
}
