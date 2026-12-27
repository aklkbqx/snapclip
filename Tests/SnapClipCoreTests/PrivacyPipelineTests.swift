import Foundation
import Testing
import UniformTypeIdentifiers
@testable import SnapClipCore

@Suite("PrivacyPipeline")
struct PrivacyPipelineTests {
    private struct Run {
        let result: CaptureProcessingResult
        let clipboard: [Data]
        let preview: MockPreviewPresenter
        let sink: RecordingSink
        let source: URL
        let saved: [URL]
    }

    private static let staged = "Screenshot 2026-01-31 at 09.41.00.png"
    private static var neutralName: Regex<(Substring, Substring)> { /image-[0-9a-f]{8}\.(png|jpg)/ }

    private func run(
        _ data: Data,
        config: SnapClipConfig,
        in root: URL,
        destination: URL? = nil
    ) async throws -> Run {
        let source = root.appendingPathComponent(Self.staged)
        try data.write(to: source)
        for name in ["com.apple.metadata:kMDItemIsScreenCapture", "com.apple.metadata:kMDItemScreenCaptureGlobalRect"] {
            #expect(ImageFixtures.setExtendedAttribute(name, on: source))
        }
        let dest = destination ?? root.appendingPathComponent("dest")
        let pasteboard = MockPasteboardWriter()
        let preview = MockPreviewPresenter()
        let sink = RecordingSink()
        let pipeline = SnapClipPipeline(
            config: config,
            pasteboardWriter: pasteboard,
            previewPresenter: preview,
            sinks: [sink],
            logger: TestLogger()
        )
        let artifact = CapturedArtifact(
            sourceURL: source, data: data, contentType: .png, pixelWidth: 40, pixelHeight: 24
        )
        let outcome = await pipeline.runImagePipeline(artifact, alreadyCopiedDigest: nil, destinationDirectory: dest)
        let saved = (try? FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)) ?? []
        return Run(
            result: outcome.result, clipboard: pasteboard.writes.map(\.data), preview: preview, sink: sink,
            source: source, saved: saved
        )
    }

    @Test("Saved file and clipboard are clean, neutrally named, and free of screenshot attributes")
    func savesCleanNeutralFile() async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = ImageFixtures.encode([ImageFixtures.gradient()], as: .png)

        let run = try await run(input, config: SnapClipConfig(), in: root)

        let saved = try #require(run.saved.first)
        #expect(run.saved.count == 1)
        #expect(try Self.neutralName.wholeMatch(in: saved.lastPathComponent) != nil)
        let savedData = try Data(contentsOf: saved)
        #expect(!ImageFixtures.leaksMarker(savedData))
        #expect(run.clipboard == [savedData])
        // macOS itself adds provenance to every new file, and apps cannot remove it.
        #expect(Set(ImageFixtures.extendedAttributes(of: saved)).isSubset(of: ["com.apple.provenance"]))
        #expect(!FileManager.default.fileExists(atPath: run.source.path))
        #expect(run.preview.shownURLs.first??.lastPathComponent == saved.lastPathComponent)
    }

    @Test("Original naming keeps the macOS name but still cleans the file")
    func originalNaming() async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = ImageFixtures.encode([ImageFixtures.gradient()], as: .png)
        let run = try await run(input, config: SnapClipConfig(fileNaming: .original), in: root)
        #expect(run.saved.map(\.lastPathComponent) == [Self.staged])
        let saved = try #require(run.saved.first)
        #expect(try !ImageFixtures.leaksMarker(Data(contentsOf: saved)))
    }

    @Test("With stripMetadata off the file is moved untouched")
    func strippingOff() async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = ImageFixtures.encode([ImageFixtures.gradient()], as: .png)
        let run = try await run(input, config: SnapClipConfig(stripMetadata: false), in: root)
        let saved = try #require(run.saved.first)
        #expect(try Data(contentsOf: saved) == input)
        #expect(try Self.neutralName.wholeMatch(in: saved.lastPathComponent) != nil)
        #expect(run.clipboard == [input])
    }

    @Test("An image that cannot be cleaned is neither copied, saved, nor passed to sinks")
    func blocksUncleanImage() async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let animated = ImageFixtures.encode([ImageFixtures.gradient(), ImageFixtures.gradient(width: 40)], as: .png)

        let run = try await run(animated, config: SnapClipConfig(), in: root)

        #expect(run.result == .blockedUncleanImage(fileName: Self.staged))
        #expect(run.clipboard.isEmpty)
        #expect(run.saved.isEmpty)
        #expect(run.sink.received.isEmpty)
        #expect(run.preview.shownEntries.count == 1)
        #expect(run.preview.shownEntries.first?.kind == .blocked)
        #expect(run.preview.shownEntries.first?.hasImageData == false)
        #expect(FileManager.default.fileExists(atPath: run.source.path))
    }

    @Test("When saving fails the uncleaned original is kept but never offered in the preview")
    func saveFailureHidesOriginal() async throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let input = ImageFixtures.encode([ImageFixtures.gradient()], as: .png)

        let run = try await run(
            input, config: SnapClipConfig(), in: root, destination: blocker.appendingPathComponent("dest")
        )

        #expect(run.clipboard.count == 1)
        #expect(run.clipboard.allSatisfy { !ImageFixtures.leaksMarker($0) })
        #expect(FileManager.default.fileExists(atPath: run.source.path))
        #expect(run.preview.shownURLs.count == 1)
        #expect(run.preview.shownURLs.first == .some(nil))
    }

    @Test("The watcher moves an uncleanable capture to state/failed")
    func watcherQuarantinesUncleanable() async throws {
        let home = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let config = SnapClipConfig(
            stagingDirectory: "~/staging",
            destinationDirectory: "~/dest",
            stateDirectory: "~/state",
            logPath: "~/logs/snapclip.log",
            showFloatingPreview: false
        )
        let staging = config.stagingURL(homeDirectory: home.path)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try ImageFixtures.encode([ImageFixtures.gradient(), ImageFixtures.gradient()], as: .png)
            .write(to: staging.appendingPathComponent("animated.png"))
        let pasteboard = MockPasteboardWriter()
        let watcher = CaptureWatcher(
            config: config,
            homeDirectory: home.path,
            pipeline: SnapClipPipeline(config: config, pasteboardWriter: pasteboard, logger: TestLogger()),
            stabilityReader: StabilityReader(retryDelaysMilliseconds: [10], stabilityProbeMilliseconds: 10),
            defaultsStore: InMemoryDefaultsStore(initial: ["location-screenshot": staging.path]),
            logger: TestLogger()
        )
        try watcher.start()
        defer { watcher.stop() }

        let failed = config.stateURL(homeDirectory: home.path).appendingPathComponent("failed/animated.png")
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: failed.path) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: failed.path))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("animated.png").path))
        #expect(pasteboard.writes.isEmpty)
    }
}

