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
        let outcome = await processImage(
            initialArtifact, alreadyCopiedDigest: alreadyCopiedDigest,
            destinationDirectory: destinationDirectory, revision: try? FileRevision(initialArtifact.sourceURL)
        )
        return (outcome.result, outcome.digest, outcome.previewShownPath)
    }

    struct ImageOutcome {
        let result: CaptureProcessingResult
        let digest: String
        let previewShownPath: String?
        let handedOff: Bool
    }

    func processImage(
        _ initialArtifact: CapturedArtifact, alreadyCopiedDigest: String?,
        destinationDirectory: URL, revision: FileRevision?
    ) async -> ImageOutcome {
        let (captureID, delivery) = await beginCapture()
        var artifact = initialArtifact
        for processor in postProcessors {
            do {
                artifact = try await processor.process(artifact)
            } catch {
                logger.log("screenshot post-processing failed")
            }
        }

        if config.stripMetadata {
            do {
                artifact = try cleaned(artifact)
            } catch {
                logger.log("capture blocked during metadata cleaning")
                await showBlockedPreview()
                return ImageOutcome(
                    result: .blockedUncleanImage(fileName: initialArtifact.fileName),
                    digest: initialArtifact.sha256, previewShownPath: nil, handedOff: false
                )
            }
        }

        let copied = alreadyCopiedDigest == artifact.sha256 ? true : await delivery.copy(artifact)
        logger.log(copied ? "copied screenshot" : "clipboard unavailable for screenshot")

        let finalURL: URL?
        if config.keepFile {
            do {
                let saved = try save(artifact, original: initialArtifact, revision: revision, to: destinationDirectory)
                finalURL = saved
                logger.log("saved screenshot")
            } catch {
                logger.log("failed to save screenshot")
                finalURL = nil
            }
        } else {
            finalURL = nil
            if copied {
                removeStagedFile(initialArtifact.sourceURL, revision: revision)
            }
        }

        var recovered = false
        var shownPath: String?
        if !copied && finalURL == nil {
            recovered = await offerRecovery(for: artifact)
            if recovered && !config.keepFile {
                removeStagedFile(initialArtifact.sourceURL, revision: revision)
            }
            logger.log(recovered ? "offered screenshot recovery" : "screenshot remains in staging")
        } else if config.showFloatingPreview, delivery.isCurrent(), let presenter = previewPresenter {
            let editor = CaptureEditor(
                id: captureID,
                artifact: artifact,
                fileURL: finalURL,
                includeTiff: config.includeTiffOnPasteboard,
                pasteboardWriter: delivery.writer,
                initiallyCopied: copied,
                store: destinationStore,
                isLatestCapture: delivery.isCurrent,
                logger: logger
            )
            await presenter.showEditablePreview(
                imageData: artifact.data,
                fileURL: finalURL,
                editor: editor,
                autoDismissSeconds: config.previewAutoDismissSeconds,
                hoverDismissSeconds: config.previewHoverDismissSeconds,
                onTrashRequested: makeTrashHandler()
            )
            shownPath = finalURL?.path ?? initialArtifact.sourceURL.path
            scanForSensitiveText(in: artifact, editor: editor, presenter: presenter)
        }

        for sink in sinks {
            await sink.handle(artifact, destinationURL: finalURL)
        }

        return ImageOutcome(
            result: .processedImage(
                fileName: artifact.fileName,
                copiedToClipboard: copied,
                destinationPath: finalURL?.path
            ),
            digest: artifact.sha256,
            previewShownPath: shownPath,
            handedOff: copied || finalURL != nil || recovered
        )
    }

    @MainActor private func beginCapture() -> (UUID, ClipboardDelivery) {
        let id = UUID()
        latestCaptureID.withLock { $0 = id }
        let current: @Sendable () -> Bool = { [latestCaptureID] in latestCaptureID.withLock { $0 == id } }
        return (id, ClipboardDelivery(
            writer: pasteboardWriter.scoped(isCurrent: current),
            isCurrent: current, includeTiff: config.includeTiffOnPasteboard
        ))
    }

    private func offerRecovery(for artifact: CapturedArtifact) async -> Bool {
        guard let recovery = previewPresenter as? any CaptureRecovering else { return false }
        return await recovery.offerRecovery(data: artifact.data, fileExtension: artifact.fileExtension) {
            [pasteboardWriter, includeTiff = config.includeTiffOnPasteboard] in
            // The user explicitly requested a new copy. Guard against changes while it encodes.
            let writer = await pasteboardWriter.scoped(isCurrent: { true })
            return await writer.writeImage(
                data: artifact.data, contentType: artifact.contentType, includeTiff: includeTiff
            )
        }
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
                let findings = await editor.setFindings(try await detector.findings(in: artifact.data))
                guard !findings.isEmpty else { return }
                let kinds = SensitiveTextKind.allCases.filter { kind in findings.contains { $0.kind == kind } }
                logger.log("sensitive text detected")
                await presenter.showSensitiveTextWarning(kinds, editorID: editor.id)
            } catch {
                logger.log("sensitive text detection failed")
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
        revision: FileRevision?,
        to directory: URL
    ) throws -> URL {
        let fileName = config.fileNaming.fileName(
            forOriginal: original.fileName,
            fileExtension: artifact.sourceURL.pathExtension
        )
        guard config.stripMetadata || artifact.sha256 != original.sha256 else {
            guard let revision else { throw POSIXError(.ENOENT) }
            try revision.check(original.sourceURL)
            return try destinationStore.moveToDestination(
                from: original.sourceURL,
                toDirectory: directory,
                fileName: fileName
            )
        }
        let saved = try destinationStore.writeToDestination(artifact.data, fileName: fileName, toDirectory: directory)
        removeStagedFile(original.sourceURL, revision: revision)
        return saved
    }

    private func removeStagedFile(_ url: URL, revision: FileRevision?) {
        guard let revision else { return }
        do {
            try revision.check(url)
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.log("failed to remove staging file")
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
        let (_, delivery) = await beginCapture()
        if config.stripMetadata {
            do {
                try MovieMetadataCleaner.clean(artifact.sourceURL)
            } catch {
                logger.log("capture blocked during metadata cleaning")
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
            logger.log("saved screen recording")
        } catch {
            logger.log("failed to move screen recording")
            return .skippedIncomplete(fileName: artifact.fileName)
        }

        var copied = false
        if config.copyScreenRecordingsToClipboard {
            copied = await delivery.writer.writeFileURL(moved)
            if copied {
                logger.log("copied screen recording")
            } else {
                logger.log("failed to copy screen recording")
            }
        }

        if config.showFloatingPreview, delivery.isCurrent(), let presenter = previewPresenter {
            await presenter.showMediaPreview(
                imageData: artifact.thumbnailPNGData,
                fileURL: moved,
                mediaKind: .video(durationSeconds: artifact.durationSeconds, copiedToClipboard: copied),
                autoDismissSeconds: config.previewAutoDismissSeconds,
                hoverDismissSeconds: config.previewHoverDismissSeconds,
                onTrashRequested: makeTrashHandler()
            )
        }

        return .movedRecording(fileName: artifact.fileName, destinationPath: moved.path)
    }

    private func makeTrashHandler() -> @Sendable (URL) -> Bool {
        let store = destinationStore
        let log = logger
        return { url in
            do {
                try store.trashFile(at: url)
                log.log("moved capture to trash")
                return true
            } catch {
                log.log("failed to trash capture")
                return false
            }
        }
    }
}
