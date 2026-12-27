import AppKit
import Foundation
import SnapClipCore

/// Presents a non-activating floating screenshot preview on the display where the mouse cursor resides.
@MainActor
public final class FloatingThumbnailController: PreviewPresenting, CaptureRecovering {
    private var panel: NSPanel?
    private let dismissal = PreviewDismissal()
    private var recoveries: [UUID: RecoveryPanel] = [:]
    private var currentFileURL: URL?
    private var isDismissing = false
    private var card: ThumbnailPreviewView?
    private var editor: (any CaptureEditing)?
    private var isEditing = false
    /// Outlives its card: a new capture must not close a window the user is drawing in.
    private var coverWindow: CoverWindow?
    /// A card with a warning stays long enough to read it and press the button.
    private static let warningDismissSeconds = 10.0

    public init() {}

    public func offerRecovery(
        data: Data, fileExtension: String, retry: @escaping @Sendable () async -> Bool
    ) -> Bool {
        guard recoveries.count < 3 else {
            recoveries.values.forEach { $0.showStagingNotice() }
            return false
        }
        let id = UUID()
        let window = RecoveryPanel(data: data, suffix: fileExtension, retry: retry) { [weak self] in
            self?.recoveries[id] = nil
        }
        let offset = CGFloat(recoveries.count) * 28
        window.setFrameOrigin(NSPoint(x: window.frame.minX + offset, y: window.frame.minY - offset))
        recoveries[id] = window
        window.orderFrontRegardless()
        return true
    }

