import Foundation
import Testing
import UniformTypeIdentifiers
@testable import SnapClipCore

private actor ScriptedWriter: PasteboardWriting {
    private(set) var attempts = 0
    let succeedsAt: Int
    init(_ succeedsAt: Int) { self.succeedsAt = succeedsAt }

    func writeImage(data: Data, contentType: UTType, includeTiff: Bool) async -> Bool {
        attempts += 1
        return attempts == succeedsAt
    }
}

@Suite("Clipboard delivery")
struct DeliveryTests {
    @Test("A failed copy never loses the only image or logs its path",
          arguments: [false, true], [false, true])
    func failure(keep: Bool, preview: Bool) async throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("private-marker.png")
        let data = TestFixtures.makeValidPNGData()
        try data.write(to: source)
        let writer = ScriptedWriter(99)
        let logger = TestLogger()
        let pipeline = SnapClipPipeline(
            config: SnapClipConfig(keepFile: keep, showFloatingPreview: preview),
            pasteboardWriter: writer, previewPresenter: MockPreviewPresenter(), logger: logger
        )
        let result = await pipeline.runImagePipeline(
            CapturedArtifact(sourceURL: source, data: data, contentType: .png, pixelWidth: 24, pixelHeight: 16),
            alreadyCopiedDigest: nil, destinationDirectory: dir.appendingPathComponent("output")
        )
        guard case .processedImage(_, let copied, let path) = result.result else {
            Issue.record("Unexpected result")
            return
        }
        #expect(!copied)
        #expect(await writer.attempts == 2)
        #expect(FileManager.default.fileExists(atPath: path ?? source.path))
        #expect((path != nil) == keep)
        #expect(!logger.messages.contains { $0.contains("private-marker") || $0.contains(dir.path) })
    }

    @Test("Transient failures retry once and successful writes are never repeated", arguments: [1, 2])
    func retry(success: Int) async throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input.png")
        let data = TestFixtures.makeValidPNGData()
        try data.write(to: source)
        let writer = ScriptedWriter(success)
        let pipeline = SnapClipPipeline(
            config: SnapClipConfig(keepFile: false), pasteboardWriter: writer, logger: TestLogger()
        )
        let result = await pipeline.runImagePipeline(
            CapturedArtifact(sourceURL: source, data: data, contentType: .png, pixelWidth: 24, pixelHeight: 16),
            alreadyCopiedDigest: nil, destinationDirectory: dir
        )
        #expect(result.result == .processedImage(fileName: "input.png", copiedToClipboard: true, destinationPath: nil))
        #expect(await writer.attempts == success)
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }
}

@MainActor
private final class RecoveryRecorder: PreviewPresenting, CaptureRecovering {
    var recovered: Data?
    var retry: (@Sendable () async -> Bool)?

    func offerRecovery(
        data: Data, fileExtension: String, retry: @escaping @Sendable () async -> Bool
    ) -> Bool {
        self.recovered = data
        self.retry = retry
        return true
    }

    func showPreview(
        imageData: Data, fileURL: URL?, autoDismissSeconds: Double,
        hoverDismissSeconds: Double, onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        Issue.record("The ordinary preview should stay disabled")
    }
}

extension DeliveryTests {
    @MainActor
    @Test("A failed copy hands off clean bytes even with previews disabled")
    func recovery() async throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("private.png")
        let data = ImageFixtures.encode([ImageFixtures.gradient()], as: .png)
        try data.write(to: source)
        let writer = ScriptedWriter(3)
        let recorder = RecoveryRecorder()
        let sink = RecordingSink()
        let pipeline = SnapClipPipeline(
            config: SnapClipConfig(keepFile: false, showFloatingPreview: false),
            pasteboardWriter: writer, previewPresenter: recorder, sinks: [sink], logger: TestLogger()
        )
        let result = await pipeline.runImagePipeline(
            CapturedArtifact(sourceURL: source, data: data, contentType: .png, pixelWidth: 40, pixelHeight: 24),
            alreadyCopiedDigest: nil, destinationDirectory: dir
        )
        #expect(result.result == .processedImage(fileName: "private.png", copiedToClipboard: false, destinationPath: nil))
        let bytes = try #require(recorder.recovered)
        #expect(!ImageFixtures.leaksMarker(bytes))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        let retry = try #require(recorder.retry)
        let succeeded = await retry()
        #expect(succeeded)
        #expect(await writer.attempts == 3)
        #expect(sink.received.count == 1)
    }

    @Test("A cancelled delivery does not touch the clipboard")
    func cancellation() async {
        let writer = ScriptedWriter(2)
        let delivery = ClipboardDelivery(writer: writer, isCurrent: { true }, includeTiff: false)
        let artifact = CapturedArtifact(
            sourceURL: URL(fileURLWithPath: "/tmp/test.png"), data: Data(),
            contentType: .png, pixelWidth: 1, pixelHeight: 1
        )
        let success = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await delivery.copy(artifact)
        }.value
        #expect(!success)
        #expect(await writer.attempts == 0)
    }
}
