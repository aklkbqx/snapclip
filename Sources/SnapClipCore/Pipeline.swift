import Foundation
import os

/// Transforms or annotates a captured artifact before sinks run (e.g. compression, OCR, redaction).
public protocol CapturePostProcessor: Sendable {
    var id: String { get }
    func process(_ artifact: CapturedArtifact) async throws -> CapturedArtifact
}

/// Receives a finalized artifact after post-processing (e.g. clipboard, preview UI, notifications).
public protocol CaptureActionSink: Sendable {
    var id: String { get }
    func handle(_ artifact: CapturedArtifact, destinationURL: URL?) async
}

/// UI presentation bridge invoked once an image or screen recording is placed on disk.
public protocol PreviewPresenting: Sendable {
    func showPreview(
        imageData: Data,
        fileURL: URL?,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async

    func showMediaPreview(
        imageData: Data?,
        fileURL: URL?,
        mediaKind: PreviewMediaKind,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async

    /// Shows a screenshot whose card can be edited through `editor`.
    func showEditablePreview(
        imageData: Data,
        fileURL: URL?,
        editor: any CaptureEditing,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async

    /// Warns on the card opened for `editorID`. Does nothing when that card is already gone.
    func showSensitiveTextWarning(_ kinds: [SensitiveTextKind], editorID: UUID) async
}

public extension PreviewPresenting {
    func showEditablePreview(
        imageData: Data,
        fileURL: URL?,
        editor: any CaptureEditing,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        await showMediaPreview(
            imageData: imageData,
            fileURL: fileURL,
            mediaKind: .image,
            autoDismissSeconds: autoDismissSeconds,
            hoverDismissSeconds: hoverDismissSeconds,
            onTrashRequested: onTrashRequested
        )
    }

    func showSensitiveTextWarning(_ kinds: [SensitiveTextKind], editorID: UUID) async {}

    func showMediaPreview(
        imageData: Data?,
        fileURL: URL?,
        mediaKind: PreviewMediaKind,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        guard let imageData else { return }
        await showPreview(
            imageData: imageData,
            fileURL: fileURL,
            autoDismissSeconds: autoDismissSeconds,
            hoverDismissSeconds: hoverDismissSeconds,
            onTrashRequested: onTrashRequested
        )
    }
}

/// Coordinates post-processors, pasteboard copy, destination persistence, preview UI, and custom sinks.
public final class SnapClipPipeline: Sendable {
    private let config: SnapClipConfig
    private let pasteboardWriter: any PasteboardWriting
    private let destinationStore: DestinationStore
    private let previewPresenter: (any PreviewPresenting)?
    private let postProcessors: [any CapturePostProcessor]
    private let sinks: [any CaptureActionSink]
    private let sensitiveContentDetector: (any SensitiveContentDetecting)?
    private let logger: any SnapClipLogging
    private let latestCaptureID = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    public init(
        config: SnapClipConfig,
        pasteboardWriter: any PasteboardWriting,
        destinationStore: DestinationStore = DestinationStore(),
        previewPresenter: (any PreviewPresenting)? = nil,
        postProcessors: [any CapturePostProcessor] = [],
        sinks: [any CaptureActionSink] = [],
        sensitiveContentDetector: (any SensitiveContentDetecting)? = nil,
        logger: any SnapClipLogging = StandardLogger()
    ) {
        self.config = config
        self.pasteboardWriter = pasteboardWriter
        self.destinationStore = destinationStore
        self.previewPresenter = previewPresenter
        self.postProcessors = postProcessors
        self.sinks = sinks
        self.sensitiveContentDetector = sensitiveContentDetector
        self.logger = logger
    }

    public func runImagePipeline(
        _ initialArtifact: CapturedArtifact,
        alreadyCopiedDigest: String?,
        destinationDirectory: URL
    ) async -> (result: CaptureProcessingResult, digest: String, previewShownPath: String?) {
        let captureID = beginCapture()
        var artifact = initialArtifact
        for processor in postProcessors {
            do {
                artifact = try await processor.process(artifact)
            } catch {
                logger.log("post-processor '\(processor.id)' failed for \(artifact.fileName): \(error.localizedDescription)")
            }
        }

        if config.stripMetadata {
            do {
                artifact = try cleaned(artifact)
            } catch {
                logger.log("blocked \(initialArtifact.fileName), metadata could not be removed: \(error.localizedDescription)")
                await showBlockedPreview()
                return (.blockedUncleanImage(fileName: initialArtifact.fileName), initialArtifact.sha256, nil)
            }
        }

        var copied = false
        if alreadyCopiedDigest != artifact.sha256 {
            copied = await pasteboardWriter.writeImage(
                data: artifact.data,
                contentType: artifact.contentType,
                includeTiff: config.includeTiffOnPasteboard
            )
            if copied {
                logger.log("copied screenshot to clipboard: \(artifact.fileName) (\(artifact.data.count) bytes)")
            } else {
                logger.log("failed to write screenshot to clipboard: \(artifact.fileName)")
            }
        }

        let finalURL: URL?
        if config.keepFile {
            do {
                let saved = try save(artifact, original: initialArtifact, to: destinationDirectory)
                finalURL = saved
                logger.log("saved screenshot to \(saved.path)")
            } catch {
                logger.log("failed to save screenshot to \(destinationDirectory.path): \(error.localizedDescription)")
                // The staged original still has its metadata, so it is only offered when cleaning is off.
                finalURL = config.stripMetadata ? nil : initialArtifact.sourceURL
            }
        } else {
            removeStagedFile(initialArtifact.sourceURL)
            finalURL = nil
            logger.log("clipboard-only mode: removed staging file \(artifact.fileName)")
        }

        var shownPath: String?
        if config.showFloatingPreview, let presenter = previewPresenter {
            let editor = CaptureEditor(
                id: captureID,
                artifact: artifact,
                fileURL: finalURL,
                includeTiff: config.includeTiffOnPasteboard,
                pasteboardWriter: pasteboardWriter,
                store: destinationStore,
                isLatestCapture: { [latestCaptureID] in latestCaptureID.withLock { $0 == captureID } },
                logger: logger
            )
            await presenter.showEditablePreview(
                imageData: artifact.data,
                fileURL: finalURL,
                editor: editor,
                autoDismissSeconds: config.previewAutoDismissSeconds,
                hoverDismissSeconds: config.previewHoverDismissSeconds,
                onTrashRequested: makeTrashHandler(kindLabel: "screenshot")
            )
            shownPath = finalURL?.path ?? initialArtifact.sourceURL.path
            scanForSensitiveText(in: artifact, editor: editor, presenter: presenter)
        }

        for sink in sinks {
            await sink.handle(artifact, destinationURL: finalURL)
        }

        return (
            .processedImage(
                fileName: artifact.fileName,
                copiedToClipboard: copied || alreadyCopiedDigest == artifact.sha256,
                destinationPath: finalURL?.path
            ),
            artifact.sha256,
            shownPath
        )
    }

    private func beginCapture() -> UUID {
        let id = UUID()
        latestCaptureID.withLock { $0 = id }
        return id
    }

    /// Runs after the capture is copied, saved, and shown, so recognition never holds any of them up.
    private func scanForSensitiveText(
        in artifact: CapturedArtifact,
        editor: CaptureEditor,
        presenter: any PreviewPresenting
    ) {
        guard config.detectSensitiveText, let detector = sensitiveContentDetector else { return }
        Task.detached(priority: .utility) { [logger] in
            do {
                let findings = try await detector.findings(in: artifact.data)
                guard !findings.isEmpty else { return }
                await editor.setFindings(findings)
                let kinds = SensitiveTextKind.allCases.filter { kind in findings.contains { $0.kind == kind } }
                // Only kinds and counts are logged. The text itself must never reach the log.
                let counts = kinds.map { kind in "\(kind.rawValue) x\(findings.filter { $0.kind == kind }.count)" }
                logger.log("sensitive text found in \(artifact.fileName): \(counts.joined(separator: ", "))")
                await presenter.showSensitiveTextWarning(kinds, editorID: editor.id)
            } catch {
                logger.log("sensitive text check failed for \(artifact.fileName): \(error.localizedDescription)")
            }
        }
    }

    private func cleaned(_ artifact: CapturedArtifact) throws -> CapturedArtifact {
        let image = try MetadataSanitizer.sanitize(artifact.data)
        return CapturedArtifact(
            sourceURL: artifact.sourceURL.deletingPathExtension().appendingPathExtension(image.fileExtension),
            data: image.data,
            contentType: image.contentType,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            capturedAt: artifact.capturedAt
        )
    }

    /// Moves the staged file when its bytes are unchanged; otherwise writes the new bytes and then removes the staged file.
    private func save(
        _ artifact: CapturedArtifact,
        original: CapturedArtifact,
        to directory: URL
    ) throws -> URL {
        let fileName = config.fileNaming.fileName(
            forOriginal: original.fileName,
            fileExtension: artifact.sourceURL.pathExtension
        )
        guard config.stripMetadata || artifact.sha256 != original.sha256 else {
            return try destinationStore.moveToDestination(
                from: original.sourceURL,
                toDirectory: directory,
                fileName: fileName
            )
        }
        let saved = try destinationStore.writeToDestination(artifact.data, fileName: fileName, toDirectory: directory)
        removeStagedFile(original.sourceURL)
        return saved
    }

    private func removeStagedFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.log("failed to remove staging file \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func showBlockedPreview() async {
        guard config.showFloatingPreview, let presenter = previewPresenter else { return }
        await presenter.showMediaPreview(
            imageData: nil,
            fileURL: nil,
            mediaKind: .blocked,
            autoDismissSeconds: config.previewAutoDismissSeconds,
            hoverDismissSeconds: config.previewHoverDismissSeconds,
            onTrashRequested: { _ in false }
        )
    }

    /// Cleans a finalized screen recording, moves it to `destinationDirectory`, copies its file URL to the clipboard when enabled, and shows its corner preview.
    public func runVideoPipeline(
        _ artifact: CapturedVideoArtifact,
        destinationDirectory: URL
    ) async -> CaptureProcessingResult {
        _ = beginCapture()
        if config.stripMetadata {
            do {
                try MovieMetadataCleaner.clean(artifact.sourceURL)
            } catch {
                logger.log("blocked \(artifact.fileName), metadata could not be removed: \(error.localizedDescription)")
                await showBlockedPreview()
                return .blockedUncleanRecording(fileName: artifact.fileName)
            }
        }

        // Screen recordings are always persisted to disk because clipboard file-URL paste references the saved file.
        let moved: URL
        do {
            moved = try destinationStore.moveToDestination(
                from: artifact.sourceURL,
                toDirectory: destinationDirectory,
                fileName: config.fileNaming.fileName(
                    forOriginal: artifact.fileName,
                    fileExtension: artifact.fileExtension,
                    neutralPrefix: "video"
                )
            )
            logger.log("saved screen recording to \(moved.path)")
        } catch {
            logger.log("failed to move screen recording \(artifact.fileName): \(error.localizedDescription)")
            return .skippedIncomplete(fileName: artifact.fileName)
        }

        var copied = false
        if config.copyScreenRecordingsToClipboard {
            copied = await pasteboardWriter.writeFileURL(moved)
            if copied {
                logger.log("copied screen recording to clipboard: \(moved.lastPathComponent)")
            } else {
                logger.log("failed to write screen recording to clipboard: \(moved.lastPathComponent)")
            }
        }

        if config.showFloatingPreview, let presenter = previewPresenter {
            await presenter.showMediaPreview(
                imageData: artifact.thumbnailPNGData,
                fileURL: moved,
                mediaKind: .video(durationSeconds: artifact.durationSeconds, copiedToClipboard: copied),
                autoDismissSeconds: config.previewAutoDismissSeconds,
                hoverDismissSeconds: config.previewHoverDismissSeconds,
                onTrashRequested: makeTrashHandler(kindLabel: "screen recording")
            )
        }

        return .movedRecording(fileName: artifact.fileName, destinationPath: moved.path)
    }

    private func makeTrashHandler(kindLabel: String) -> @Sendable (URL) -> Bool {
        let store = destinationStore
        let log = logger
        return { url in
            do {
                try store.trashFile(at: url)
                log.log("trashed \(kindLabel) from floating preview: \(url.lastPathComponent)")
                return true
            } catch {
                log.log("failed to trash \(kindLabel) \(url.lastPathComponent): \(error.localizedDescription)")
                return false
            }
        }
    }
}