    nonisolated public func showPreview(
        imageData: Data,
        fileURL: URL?,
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

    nonisolated public func showMediaPreview(
        imageData: Data?,
        fileURL: URL?,
        mediaKind: PreviewMediaKind,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        await present(
            imageData: imageData,
            fileURL: fileURL,
            mediaKind: mediaKind,
            editor: nil,
            autoDismissSeconds: autoDismissSeconds,
            hoverDismissSeconds: hoverDismissSeconds,
            onTrashRequested: onTrashRequested
        )
    }

    nonisolated public func showEditablePreview(
        imageData: Data,
        fileURL: URL?,
        editor: any CaptureEditing,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        await present(
            imageData: imageData,
            fileURL: fileURL,
            mediaKind: .image,
            editor: editor,
            autoDismissSeconds: autoDismissSeconds,
            hoverDismissSeconds: hoverDismissSeconds,
            onTrashRequested: onTrashRequested
        )
    }

    nonisolated public func showSensitiveTextWarning(_ kinds: [SensitiveTextKind], editorID: UUID) async {
        await MainActor.run {
            guard self.editor?.id == editorID, !self.isDismissing, let card = self.card else { return }
            card.showSensitiveTextWarning(kinds)
            // A running edit restarts the timer itself.
            if !card.isHovered, !self.isEditing { self.scheduleDismiss(after: Self.warningDismissSeconds) }
        }
    }

    nonisolated private func present(
        imageData: Data?,
        fileURL: URL?,
        mediaKind: PreviewMediaKind,
        editor: (any CaptureEditing)?,
        autoDismissSeconds: Double,
        hoverDismissSeconds: Double,
        onTrashRequested: @escaping @Sendable (URL) -> Bool
    ) async {
        await MainActor.run {
            let resolvedImage: NSImage?
            if let imageData, let decoded = NSImage(data: imageData) {
                resolvedImage = decoded
            } else if case .video = mediaKind {
                resolvedImage = Self.makeSymbolImage("video.fill", label: "Screen Recording")
            } else if case .blocked = mediaKind {
                resolvedImage = Self.makeSymbolImage("exclamationmark.shield.fill", label: "Capture blocked")
            } else {
                resolvedImage = nil
            }
            guard let image = resolvedImage else { return }
            self.show(
                image: image,
                fileURL: fileURL,
                mediaKind: mediaKind,
                editor: editor,
                autoDismissSeconds: autoDismissSeconds,
                hoverDismissSeconds: hoverDismissSeconds,
                onTrashRequested: onTrashRequested
            )
        }
    }

    public func show(
        image: NSImage,
        fileURL: URL?,
        mediaKind: PreviewMediaKind = .image,
        editor: (any CaptureEditing)? = nil,
        autoDismissSeconds: Double = 4.5,
        hoverDismissSeconds: Double = 2.5,
        onTrashRequested: @escaping @Sendable (URL) -> Bool = { _ in false }
    ) {
        dismissImmediately()
        currentFileURL = fileURL
        self.editor = editor
        isDismissing = false

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let maxW: CGFloat = 204
        let maxH: CGFloat = 148
        let minW: CGFloat = 112
        let minH: CGFloat = 76

        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        let scale = min(maxW / imgW, maxH / imgH)
        let width = min(max(imgW * scale, minW), maxW)
        let height = min(max(imgH * scale, minH), maxH)

        let targetFrame = NSRect(
            x: visibleFrame.maxX - width - 20,
            y: visibleFrame.minY + 20,
            width: width,
            height: height
        )
        let startFrame = targetFrame.offsetBy(dx: width + 30, dy: 0)

        let panel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let trashHandler: (() -> Void)? = fileURL.map { _ in
            { [weak self] in
                // An edit can give the saved file a new name, so ask for the current one.
                guard let self, !self.isEditing, let url = self.currentFileURL else { return }
                if onTrashRequested(url) {
                    self.animateOut()
                }
            }
        }

        let view = ThumbnailPreviewView(
            frame: NSRect(origin: .zero, size: targetFrame.size),
            image: image,
            fileURL: fileURL,
            mediaKind: mediaKind,
            onClick: { [weak self] in
                self?.openInPreview()
            },
            onDismiss: { [weak self] in
                self?.animateOut()
            },
            onTrash: trashHandler,
            onRedact: editor.map { editor in
                { [weak self] in
                    self?.edit(done: "Redacted") { try await editor.redact() }
                }
            },
            onCover: editor.map { editor in
                { [weak self] in
                    self?.openCoverWindow(for: editor)
                }
            },
            onFrameChange: editor.map { editor in
                { [weak self] framed in
                    self?.edit(done: framed ? "Framed" : "Copied", framed: framed) { try await editor.setFramed(framed) }
                }
            },
            onHoverChange: { [weak self] hovering in
                guard let self, !self.isDismissing, !self.isEditing else { return }
                if hovering {
                    self.dismissal.cancel()
                } else {
                    self.scheduleDismiss(after: hoverDismissSeconds)
                }
            }
        )

        if editor?.initiallyCopied == false { view.showCopyFailure() }
        panel.contentView = view
        card = view
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        self.panel = panel

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
        }

        scheduleDismiss(after: autoDismissSeconds)
    }

    /// Runs one edit at a time and keeps the card open until its result is visible.
    private func edit(
        done: String,
        framed: Bool? = nil,
        _ operation: @escaping @Sendable () async throws -> CaptureEdit
    ) {
        guard !isEditing, !isDismissing, let card, let editorID = editor?.id else { return }
        isEditing = true
        dismissal.cancel()
        card.setEditing(true)
        Task {
            let result: Result<CaptureEdit, any Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            // A newer capture may have replaced this card in the meantime.
            guard self.editor?.id == editorID else { return }
            isEditing = false
            card.setEditing(false)
            switch result {
            case .success(let edit):
                currentFileURL = edit.fileURL
                card.show(edit, done: done, framed: framed)
            case .failure:
                card.showEditFailure()
            }
            if !card.isHovered { scheduleDismiss(after: Self.warningDismissSeconds) }
        }
    }

