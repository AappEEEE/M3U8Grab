import Foundation

@main
struct FileMergerRegression {
    static func main() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("file-merger-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }

        let first = directory.appendingPathComponent("a.ts")
        let second = directory.appendingPathComponent("b.ts")
        let output = directory.appendingPathComponent("assembled.ts")
        let firstBytes = Data((0...255).map(UInt8.init))
        let secondBytes = Data(repeating: 0xA5, count: 1_048_577)
        try firstBytes.write(to: first)
        try secondBytes.write(to: second)

        try FileMerger.merge(files: [first, second], into: output)
        let mergedFirst = try Data(contentsOf: output)
        precondition(mergedFirst == firstBytes + secondBytes)

        try Data("old".utf8).write(to: output)
        try FileMerger.merge(files: [second, first], into: output)
        let mergedSecond = try Data(contentsOf: output)
        precondition(mergedSecond == secondBytes + firstBytes)

        let failedOutput = directory.appendingPathComponent("failed.ts")
        do {
            try FileMerger.merge(files: [first, directory.appendingPathComponent("missing.ts")], into: failedOutput)
            preconditionFailure("missing segment must fail")
        } catch is CocoaError {
            // Expected: the missing source fails before a partial target is installed.
        }
        precondition(!manager.fileExists(atPath: failedOutput.path))
        let leftovers = try manager.contentsOfDirectory(atPath: directory.path).filter { $0.contains("partial-") }
        precondition(leftovers.isEmpty, "partial files left behind: \(leftovers)")
        print("PASS: exact merge, atomic replacement, missing-segment rollback")
    }
}
