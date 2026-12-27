import AppKit
import Darwin
import Testing
@testable import SnapClipCore

/// Compare runs on the same Mac and build configuration. Never publish to the general clipboard.
@Suite("Capture benchmarks", .enabled(if: ProcessInfo.processInfo.environment["SNAPCLIP_BENCHMARK"] == "1"))
struct CaptureBenchmarkTests {
    @MainActor
    @Test("4K bursts and a sparse recording")
    func measureCapture() async throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("image.png")
        let png = ImageFixtures.encode([ImageFixtures.gradient(width: 3840, height: 2160)], as: .png)
        try png.write(to: source)
        let reader = StabilityReader()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for tiff in [false, true] {
            var timings: [Double] = []
            for _ in 0..<20 {
                let start = DispatchTime.now().uptimeNanoseconds
                let input = await reader.readCompleteImage(at: source)
                let artifact = try #require(input)
                try autoreleasepool {
                    let image = try MetadataSanitizer.sanitize(artifact.data)
                    let encoded = try #require(PasteboardImageEncoder.encode(
                        data: image.data, contentType: image.contentType, includeTiff: tiff
                    ))
                    let item = NSPasteboardItem()
                    #expect(item.setData(encoded.pngData, forType: .png))
                    if tiff {
                        let bytes = try #require(encoded.tiffData)
                        #expect(item.setData(bytes, forType: .tiff))
                    }
                    let lease = ClipboardLease(board: board, isCurrent: { true })
                    #expect(lease.write(item, options: [.currentHostOnly]))
                }
                timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            report("4K tiff=\(tiff)", timings)
        }

        let movie = dir.appendingPathComponent("recording.mov")
        try await TestFixtures.makeValidMOVFile(at: movie, author: "Synthetic")
        let file = try FileHandle(forWritingTo: movie)
        let end = try file.seekToEnd()
        // Append an mdat box extending to EOF. Only the header needs to be read.
        try file.write(contentsOf: Data([0, 0, 0, 0]) + Data("mdat".utf8))
        try file.truncate(atOffset: end + (2 << 30))
        try file.close()
        let start = DispatchTime.now().uptimeNanoseconds
        try MovieMetadataCleaner.clean(movie)
        report("sparse MOV 2 GiB", [Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6])
    }

    private func report(_ name: String, _ values: [Double]) {
        let times = values.sorted()
        let n = times.count
        let median = (times[(n - 1) / 2] + times[n / 2]) / 2
        let p95 = times[Int(ceil(Double(n) * 0.95)) - 1]
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("benchmark \(name) n=\(n) median_ms=\(median) p95_ms=\(p95) process_peak_bytes=\(usage.ru_maxrss)")
    }
}