    /// Holds the card open, like any other edit, until the window closes.
    private func openCoverWindow(for editor: any CaptureEditing) {
        // One window at a time; it may belong to an earlier capture.
        if let coverWindow {
            coverWindow.makeKeyAndOrderFront(nil)
            return
        }
        guard !isEditing, !isDismissing, let card, self.editor?.id == editor.id else { return }
        isEditing = true
        dismissal.cancel()
        card.setEditing(true)
        Task {
            guard let image = try? await editor.imageToCover() else {
                if endCovering(editor.id) { card.showEditFailure() }
                return
            }
            guard self.editor?.id == editor.id, !isDismissing, coverWindow == nil else { return }
            showCoverWindow(image, for: editor, card: card)
        }
    }

    private func showCoverWindow(_ image: CGImage, for editor: any CaptureEditing, card: ThumbnailPreviewView) {
        let window = CoverWindow(
            image: image,
            on: panel?.screen ?? NSScreen.main,
            apply: { [weak self] regions in
                let edit = try await editor.cover(regions)
                guard let self, self.editor?.id == editor.id, !self.isDismissing else {
                    return Self.message(for: edit)
                }
                self.currentFileURL = edit.fileURL
                card.show(edit, done: "Covered", framed: nil)
                return nil
            },
            onClose: { [weak self] in
                self?.coverWindow = nil
                self?.endCovering(editor.id)
            }
        )
        coverWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Lets the card close again. Returns false when another card has replaced it.
    @discardableResult
    private func endCovering(_ editorID: UUID) -> Bool {
        guard editor?.id == editorID, !isDismissing, let card else { return false }
        isEditing = false
        card.setEditing(false)
        if !card.isHovered { scheduleDismiss(after: Self.warningDismissSeconds) }
        return true
    }

    /// What the card would have said if it were still open. Nil when everything that could change did.
    private static func message(for edit: CaptureEdit) -> String? {
        switch (edit.fileUpdate, edit.clipboardUpdated) {
        case (.updated, _), (.notKept, true):
            return nil
        case (.leftUnchanged, true):
            return "Only the clipboard was covered. The saved file was moved, edited, or locked."
        case (.leftUnchanged, false):
            return "Nothing was covered. The saved file was moved, edited, or locked."
        case (.notKept, false):
            return "The clipboard changed or could not be updated."
        }
    }

    private func scheduleDismiss(after seconds: TimeInterval) {
        dismissal.schedule(after: seconds) { [weak self] in self?.animateOut() }
    }

    private func openInPreview() {
        guard !isDismissing, !isEditing else { return }
        if let url = currentFileURL {
            NSWorkspace.shared.open(url)
        }
        animateOut()
    }

    private func animateOut() {
        guard !isDismissing, let panel = self.panel else { return }
        isDismissing = true
        dismissal.cancel()

        let exitFrame = panel.frame.offsetBy(dx: panel.frame.width + 30, dy: 0)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(exitFrame, display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                panel.orderOut(nil)
                if self?.panel === panel {
                    self?.panel = nil
                    self?.card = nil
                    // Releases the capture held for editing.
                    self?.editor = nil
                    self?.isDismissing = false
                }
            }
        })
    }

    private func dismissImmediately() {
        isDismissing = false
        dismissal.cancel()
        panel?.orderOut(nil)
        panel = nil
        card = nil
        editor = nil
        isEditing = false
    }

    private static func makeSymbolImage(_ symbolName: String, label: String) -> NSImage {
        let size = NSSize(width: 204, height: 128)
        return NSImage(size: size, flipped: false) { rect in
            NSColor(calibratedWhite: 0.14, alpha: 1.0).setFill()
            rect.fill()
            if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: label) {
                let config = NSImage.SymbolConfiguration(pointSize: 34, weight: .medium)
                    .applying(.init(paletteColors: [.white]))
                let styled = sym.withSymbolConfiguration(config) ?? sym
                let symSize = styled.size
                let drawRect = NSRect(
                    x: (rect.width - symSize.width) / 2,
                    y: (rect.height - symSize.height) / 2,
                    width: symSize.width,
                    height: symSize.height
                )
                styled.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 0.45)
            }
            return true
        }
    }
}
