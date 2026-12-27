import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import SnapClipCore

private actor StubDetector: SensitiveContentDetecting {
    private let result: [SensitiveFinding]
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ result: [SensitiveFinding], open: Bool = true) {
        self.result = result
        isOpen = open
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func findings(in imageData: Data) async throws -> [SensitiveFinding] {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
        return result
    }
}

private actor EditingPresenter: PreviewPresenting {
    private(set) var editors: [any CaptureEditing] = []
    private(set) var warnings: [(kinds: [SensitiveTextKind], editorID: UUID)] = []

    func showPreview(
        imageData: Data, fileURL: URL?, autoDismissSeconds: Double, hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {}

    func showMediaPreview(
        imageData: Data?, fileURL: URL?, mediaKind: PreviewMediaKind,
        autoDismissSeconds: Double, hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {}

    func showEditablePreview(
        imageData: Data, fileURL: URL?, editor: any CaptureEditing,
        autoDismissSeconds: Double, hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        editors.append(editor)
    }

    func showSensitiveTextWarning(_ kinds: [SensitiveTextKind], editorID: UUID) async {
        warnings.append((kinds, editorID))
    }

    func waitForWarning() async throws {
        for _ in 0..<500 where warnings.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!warnings.isEmpty)
    }
}

@Suite("CaptureEditing")
struct CaptureEditingTests {
    /// Middle of a 200x100 image; the 20 px high box grows by 4 px on each side.
    private static let region = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)

    private final class Session {
        let root: URL
        let pasteboard = MockPasteboardWriter()
        let presenter = EditingPresenter()
        let logger = TestLogger()
        let pipeline: SnapClipPipeline
        var destination: URL { root.appendingPathComponent("dest") }

        init(config: SnapClipConfig = SnapClipConfig(), detector: StubDetector?) throws {
            root = try TestFixtures.makeTempDirectory()
            pipeline = SnapClipPipeline(
                config: config, pasteboardWriter: pasteboard, previewPresenter: presenter,
                sensitiveContentDetector: detector, logger: logger
            )
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func capture(_ name: String = "Screenshot 2026-01-31 at 09.41.00.png") async throws -> URL? {
            let source = root.appendingPathComponent(name)
            let data = ImageFixtures.encode([CaptureEditingTests.picture()], as: .png)
            try data.write(to: source)
            let artifact = CapturedArtifact(
                sourceURL: source, data: data, contentType: .png, pixelWidth: 200, pixelHeight: 100
            )
            let outcome = await pipeline.runImagePipeline(
                artifact, alreadyCopiedDigest: nil, destinationDirectory: destination
            )
            guard case .processedImage(_, true, let path) = outcome.result else {
                Issue.record("unexpected result \(outcome.result)")
                return nil
            }
            return path.map { URL(fileURLWithPath: $0) }
        }

        func editor() async throws -> any CaptureEditing { try #require(await presenter.editors.last) }
        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: destination.path) }
    }

    /// Different colour in every pixel, never black, so a shifted or resampled pixel shows up.
    fileprivate static func picture(width: Int = 200, height: Int = 100) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8(40 + x % 200)
                bytes[i + 1] = UInt8(40 + y % 200)
                bytes[i + 2] = UInt8(40 + (x * 7 + y * 13) % 200)
                bytes[i + 3] = 255
            }
        }
        return context.makeImage()!
    }

    @Test("The clipboard, file, and card are ready before detection finishes")
    func detectionDoesNotDelayCopy() async throws {
        let detector = StubDetector([SensitiveFinding(kind: .email, bounds: Self.region)], open: false)
        let session = try Session(detector: detector)
        let saved = try #require(try await session.capture())
        #expect(session.pasteboard.writes.count == 1)
        #expect(FileManager.default.fileExists(atPath: saved.path))
        #expect(await session.presenter.editors.count == 1)
        #expect(await session.presenter.warnings.isEmpty)

        await detector.open()
        try await session.presenter.waitForWarning()
        let warning = try #require(await session.presenter.warnings.first)
        #expect(warning.kinds == [.email])
        #expect(warning.editorID == (try await session.editor()).id)
    }

    @Test("detectSensitiveText=false never runs the detector")
    func detectionCanBeTurnedOff() async throws {
        var config = SnapClipConfig()
        config.detectSensitiveText = false
        let session = try Session(config: config, detector: StubDetector([SensitiveFinding(kind: .email, bounds: Self.region)]))
        _ = try await session.capture()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await session.presenter.warnings.isEmpty)
        #expect(!session.logger.messages.contains { $0.contains("sensitive") })
    }

    @Test("Redacting paints solid black into both the clipboard and the saved file")
    func redactReplacesBoth() async throws {
        let session = try Session(detector: StubDetector([SensitiveFinding(kind: .secret, bounds: Self.region)]))
        let saved = try #require(try await session.capture())
        try await session.presenter.waitForWarning()
        let edit = try await (try await session.editor()).redact()

        #expect(edit.clipboardUpdated)
        #expect(edit.fileUpdate == .updated)
        #expect(edit.fileURL?.path == saved.path)
        #expect(try Data(contentsOf: saved) == edit.imageData)
        #expect(session.pasteboard.writes.last?.data == edit.imageData)
        #expect(try session.files().count == 1)
        #expect(ImageFixtures.extendedAttributes(of: saved).allSatisfy { !$0.contains("kMDItem") })

        let before = ImageFixtures.sRGBPixels(Self.picture())
        let after = ImageFixtures.sRGBPixels(ImageFixtures.image(edit.imageData))
        for y in 0..<100 {
            for x in 0..<200 {
                let i = (y * 200 + x) * 4
                let covered = (76..<124).contains(x) && (36..<64).contains(y)
                let expected = covered ? [0, 0, 0, 255] : Array(before[i..<i + 4])
                guard Array(after[i..<i + 4]) == expected else {
                    Issue.record("pixel \(x),\(y) is \(Array(after[i..<i + 4])), expected \(expected)")
                    return
                }
            }
        }
    }

    @Test("Nothing is framed until asked, and undoing the frame restores the exact capture")
    func frameIsOptIn() async throws {
        let session = try Session(detector: nil)
        let saved = try #require(try await session.capture())
        let original = try Data(contentsOf: saved)
        #expect(ImageFixtures.image(original).width == 200)
        #expect(session.pasteboard.writes.count == 1)

        let editor = try await session.editor()
        let framed = try await editor.setFramed(true)
        #expect(ImageFixtures.image(framed.imageData).width == 200 + 2 * 32)
        #expect(try Data(contentsOf: saved) == framed.imageData)
        #expect(session.pasteboard.writes.last?.data == framed.imageData)

        let undone = try await editor.setFramed(false)
        #expect(undone.imageData == original)
        #expect(try Data(contentsOf: saved) == original)
        #expect(session.pasteboard.writes.last?.data == original)
    }

    @Test("The framed capture keeps every original pixel at full size")
    func frameDoesNotResample() throws {
        let source = Self.picture(width: 301, height: 203)
        let framed = ImageFixtures.image(
            try PresentationFrame.render(ImageFixtures.encode([source], as: .png)).data
        )
        let pad = (framed.width - 301) / 2
        #expect(framed.width == 301 + 2 * pad)
        #expect(framed.height == 203 + 2 * pad)
        let a = ImageFixtures.sRGBPixels(source)
        let b = ImageFixtures.sRGBPixels(framed)
        let corner = pad / 5 + 1
        var different = 0
        for y in 0..<203 {
            for x in 0..<301 {
                // Only the rounded corners may differ.
                if min(x, 300 - x) < corner, min(y, 202 - y) < corner { continue }
                let i = (y * 301 + x) * 4
                let j = ((y + pad) * framed.width + x + pad) * 4
                if a[i..<i + 4] != b[j..<j + 4] { different += 1 }
            }
        }
        #expect(different == 0)
    }

    @Test("Removing the frame after redacting does not bring the covered pixels back")
    func redactionSurvivesUnframing() async throws {
        let session = try Session(detector: StubDetector([SensitiveFinding(kind: .card, bounds: Self.region)]))
        let saved = try #require(try await session.capture())
        try await session.presenter.waitForWarning()
        let editor = try await session.editor()
        _ = try await editor.setFramed(true)
        let framed = try await editor.redact()
        #expect(ImageFixtures.image(framed.imageData).width == 264)
        let center = { (data: Data) -> [UInt8] in
            let image = ImageFixtures.image(data)
            let i = (image.height / 2 * image.width + image.width / 2) * 4
            return Array(ImageFixtures.sRGBPixels(image)[i..<i + 4])
        }
        #expect(center(framed.imageData) == [0, 0, 0, 255])
        _ = try await editor.setFramed(false)
        #expect(center(try Data(contentsOf: saved)) == [0, 0, 0, 255])
    }

    /// Fails on the first pixel that is not black inside `boxes` (top-left origin) or changed outside them.
    private static func expectCovered(_ data: Data, _ boxes: [CGRect]) {
        let before = ImageFixtures.sRGBPixels(picture())
        let after = ImageFixtures.sRGBPixels(ImageFixtures.image(data))
        guard after.count == before.count else {
            Issue.record("size changed")
            return
        }
        for y in 0..<100 {
            for x in 0..<200 {
                let i = (y * 200 + x) * 4
                let covered = boxes.contains { $0.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) }
                let expected = covered ? [0, 0, 0, 255] : Array(before[i..<i + 4])
                guard Array(after[i..<i + 4]) == expected else {
                    Issue.record("pixel \(x),\(y) is \(Array(after[i..<i + 4])), expected \(expected)")
                    return
                }
            }
        }
    }

    @Test("Areas chosen by hand turn black everywhere and nothing else changes")
    func coverReplacesBoth() async throws {
        let session = try Session(detector: nil)
        let saved = try #require(try await session.capture())
        let editor = try await session.editor()
        #expect(try await editor.imageToCover().width == 200)

        // Exact pixels, a box that ends inside a pixel, and one that runs off the top right corner.
        let edit = try await editor.cover([
            CGRect(x: 0.1, y: 0.2, width: 0.15, height: 0.1),
            CGRect(x: 100.5 / 200, y: 0.5, width: 10.0 / 200, height: 0.055),
            CGRect(x: 0.95, y: 0.95, width: 0.5, height: 0.5)
        ])
        let boxes = [
            CGRect(x: 20, y: 70, width: 30, height: 10),
            CGRect(x: 100, y: 44, width: 11, height: 6),
            CGRect(x: 190, y: 0, width: 10, height: 5)
        ]
        Self.expectCovered(edit.imageData, boxes)
        #expect(edit.clipboardUpdated)
        #expect(edit.fileUpdate == .updated)
        #expect(!edit.sensitiveTextRemains)
        #expect(try Data(contentsOf: saved) == edit.imageData)
        #expect(session.pasteboard.writes.last?.data == edit.imageData)
        #expect(try MetadataSanitizer.foreignParts(in: edit.imageData).isEmpty)
        #expect(ImageFixtures.extendedAttributes(of: saved).allSatisfy { !$0.contains("kMDItem") })

        // The covered pixels are gone for good, with or without the frame.
        _ = try await editor.setFramed(true)
        let framed = try await editor.cover([CGRect(x: 0, y: 0, width: 0.05, height: 0.1)])
        #expect(ImageFixtures.image(framed.imageData).width == 264)
        #expect(try await editor.imageToCover().width == 200)
        _ = try await editor.setFramed(false)
        Self.expectCovered(try Data(contentsOf: saved), boxes + [CGRect(x: 0, y: 90, width: 10, height: 10)])
    }

    @Test("Choosing nothing changes nothing")
    func coverNeedsAnArea() async throws {
        let session = try Session(detector: nil)
        let saved = try #require(try await session.capture())
        let original = try Data(contentsOf: saved)
        let editor = try await session.editor()
        for regions in [[], [CGRect.zero], [CGRect(x: 1.2, y: 0, width: 0.5, height: 0.5)]] {
            await #expect(throws: CaptureEditError.nothingToCover) { try await editor.cover(regions) }
        }
        #expect(try Data(contentsOf: saved) == original)
        #expect(session.pasteboard.writes.count == 1)
    }

    @Test("The warning stays until every finding is covered")
    func coverKeepsWarningForTheRest() async throws {
        let other = CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1)
        let session = try Session(detector: StubDetector([
            SensitiveFinding(kind: .email, bounds: Self.region), SensitiveFinding(kind: .phone, bounds: other)
        ]))
        _ = try await session.capture()
        try await session.presenter.waitForWarning()
        let editor = try await session.editor()
        #expect(try await editor.setFramed(false).sensitiveTextRemains)
        // Only half of the second finding.
        #expect(try await editor.cover([Self.region, CGRect(x: 0.1, y: 0.1, width: 0.05, height: 0.1)]).sensitiveTextRemains)
        #expect(try await editor.cover([other]).sensitiveTextRemains == false)
    }

    @Test("Text covered before recognition finishes raises no warning")
    func coverBeforeRecognition() async throws {
        let detector = StubDetector([SensitiveFinding(kind: .email, bounds: Self.region)], open: false)
        let session = try Session(detector: detector)
        _ = try await session.capture()
        _ = try await (try await session.editor()).cover([Self.region.insetBy(dx: -0.01, dy: -0.01)])
        await detector.open()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await session.presenter.warnings.isEmpty)
    }

    @Test("Drags map to the same part of the image at any size and direction")
    func dragsMapToImage() throws {
        // 400x200 pixels shown at half size, centred with 50 points above and below.
        let selection = CoverSelection(imageSize: CGSize(width: 400, height: 200), in: CGRect(x: 0, y: 0, width: 200, height: 200))
        #expect(selection.imageRect == CGRect(x: 0, y: 50, width: 200, height: 100))
        let expected = CGRect(x: 0.25, y: 0.5, width: 0.25, height: 0.25)
        let a = CGPoint(x: 50, y: 100), b = CGPoint(x: 100, y: 125)
        for (start, end) in [(a, b), (b, a), (CGPoint(x: 50, y: 125), CGPoint(x: 100, y: 100))] {
            #expect(selection.region(from: start, to: end) == expected)
        }
        #expect(selection.viewRect(for: expected) == CGRect(x: 50, y: 100, width: 50, height: 25))
        // Dragging past the edge covers up to the edge.
        #expect(selection.region(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 900, y: 900))
            == CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        #expect(selection.region(from: a, to: a) == nil)
        #expect(selection.region(from: .zero, to: CGPoint(x: 200, y: 40)) == nil)
        // Small images are not enlarged past the limit.
        #expect(CoverSelection(imageSize: CGSize(width: 10, height: 10), in: CGRect(x: 0, y: 0, width: 100, height: 100), maxScale: 2)
            .imageRect == CGRect(x: 40, y: 40, width: 20, height: 20))
    }

    @Test("A saved file that was edited or moved is left alone")
    func leavesForeignFilesAlone() async throws {
        let session = try Session(detector: nil)
        let saved = try #require(try await session.capture())
        let foreign = Data("edited elsewhere".utf8)
        try foreign.write(to: saved)
        let editor = try await session.editor()
        #expect(try await editor.setFramed(true).fileUpdate == .leftUnchanged)
        #expect(try Data(contentsOf: saved) == foreign)

        try FileManager.default.removeItem(at: saved)
        let edit = try await editor.setFramed(false)
        #expect(edit.fileUpdate == .leftUnchanged)
        #expect(edit.fileURL == nil)
        #expect(edit.clipboardUpdated)
        #expect(try session.files().isEmpty)
    }

    @Test("Editing an older card does not take the clipboard from a newer capture")
    func newerCaptureKeepsClipboard() async throws {
        let session = try Session(detector: nil)
        let first = try #require(try await session.capture())
        let older = try await session.editor()
        _ = try await session.capture("Screenshot 2026-01-31 at 09.42.00.png")
        let writes = session.pasteboard.writes.count
        let edit = try await older.setFramed(true)
        #expect(!edit.clipboardUpdated)
        #expect(edit.fileUpdate == .updated)
        #expect(try Data(contentsOf: first) == edit.imageData)
        let covered = try await older.cover([Self.region])
        #expect(!covered.clipboardUpdated)
        #expect(covered.fileUpdate == .updated)
        #expect(session.pasteboard.writes.count == writes)
    }

    @Test("Clipboard-only captures can be edited without creating a file")
    func clipboardOnlyEdit() async throws {
        var config = SnapClipConfig()
        config.keepFile = false
        let session = try Session(config: config, detector: nil)
        #expect(try await session.capture() == nil)
        let edit = try await (try await session.editor()).setFramed(true)
        #expect(edit.fileUpdate == .notKept)
        #expect(edit.clipboardUpdated)
        #expect((try? session.files()) ?? [] == [])
    }

    @Test("Large images are read in overlapping tiles that map back to the right place")
    func tilesCoverLargeImages() throws {
        #expect(VisionSensitiveContentDetector.tiles(width: 1600, height: 900) == [CGRect(x: 0, y: 0, width: 1600, height: 900)])
        let tiles = VisionSensitiveContentDetector.tiles(width: 6016, height: 3384)
        #expect(tiles.allSatisfy { $0.width <= 2048 && $0.height <= 2048 })
        #expect(tiles.map(\.maxX).max() == 6016)
        #expect(tiles.map(\.maxY).max() == 3384)
        // Any 700x700 area is whole in at least one tile.
        for x in stride(from: 0, through: 6016 - 700, by: 97) {
            for y in stride(from: 0, through: 3384 - 700, by: 97) {
                let area = CGRect(x: x, y: y, width: 700, height: 700)
                #expect(tiles.contains { $0.contains(area) })
            }
        }

        // The bottom-left quarter of a tile that starts at (1000, 500) from the top-left.
        let bounds = VisionSensitiveContentDetector.imageBounds(
            CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            in: CGRect(x: 1000, y: 500, width: 1000, height: 500), of: CGSize(width: 4000, height: 2000)
        )
        #expect(bounds == CGRect(x: 0.25, y: 0.5, width: 0.125, height: 0.125))

        var merged = [SensitiveFinding(kind: .email, bounds: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1))]
        VisionSensitiveContentDetector.merge(
            SensitiveFinding(kind: .email, bounds: CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.1)), into: &merged
        )
        VisionSensitiveContentDetector.merge(
            SensitiveFinding(kind: .email, bounds: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.1)), into: &merged
        )
        #expect(merged.count == 2)
    }

    /// Loading Apple's model can take over half a minute, so this runs only on request.
    @Test(
        "Vision finds, covers, and never logs real text",
        .enabled(if: ProcessInfo.processInfo.environment["SNAPCLIP_OCR_TESTS"] == "1")
    )
    func realRecognition() async throws {
        let secrets = [
            "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8",
            "jane.doe@example.com", "4242 4242 4242 4242", "081-234-5678"
        ]
        let detector = VisionSensitiveContentDetector()
        let clock = ContinuousClock()
        detector.preload()
        // The queue is serial, so a blank image returns once the warm-up is done.
        let blank = ImageFixtures.encode([Self.text([], size: 13, width: 200, height: 80)], as: .png)
        let warmUp = try await clock.measure { _ = try await detector.findings(in: blank) }
        print("OCR warm-up \(warmUp)")

        for (size, width, height) in [(13.0, 900, 400), (26.0, 1600, 900), (26.0, 5120, 2880), (26.0, 6016, 3384)] {
            let lines = ["Release notes for Tuesday", "token \(secrets[0])", "mail \(secrets[1]) now",
                         "card \(secrets[2])", "tel \(secrets[3])", "เลขบัตรประชาชน 1101700230708",
                         "เลขที่บัญชี 1234567890", "Nothing else to see here"]
            let data = ImageFixtures.encode([Self.text(lines, size: size, width: width, height: height)], as: .png)
            var findings: [SensitiveFinding] = []
            let elapsed = try await clock.measure { findings = try await detector.findings(in: data) }
            print("OCR \(Int(size))px \(width)x\(height): \(elapsed) \(findings.map(\.kind.rawValue))")
            #expect(Set(findings.map(\.kind)) == Set(SensitiveTextKind.allCases))

            let redacted = try ImageRedactor.redact(data, regions: findings.map(\.bounds)).data
            #expect(try await detector.findings(in: redacted).isEmpty)
            if let folder = ProcessInfo.processInfo.environment["SNAPCLIP_OCR_OUTPUT"] {
                try redacted.write(to: URL(fileURLWithPath: folder).appendingPathComponent("redacted-\(width).png"))
            }
        }
    }

    private static func text(_ lines: [String], size: Double, width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (row, line) in lines.enumerated() {
            NSAttributedString(string: line, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.black
            ]).draw(at: NSPoint(x: 40, y: Double(height) - 60 - Double(row) * size * 2.2))
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }
}
