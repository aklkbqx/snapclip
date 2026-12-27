import AVFoundation
import Foundation
import Testing
@testable import SnapClipCore

@Suite("MovieMetadataCleaner")
struct MovieMetadataCleanerTests {
    private static let author = "ReplayKitRecording"
    private static let staged = "Screen Recording 2026-01-31 at 09.41.00.mov"

    private func withRecording(_ body: (_ root: URL, _ movie: URL) async throws -> Void) async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent(Self.staged)
        try await TestFixtures.makeValidMOVFile(at: movie, author: Self.author)
        try await body(root, movie)
    }

    private func planned(_ url: URL) throws -> [MovieMetadataCleaner.Patch] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try MovieMetadataCleaner.plan(handle)
    }

    private func box(_ type: String, _ payload: Data = Data()) -> Data {
        var size = UInt32(payload.count + 8).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + Data(type.utf8) + payload
    }

    /// Compressed samples of every track, in order.
    private func samples(_ url: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: url)
        var result: [Data] = []
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            #expect(reader.startReading())
            while let sample = output.copyNextSampleBuffer() {
                if let block = sample.dataBuffer { result.append(try block.dataBytes()) }
            }
            #expect(reader.status == .completed)
        }
        return result
    }

    @Test("Author, creation time, and screenshot attributes are gone")
    func removesMetadata() async throws {
        try await withRecording { _, movie in
            #expect(ImageFixtures.setExtendedAttribute("com.apple.metadata:kMDItemIsScreenCapture", on: movie))
            #expect(try Data(contentsOf: movie).range(of: Data(Self.author.utf8)) != nil)

            try MovieMetadataCleaner.clean(movie)

            #expect(try Data(contentsOf: movie).range(of: Data(Self.author.utf8)) == nil)
            #expect(Set(ImageFixtures.extendedAttributes(of: movie)).isSubset(of: ["com.apple.provenance"]))
            let asset = AVURLAsset(url: movie)
            #expect(try await asset.load(.metadata).isEmpty)
            // The header stores seconds since 1904, so a cleared time reads as nil or as 1904.
            if let date = try await asset.load(.creationDate)?.load(.dateValue) {
                #expect(date < Date(timeIntervalSince1970: 0))
            }
            #expect(try planned(movie).isEmpty)
        }
    }

    @Test("Samples and file size do not change, and the recording still plays")
    func keepsSamples() async throws {
        try await withRecording { _, movie in
            let before = try await samples(movie)
            let originalBytes = try Data(contentsOf: movie)
            let patches = try planned(movie)

            try MovieMetadataCleaner.clean(movie)

            #expect(!before.isEmpty)
            #expect(try await samples(movie) == before)
            #expect(try await AVURLAsset(url: movie).load(.isPlayable))
            var expected = originalBytes
            for patch in patches {
                let start = Int(patch.offset)
                expected.replaceSubrange(start..<(start + patch.bytes.count), with: patch.bytes)
            }
            let cleaned = try Data(contentsOf: movie)
            #expect(cleaned.count == originalBytes.count)
            #expect(cleaned == expected)
        }
    }

    @Test("A clean that stopped after any write can be finished by the next one")
    func resumesPartialClean() async throws {
        try await withRecording { root, movie in
            let patches = try planned(movie)
            let original = try Data(contentsOf: movie)
            #expect(patches.count > 2)
            for stop in 0...patches.count {
                var bytes = original
                for patch in patches.prefix(stop) {
                    let start = Int(patch.offset)
                    bytes.replaceSubrange(start..<(start + patch.bytes.count), with: patch.bytes)
                }
                let partial = root.appendingPathComponent("partial-\(stop).mov")
                try bytes.write(to: partial)
                #expect(try await AVURLAsset(url: partial).load(.isPlayable))
                try MovieMetadataCleaner.clean(partial)
                #expect(try Data(contentsOf: partial).range(of: Data(Self.author.utf8)) == nil)
            }
        }
    }

    @Test("A cleaned copy leaves the original alone and does not keep its dates", arguments: ["mov", "MP4"])
    func cleansCopy(fileExtension: String) async throws {
        try await withRecording { root, recording in
            let fm = FileManager.default
            let movie = root.appendingPathComponent("trip.\(fileExtension)")
            try fm.moveItem(at: recording, to: movie)
            let recorded = Date(timeIntervalSince1970: 1_600_000_000)
            // A locked, read-only original must still give a usable copy.
            try fm.setAttributes([.creationDate: recorded, .modificationDate: recorded, .posixPermissions: 0o444],
                                 ofItemAtPath: movie.path)
            try fm.setAttributes([.immutable: true], ofItemAtPath: movie.path)
            defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: movie.path) }
            let original = try Data(contentsOf: movie)
            let originalSamples = try await samples(movie)

            let beside = try MediaCleaner().clean(movie, placement: .besideOriginal, naming: .original)
            #expect(beside.lastPathComponent == "trip-clean.\(fileExtension.lowercased())")
            let folder = root.appendingPathComponent("out")
            let neutral = try MediaCleaner().clean(movie, placement: .directory(folder), naming: .neutral)
            #expect(neutral.lastPathComponent.hasPrefix("video-"))

            #expect(try Data(contentsOf: movie) == original)
            for copy in [beside, neutral] {
                #expect(try Data(contentsOf: copy).range(of: Data(Self.author.utf8)) == nil)
                #expect(try await samples(copy) == originalSamples)
                let dates = try copy.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                #expect(try #require(dates.creationDate) > recorded.addingTimeInterval(60))
                #expect(try #require(dates.contentModificationDate) > recorded.addingTimeInterval(60))
            }
        }
    }

    @Test("In-place cleaning changes the video itself")
    func cleansInPlace() async throws {
        try await withRecording { root, movie in
            let output = try MediaCleaner().clean(movie, placement: .inPlace, naming: .neutral)
            #expect(output.lastPathComponent == Self.staged)
            #expect(try planned(movie).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [Self.staged])
        }
    }

    @Test("A video that cannot be cleaned leaves no copy and is not changed")
    func failedCleanLeavesNothing() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("bad.mov")
        let bytes = box("ftyp") + box("what", Data(count: 8))
        try bytes.write(to: movie)
        for placement in [MediaCleaner.Placement.besideOriginal, .inPlace] {
            #expect(throws: MovieCleanerError.self) {
                try MediaCleaner().clean(movie, placement: placement, naming: .original)
            }
        }
        #expect(try Data(contentsOf: movie) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["bad.mov"])
    }

    @Test("Handles 64-bit box sizes and 64-bit times")
    func handlesLargeForms() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("large.mov")
        let times = Data([1, 0, 0, 0]) + Data(repeating: 0xAB, count: 16) + Data(repeating: 0xCD, count: 12)
        let media = Data([0, 0, 0, 1]) + Data("mdat".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 20]) + Data(repeating: 0xEE, count: 4)
        let head = box("ftyp", Data("qt  ".utf8)) + media
        try (head + box("moov", box("mvhd", times))).write(to: movie)

        try MovieMetadataCleaner.clean(movie)

        let cleared = Data([1, 0, 0, 0]) + Data(count: 16) + Data(repeating: 0xCD, count: 12)
        #expect(try Data(contentsOf: movie) == head + box("moov", box("mvhd", cleared)))
    }

    @Test("A structure that is damaged or not known is refused before anything is written")
    func refusesUnknownStructures() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let header = box("mvhd", Data([0, 0, 0, 0]) + Data(repeating: 0xAB, count: 20))
        let timecode = box("hdlr", Data(count: 8) + Data("tmcd".utf8) + Data(count: 12))
        let cases: [String: Data] = [
            "no movie header": box("ftyp"),
            "two movie headers": box("moov", header) + box("moov", header),
            "fragment": box("moov", header) + box("moof"),
            "unknown box": box("moov", header + box("gps ", Data("13.7,100.5".utf8))),
            "timecode track": box("moov", header + box("trak", box("mdia", timecode))),
            "box longer than its parent": box("moov", header + Data([0, 0, 1, 0]) + Data("trak".utf8)),
            "cut off file": Data(box("moov", header).dropLast(4)),
            "short time box": box("moov", box("mvhd", Data([0, 0, 0, 0, 1]))),
            "empty file": Data()
        ]
        for (name, bytes) in cases {
            let movie = root.appendingPathComponent("case.mov")
            try bytes.write(to: movie)
            #expect(throws: MovieCleanerError.self, "\(name)") { try MovieMetadataCleaner.clean(movie) }
            #expect(try Data(contentsOf: movie) == bytes, "\(name)")
        }
    }

    // MARK: - Pipeline

    private func run(
        _ movie: URL,
        config: SnapClipConfig,
        to destination: URL
    ) async -> (result: CaptureProcessingResult, pasteboard: MockPasteboardWriter, preview: MockPreviewPresenter) {
        let pasteboard = MockPasteboardWriter()
        let preview = MockPreviewPresenter()
        let pipeline = SnapClipPipeline(
            config: config, pasteboardWriter: pasteboard, previewPresenter: preview, logger: TestLogger()
        )
        let artifact = CapturedVideoArtifact(
            sourceURL: movie, contentType: .quickTimeMovie, thumbnailPNGData: nil, durationSeconds: 0.2
        )
        return (await pipeline.runVideoPipeline(artifact, destinationDirectory: destination), pasteboard, preview)
    }

    @Test("The pipeline saves and copies a cleaned recording with a neutral name")
    func pipelineCleans() async throws {
        try await withRecording { root, movie in
            let outcome = await run(movie, config: SnapClipConfig(), to: root.appendingPathComponent("dest"))
            let saved = try #require(outcome.pasteboard.fileURLs.first)
            #expect(try /video-[0-9a-f]{8}\.mov/.wholeMatch(in: saved.lastPathComponent) != nil)
            #expect(outcome.result == .movedRecording(fileName: Self.staged, destinationPath: saved.path))
            #expect(try planned(saved).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: movie.path))
        }
    }

    @Test("With stripMetadata off the recording is moved untouched")
    func pipelineStrippingOff() async throws {
        try await withRecording { root, movie in
            let original = try Data(contentsOf: movie)
            let config = SnapClipConfig(stripMetadata: false, fileNaming: .original)
            let outcome = await run(movie, config: config, to: root.appendingPathComponent("dest"))
            let saved = try #require(outcome.pasteboard.fileURLs.first)
            #expect(saved.lastPathComponent == Self.staged)
            #expect(try Data(contentsOf: saved) == original)
        }
    }

    @Test("A recording that cannot be cleaned is kept in the failed folder and never copied")
    func watcherKeepsUncleanRecording() async throws {
        try await withRecording { root, movie in
            let config = SnapClipConfig(
                stagingDirectory: "~/staging", destinationDirectory: "~/dest", stateDirectory: "~/state",
                logPath: "~/logs/snapclip.log"
            )
            let staging = config.stagingURL(homeDirectory: root.path)
            let staged = staging.appendingPathComponent(Self.staged)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            // An extra box that players ignore and the cleaner does not know.
            let bytes = try Data(contentsOf: movie) + box("zzzz", Data("secret".utf8))
            try bytes.write(to: staged)

            let pasteboard = MockPasteboardWriter()
            let preview = MockPreviewPresenter()
            let watcher = CaptureWatcher(
                config: config,
                homeDirectory: root.path,
                pipeline: SnapClipPipeline(
                    config: config, pasteboardWriter: pasteboard, previewPresenter: preview, logger: TestLogger()
                ),
                stabilityReader: StabilityReader(
                    retryDelaysMilliseconds: [10], stabilityProbeMilliseconds: 10, videoProbeMilliseconds: 10,
                    activeVideoGraceSeconds: 0, isActiveCaptureRunning: { false }
                ),
                defaultsStore: InMemoryDefaultsStore(initial: [
                    "location-screenshot": staging.path, "location-screenrecording": staging.path
                ]),
                logger: TestLogger()
            )
            try watcher.start()
            defer { watcher.stop() }

            let kept = config.stateURL(homeDirectory: root.path).appendingPathComponent("failed/\(Self.staged)")
            for _ in 0..<60 where !FileManager.default.fileExists(atPath: kept.path) {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            #expect(try Data(contentsOf: kept) == bytes)
            #expect(pasteboard.fileURLs.isEmpty)
            #expect(preview.shownEntries.map(\.kind) == [.blocked])
            let dest = config.destinationURL(homeDirectory: root.path)
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? []).isEmpty)
        }
    }
}
