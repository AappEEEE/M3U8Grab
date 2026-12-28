import Foundation

enum NativeMP4Layout {
    private static let matrix: [UInt32] = [
        0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000
    ]

    private static func matrixData() -> Data {
        matrix.reduce(into: Data()) { $0.append(be32($1)) }
    }

    static func ftyp(handlers: [String]) -> Data {
        var body = "isom".data(using: .ascii)!
        body.append(be32(512))
        for brand in ["isom", "iso2", "avc1", "mp41"] { body.append(brand.data(using: .ascii)!) }
        return box("ftyp", body)
    }

    static func moov(tracks: [MP4SampleWriter], payloadOffset: UInt64, movieTimescale: UInt32, movieDuration: UInt64) throws -> Data {
        guard movieDuration <= UInt64(UInt32.max) else { throw NativeMuxError.outputTooLarge }
        var header = Data()
        header.append(be32(0)); header.append(be32(0))
        header.append(be32(movieTimescale)); header.append(be32(UInt32(movieDuration)))
        header.append(be32(0x0001_0000)); header.append(be16(0x0100))
        header.append(Data(count: 10))
        header.append(matrixData())
        header.append(Data(count: 24))
        header.append(be32(UInt32((tracks.map(\.trackID).max() ?? 0) + 1)))
        var body = fullBox("mvhd", 0, 0, header)
        var runningOffset = payloadOffset
        for track in tracks {
            let duration = (UInt64(max(0, track.totalDuration)) * UInt64(movieTimescale) + UInt64(track.timescale) / 2) / UInt64(track.timescale)
            body.append(try trak(track, movieTimescale: movieTimescale, movieDuration: duration, payloadOffset: runningOffset))
            runningOffset += track.payloadBytes
        }
        return box("moov", body)
    }

    private static func trak(_ track: MP4SampleWriter, movieTimescale: UInt32, movieDuration: UInt64, payloadOffset: UInt64) throws -> Data {
        guard movieDuration <= UInt64(UInt32.max), track.totalDuration <= Int64(UInt32.max) else { throw NativeMuxError.outputTooLarge }
        let isVideo = track.handler == "vide"
        let width: Int
        let height: Int
        if isVideo, let config = track.videoConfig {
            width = config.width; height = config.height
        } else {
            width = 0; height = 0
        }
        var tkhd = Data()
        tkhd.append(be32(0)); tkhd.append(be32(0))
        tkhd.append(be32(track.trackID)); tkhd.append(be32(0)); tkhd.append(be32(UInt32(movieDuration)))
        tkhd.append(Data(count: 8))
        tkhd.append(be16(0)); tkhd.append(be16(0)); tkhd.append(be16(isVideo ? 0 : 0x0100)); tkhd.append(be16(0))
        tkhd.append(matrixData())
        tkhd.append(be32(UInt32(width) << 16)); tkhd.append(be32(UInt32(height) << 16))

        var mdhd = Data()
        mdhd.append(be32(0)); mdhd.append(be32(0))
        mdhd.append(be32(track.timescale)); mdhd.append(be32(UInt32(track.totalDuration)))
        mdhd.append(be16(0x55c4)); mdhd.append(be16(0))

        let handlerName = isVideo ? "VideoHandler\u{0}" : "SoundHandler\u{0}"
        var hdlr = be32(0)
        hdlr.append(track.handler.data(using: .ascii)!)
        hdlr.append(Data(count: 12))
        hdlr.append(handlerName.data(using: .utf8)!)

        let mediaHeader: Data
        if isVideo {
            mediaHeader = fullBox("vmhd", 0, 1, Data(count: 8))
        } else {
            mediaHeader = fullBox("smhd", 0, 0, Data(count: 4))
        }
        let dinf = box("dinf", fullBox("dref", 0, 0, be32(1) + fullBox("url ", 0, 1, Data())))
        let stbl = try track.sampleTable(mdatPayloadOffset: payloadOffset)
        let minf = box("minf", mediaHeader + dinf + stbl)
        let mdia = box("mdia", fullBox("mdhd", 0, 0, mdhd) + fullBox("hdlr", 0, 0, hdlr) + minf)
        var editBoxes = Data()
        let shift = track.compositionPresentationShift
        if shift > 0, shift <= Int64(Int32.max) {
            let totalUnits: UInt64 = UInt64(max(Int64(0), track.totalDuration - shift))
            let scale = UInt64(track.timescale)
            let numerator: UInt64 = totalUnits * UInt64(movieTimescale)
            let segmentDuration: UInt64 = (numerator + scale / 2) / scale
            var elst = be32(1)
            elst.append(be32(UInt32(segmentDuration)))
            elst.append(be32(UInt32(shift)))
            editBoxes = box("edts", fullBox("elst", 0, 0, elst))
        }
        return box("trak", fullBox("tkhd", 0, 7, tkhd) + editBoxes + mdia)
    }
}

