import Foundation

// Cross-platform smoke runner for the dependency-free muxing core.
// Usage: NativeMuxSmoke OUTPUT INPUT.ts [INPUT.ts ...]
@main
struct NativeMuxSmoke {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else {
            fputs("usage: NativeMuxSmoke OUTPUT INPUT.ts [INPUT.ts ...]\n", stderr)
            exit(64)
        }
        let output = URL(fileURLWithPath: args[0])
        let inputs = args.dropFirst().map { URL(fileURLWithPath: $0) }
        do {
            let report = try NativeMP4Muxer.mux(segments: inputs, to: output)
            let audio = report.audioCodec ?? "none"
            print("native mux ok: video=\(report.videoCodec) audio=\(audio) videoSamples=\(report.videoSamples) audioSamples=\(report.audioSamples) bytes=\(report.bytes) seconds=\(String(format: "%.3f", report.elapsed))")
        } catch {
            fputs("native mux rejected input: \(error.localizedDescription)\n", stderr)
            exit(65)
        }
    }
}
