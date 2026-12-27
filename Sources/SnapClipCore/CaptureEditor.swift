import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// What an edit changed, so the card can say so honestly.
public struct CaptureEdit: Sendable {
    public enum FileUpdate: Equatable, Sendable {
        case updated
        /// Clipboard-only mode: there is no saved file.
        case notKept
        /// The file was moved, changed by another app, or could not be written.
        case leftUnchanged
    }

    public let imageData: Data
    public let fileURL: URL?
    public let clipboardUpdated: Bool
    public let fileUpdate: FileUpdate
    /// Sensitive text was found and is still readable after this edit.
    public let sensitiveTextRemains: Bool
}

public enum CaptureEditError: LocalizedError, Equatable {
    case nothingToCover

    public var errorDescription: String? { "No area of the image was chosen." }
}

/// Edits offered on the preview card for one capture.
public protocol CaptureEditing: Sendable {
    var id: UUID { get }
    /// Covers the sensitive text found so far with solid boxes.
    func redact() async throws -> CaptureEdit
    /// The capture without its frame, upright, to choose areas on.
    func imageToCover() async throws -> CGImage
    /// Covers the chosen areas with solid boxes. Regions are fractions of `imageToCover()`, measured from the bottom left.
    func cover(_ regions: [CGRect]) async throws -> CaptureEdit
    /// Adds or removes the presentation frame.
    func setFramed(_ framed: Bool) async throws -> CaptureEdit
}

/// Holds one capture while its card is open and writes edits to the clipboard and the saved file.
actor CaptureEditor: CaptureEditing {
    private struct Picture {
        let data: Data
        let contentType: UTType
        let fileExtension: String

        init(_ image: SanitizedImage) {
            data = image.data
            contentType = image.contentType
            fileExtension = image.fileExtension
        }

        init(_ artifact: CapturedArtifact) {
            data = artifact.data
            contentType = artifact.contentType
            fileExtension = artifact.fileExtension
        }
    }

    nonisolated let id: UUID
    private var base: Picture
    private var isFramed = false
    private var findings: [SensitiveFinding] = []
    private var coveredRegions: [CGRect] = []
    private var fileURL: URL?
    private var savedDigest: String

    private let includeTiff: Bool
    private let pasteboardWriter: any PasteboardWriting
    private let store: DestinationStore
    private let isLatestCapture: @Sendable () -> Bool
    private let logger: any SnapClipLogging

    init(
        id: UUID,
        artifact: CapturedArtifact,
        fileURL: URL?,
        includeTiff: Bool,
        pasteboardWriter: any PasteboardWriting,
        store: DestinationStore,
        isLatestCapture: @escaping @Sendable () -> Bool,
        logger: any SnapClipLogging
    ) {
        self.id = id
        self.base = Picture(artifact)
        self.fileURL = fileURL
        self.savedDigest = artifact.sha256
        self.includeTiff = includeTiff
        self.pasteboardWriter = pasteboardWriter
        self.store = store
        self.isLatestCapture = isLatestCapture
        self.logger = logger
    }

    /// Keeps the findings that are still readable and returns them. Recognition can finish after an area was covered by hand.
    func setFindings(_ findings: [SensitiveFinding]) -> [SensitiveFinding] {
        self.findings = Self.readable(findings, outside: coveredRegions)
        return self.findings
    }

    func redact() async throws -> CaptureEdit {
        let covered = Picture(try ImageRedactor.redact(base.data, regions: findings.map(\.bounds)))
        let output = try framedIfNeeded(covered)
        // Replacing the base drops the uncovered pixels, so removing the frame later cannot bring them back.
        base = covered
        findings = []
        return await publish(output, action: "redacted")
    }

    func imageToCover() throws -> CGImage {
        try MetadataSanitizer.uprightImage(in: base.data)
    }

    func cover(_ regions: [CGRect]) async throws -> CaptureEdit {
        let regions = regions.map { $0.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) }.filter { !$0.isEmpty }
        guard !regions.isEmpty else { throw CaptureEditError.nothingToCover }
        let covered = Picture(try ImageRedactor.redact(base.data, regions: regions, growing: false))
        let output = try framedIfNeeded(covered)
        base = covered
        coveredRegions += regions
        findings = Self.readable(findings, outside: coveredRegions)
        return await publish(output, action: "covered areas of")
    }

    private func framedIfNeeded(_ picture: Picture) throws -> Picture {
        isFramed ? Picture(try PresentationFrame.render(picture.data)) : picture
    }

    /// A finding counts as covered only when one box hides all of it.
    private static func readable(_ findings: [SensitiveFinding], outside regions: [CGRect]) -> [SensitiveFinding] {
        findings.filter { finding in !regions.contains { $0.contains(finding.bounds) } }
    }

    func setFramed(_ framed: Bool) async throws -> CaptureEdit {
        let output = framed ? Picture(try PresentationFrame.render(base.data)) : base
        isFramed = framed
        return await publish(output, action: framed ? "framed" : "unframed")
    }

    private func publish(_ picture: Picture, action: String) async -> CaptureEdit {
        let fileUpdate = updateFile(with: picture)
        var clipboardUpdated = false
        // A capture taken while this edit was rendering owns the clipboard now.
        if isLatestCapture() {
            clipboardUpdated = await pasteboardWriter.writeImage(
                data: picture.data,
                contentType: picture.contentType,
                includeTiff: includeTiff
            )
        }
        logger.log("\(action) screenshot: clipboard \(clipboardUpdated ? "updated" : "not updated"), file \(fileUpdate)")
        return CaptureEdit(
            imageData: picture.data,
            fileURL: fileURL,
            clipboardUpdated: clipboardUpdated,
            fileUpdate: fileUpdate,
            sensitiveTextRemains: !findings.isEmpty
        )
    }

    private func updateFile(with picture: Picture) -> CaptureEdit.FileUpdate {
        guard let url = fileURL else { return .notKept }
        do {
            // Only a file that still holds what SnapClip wrote may be replaced.
            guard CapturedArtifact.sha256Hex(of: try Data(contentsOf: url)) == savedDigest else {
                logger.log("left \(url.lastPathComponent) unchanged: another app edited it")
                return .leftUnchanged
            }
            if Self.normalizedExtension(url.pathExtension) == Self.normalizedExtension(picture.fileExtension) {
                try store.overwrite(url, with: picture.data)
            } else {
                fileURL = try replace(url, withDifferentFormat: picture)
            }
            savedDigest = CapturedArtifact.sha256Hex(of: picture.data)
            return .updated
        } catch {
            logger.log("could not update \(url.lastPathComponent): \(error.localizedDescription)")
            return .leftUnchanged
        }
    }

    private func replace(_ url: URL, withDifferentFormat picture: Picture) throws -> URL {
        let name = url.deletingPathExtension().appendingPathExtension(picture.fileExtension).lastPathComponent
        let replacement = try store.writeToDestination(
            picture.data,
            fileName: name,
            toDirectory: url.deletingLastPathComponent()
        )
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            try? FileManager.default.removeItem(at: replacement)
            throw error
        }
        return replacement
    }

    private static func normalizedExtension(_ ext: String) -> String {
        ext.lowercased() == "jpeg" ? "jpg" : ext.lowercased()
    }
}