extension AudioSpecificConfig {
    private static func descriptor(_ tag: UInt8, _ payload: Data) -> Data {
        var length = payload.count
        var encoded: [UInt8] = [UInt8(length & 0x7f)]
        length >>= 7
        while length > 0 {
            encoded.insert(UInt8((length & 0x7f) | 0x80), at: 0)
            length >>= 7
        }
        return Data([tag] + encoded) + payload
    }

    static func esds(objectType: Int, asc: Data, sampleRate: Int, channels: Int) -> Data {
        let ascInfo = descriptor(0x05, asc)
        var decoderConfig = Data([0x40, 0x15, 0, 0, 0])
        decoderConfig.append(be32(0)); decoderConfig.append(be32(0))
        decoderConfig.append(ascInfo)
        let sl = descriptor(0x06, Data([2]))
        var es = Data()
        es.append(be16(1)); es.append(0)
        es.append(descriptor(0x04, decoderConfig))
        es.append(sl)
        return Data(count: 4) + descriptor(0x03, es)
    }
}

enum SPSParser {
    private struct BitReader {
        let bytes: [UInt8]
        var cursor = 0
        var bitCount: Int { bytes.count * 8 }

        mutating func bit() -> UInt32? {
            guard cursor < bitCount else { return nil }
            let value = UInt32((bytes[cursor >> 3] >> (7 - (cursor & 7))) & 1)
            cursor += 1
            return value
        }

        mutating func bits(_ count: Int) -> UInt32? {
            var value: UInt32 = 0
            for _ in 0..<count {
                guard let next = bit() else { return nil }
                value = (value << 1) | next
            }
            return value
        }

        mutating func unsignedExpGolomb() -> UInt32? {
            var leading = 0
            while let next = bit(), next == 0 {
                leading += 1
                if leading > 31 { return nil }
            }
            guard leading <= 31 else { return nil }
            guard let rest = bits(leading) else { return nil }
            return ((UInt32(1) << leading) - 1) + rest
        }

        mutating func signedExpGolomb() -> Int? {
            guard let code = unsignedExpGolomb() else { return nil }
            let magnitude = Int(code >> 1)
            return code & 1 == 1 ? magnitude + 1 : -magnitude
        }
    }

    private static func rbsp(_ nal: Data) -> [UInt8] {
        let input = [UInt8](nal)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var zeros = 0
        for byte in input {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            output.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return output
    }

    static func h264Dimensions(_ nal: Data) -> (width: Int, height: Int)? {
        guard nal.count >= 4 else { return nil }
        var r = BitReader(bytes: rbsp(nal))
        guard r.bits(8) != nil, let profile = r.bits(8), r.bits(8) != nil, r.bits(8) != nil,
              r.unsignedExpGolomb() != nil else { return nil }
        var chromaFormat: UInt32 = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = r.unsignedExpGolomb() else { return nil }
            chromaFormat = chroma
            if chroma == 3, r.bit() == nil { return nil }
            guard r.unsignedExpGolomb() != nil, r.unsignedExpGolomb() != nil, r.bit() != nil else { return nil }
            guard let scaling = r.bit() else { return nil }
            if scaling == 1 {
                let count = chroma == 3 ? 12 : 8
                for index in 0..<count {
                    guard let present = r.bit() else { return nil }
                    if present == 1 {
                        let size = index < 6 ? 16 : 64
                        var last: Int = 8
                        var next: Int = 8
                        for _ in 0..<size {
                            if next != 0 {
                                guard let delta = r.signedExpGolomb() else { return nil }
                                next = (last + delta + 256) % 256
                            }
                            if next != 0 { last = next }
                        }
                    }
                }
            }
        }
        guard r.unsignedExpGolomb() != nil, let poc = r.unsignedExpGolomb() else { return nil }
        if poc == 0 {
            guard r.unsignedExpGolomb() != nil else { return nil }
        } else if poc == 1 {
            guard r.bit() != nil, r.signedExpGolomb() != nil, r.signedExpGolomb() != nil else { return nil }
            guard let count = r.unsignedExpGolomb() else { return nil }
            for _ in 0..<count { guard r.signedExpGolomb() != nil else { return nil } }
        }
        guard r.unsignedExpGolomb() != nil, r.bit() != nil,
              let widthMbs = r.unsignedExpGolomb(), let heightMap = r.unsignedExpGolomb(),
              let frameMbsOnly = r.bit() else { return nil }
        if frameMbsOnly == 0, r.bit() == nil { return nil }
        guard r.bit() != nil, let cropFlag = r.bit() else { return nil }
        var crop = [UInt32](repeating: 0, count: 4)
        if cropFlag == 1 {
            for i in 0..<4 { guard let value = r.unsignedExpGolomb() else { return nil }; crop[i] = value }
        }
        let subWidth = (chromaFormat == 1 || chromaFormat == 2) ? 2 : 1
        let subHeight = chromaFormat == 1 ? 2 : 1
        let width = (Int(widthMbs) + 1) * 16 - Int(crop[0] + crop[1]) * subWidth
        let frameHeight = (2 - Int(frameMbsOnly)) * (Int(heightMap) + 1)
        let height = frameHeight * 16 - Int(crop[2] + crop[3]) * subHeight
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }
}