@Suite("MediaCleaner")
struct MediaCleanerTests {
    private func withImage(
        _ name: String,
        type: UTType = .png,
        _ body: (URL, URL, Data) throws -> Void
    ) throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = ImageFixtures.encode([ImageFixtures.gradient(hasAlpha: false)], as: type)
        let file = root.appendingPathComponent(name)
        try data.write(to: file)
        try body(root, file, data)
    }

    @Test("Writes a clean copy beside the original and leaves the original alone")
    func cleansBesideOriginal() throws {
        try withImage("holiday.png") { root, file, data in
            let neutral = try MediaCleaner().clean(file, placement: .besideOriginal, naming: .neutral)
            #expect(try /image-[0-9a-f]{8}\.png/.wholeMatch(in: neutral.lastPathComponent) != nil)
            let named = try MediaCleaner().clean(file, placement: .besideOriginal, naming: .original)
            #expect(named.lastPathComponent == "holiday-clean.png")
            let again = try MediaCleaner().clean(file, placement: .besideOriginal, naming: .original)
            #expect(again != named)
            for output in [neutral, named, again] {
                #expect(output.deletingLastPathComponent().path == root.path)
                #expect(try !ImageFixtures.leaksMarker(Data(contentsOf: output)))
            }
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test("Writes to a chosen folder, creating it")
    func cleansToDirectory() throws {
        try withImage("a.heic", type: .heic) { root, file, data in
            let folder = root.appendingPathComponent("out/nested")
            let output = try MediaCleaner().clean(file, placement: .directory(folder), naming: .original)
            #expect(output.path == folder.appendingPathComponent("a-clean.png").path)
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test("In-place cleaning drops attributes, keeps permissions, and follows symlinks")
    func cleansInPlace() throws {
        try withImage("photo.jpeg", type: .jpeg) { root, file, _ in
            #expect(ImageFixtures.setExtendedAttribute("com.apple.metadata:kMDItemWhereFroms", on: file))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let link = root.appendingPathComponent("link.jpeg")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

            _ = try MediaCleaner().clean(link, placement: .inPlace, naming: .neutral)

            #expect(try !ImageFixtures.leaksMarker(Data(contentsOf: file)))
            #expect(Set(ImageFixtures.extendedAttributes(of: file)).isSubset(of: ["com.apple.provenance"]))
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["link.jpeg", "photo.jpeg"])
        }
    }

    @Test("In-place cleaning refuses to change the file format")
    func refusesFormatChange() throws {
        try withImage("a.heic", type: .heic) { (_, file, data) throws in
            #expect(throws: MediaCleanerError.formatWouldChange(from: "heic", to: "png")) {
                try MediaCleaner().clean(file, placement: .inPlace, naming: .neutral)
            }
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test("Rejects files that are not images or videos")
    func rejectsOtherFiles() {
        #expect(throws: MediaCleanerError.unsupportedType("notes.txt")) {
            try MediaCleaner().clean(URL(fileURLWithPath: "/tmp/notes.txt"), placement: .inPlace, naming: .neutral)
        }
    }
}
