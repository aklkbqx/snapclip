import AppKit
import Foundation
import SnapClipCore

/// Interactive floating preview view supporting click-to-open, drag-to-drop, swipe/right-click dismiss, and hover quick actions.
@MainActor
final class ThumbnailPreviewView: NSView, NSDraggingSource {
    private var image: NSImage
    private var fileURL: URL?
    private let mediaKind: PreviewMediaKind
    private let onClick: () -> Void
    private let onDismiss: () -> Void
    private let onTrash: (() -> Void)?
    private let onRedact: (() -> Void)?
    private let onCover: (() -> Void)?
    private let onFrameChange: ((Bool) -> Void)?
    private let onHoverChange: (Bool) -> Void

    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false
    private(set) var isHovered = false
    private var trackingArea: NSTrackingArea?
    private var closeButton: NSButton?
    private var trashButton: NSButton?
    private var redactButton: NSButton?
    private var coverButton: NSButton?
    private var frameButton: NSButton?
    private var isFramed = false
    private var isEditing = false
    private var badge: (text: String, isWarning: Bool)?

    private var actionButtons: [NSButton] {
        [closeButton, trashButton, redactButton, coverButton, frameButton].compactMap { $0 }
    }

    init(
        frame: NSRect,
        image: NSImage,
        fileURL: URL?,
        mediaKind: PreviewMediaKind = .image,
        onClick: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onTrash: (() -> Void)?,
        onRedact: (() -> Void)? = nil,
        onCover: (() -> Void)? = nil,
        onFrameChange: ((Bool) -> Void)? = nil,
        onHoverChange: @escaping (Bool) -> Void
    ) {
        self.image = image
        self.fileURL = fileURL
        self.mediaKind = mediaKind
        self.onClick = onClick
        self.onDismiss = onDismiss
        self.onTrash = onTrash
        self.onRedact = onRedact
        self.onCover = onCover
        self.onFrameChange = onFrameChange
        self.onHoverChange = onHoverChange
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.94).cgColor

        switch (mediaKind, fileURL) {
        case (.video, .some):
            toolTip = "Click to open recording, drag to another app, right-click to dismiss"
        case (.image, .some):
            toolTip = "Click to open, drag the file, or Option-drag only the image"
        case (.blocked, _):
            toolTip = "Metadata could not be removed, so this capture was not copied or saved. The original is in SnapClip's failed folder."
        default:
            toolTip = "Drag to another app, right-click to dismiss"
        }

        setupActionButtons()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupActionButtons() {
        let buttonSize: CGFloat = 22
        let padding: CGFloat = 8
        let closeBtn = makeActionButton(
            symbolName: "xmark",
            accessibilityLabel: "Dismiss preview",
            action: #selector(handleClosePressed)
        )
        closeBtn.frame = NSRect(
            x: bounds.width - buttonSize - padding,
            y: bounds.height - buttonSize - padding,
            width: buttonSize,
            height: buttonSize
        )
        closeBtn.autoresizingMask = [.minXMargin, .minYMargin]
        addSubview(closeBtn)
        closeButton = closeBtn

        if fileURL != nil, onTrash != nil {
            let trashLabel: String
            switch mediaKind {
            case .video: trashLabel = "Move recording to Trash"
            case .image, .blocked: trashLabel = "Move screenshot to Trash"
            }
            let trashBtn = makeActionButton(
                symbolName: "trash",
                accessibilityLabel: trashLabel,
                action: #selector(handleTrashPressed)
            )
            trashBtn.frame = NSRect(
                x: closeBtn.frame.minX - buttonSize - 6,
                y: closeBtn.frame.minY,
                width: buttonSize,
                height: buttonSize
            )
            trashBtn.autoresizingMask = [.minXMargin, .minYMargin]
            addSubview(trashBtn)
            trashButton = trashBtn
        }

        // Bottom row: narrow cards have no room left at the top.
        if onFrameChange != nil {
            let button = makeActionButton(
                symbolName: "photo.artframe",
                accessibilityLabel: "Add presentation frame",
                action: #selector(handleFramePressed)
            )
            button.frame = NSRect(x: closeBtn.frame.minX, y: padding, width: buttonSize, height: buttonSize)
            button.autoresizingMask = [.minXMargin, .maxYMargin]
            addSubview(button)
            frameButton = button
        }
        if onCover != nil {
            let button = makeActionButton(
                symbolName: "rectangle.dashed",
                accessibilityLabel: "Choose areas to cover",
                action: #selector(handleCoverPressed)
            )
            button.frame = NSRect(
                x: closeBtn.frame.minX - buttonSize - 6, y: padding, width: buttonSize, height: buttonSize
            )
            button.autoresizingMask = [.minXMargin, .maxYMargin]
            addSubview(button)
            coverButton = button
        }
    }

    /// Replaces the badge and offers a redact button that stays visible without hovering.
    func showSensitiveTextWarning(_ kinds: [SensitiveTextKind]) {
        guard onRedact != nil, redactButton == nil else { return }
        let buttonSize: CGFloat = 22
        let padding: CGFloat = 8
        let found = kinds.map { $0.label.lowercased() }.joined(separator: ", ")
        let button = makeActionButton(
            symbolName: "eye.slash.fill",
            accessibilityLabel: "Cover sensitive text (\(found)) in the clipboard and the saved file",
            action: #selector(handleRedactPressed)
        )
        button.frame = NSRect(
            x: bounds.width - buttonSize * 3 - padding - 12,
            y: padding,
            width: buttonSize,
            height: buttonSize
        )
        button.autoresizingMask = [.minXMargin, .maxYMargin]
        button.layer?.backgroundColor = Self.warningColor.cgColor
        button.contentTintColor = .black
        button.isEnabled = !isEditing
        button.alphaValue = 1
        button.isHidden = false
        addSubview(button)
        redactButton = button
        if badge?.isWarning != true { setBadge("Sensitive", isWarning: true) }
        toolTip = "This capture may show: \(found). Check before sharing."
    }

    func setEditing(_ editing: Bool) {
        isEditing = editing
        actionButtons.forEach { $0.isEnabled = !editing }
    }

    func show(_ edit: CaptureEdit, done: String, framed: Bool?) {
        if let updated = NSImage(data: edit.imageData) { image = updated }
        fileURL = edit.fileURL
        trashButton?.isEnabled = fileURL != nil
        if let framed {
            isFramed = framed
            let label = framed ? "Remove presentation frame" : "Add presentation frame"
            frameButton?.toolTip = label
            frameButton?.setAccessibilityLabel(label)
        }
        if !edit.sensitiveTextRemains {
            redactButton?.removeFromSuperview()
            redactButton = nil
        }

        if edit.fileUpdate == .leftUnchanged {
            setBadge("File unchanged", isWarning: true)
            toolTip = "The saved file was moved, edited, or locked, so it does not have this change."
                + (edit.clipboardUpdated ? " The clipboard does." : " The clipboard could not be updated either.")
        } else if !edit.clipboardUpdated {
            setBadge("Not copied", isWarning: true)
            toolTip = "The clipboard could not be updated."
        } else if redactButton != nil {
            // Framing hides nothing, and boxes drawn by hand can miss some of it, so the warning stays.
            setBadge("Sensitive", isWarning: true)
        } else {
            setBadge(done, isWarning: false)
            toolTip = fileURL == nil ? "Drag to another app, right-click to dismiss"
                : "Click to open, drag the file, or Option-drag only the image"
        }
        needsDisplay = true
    }

    func showCopyFailure() {
        setBadge("Saved only", isWarning: true)
        toolTip = "Saved to disk. The clipboard could not be updated."
    }

    func showEditFailure() {
        setBadge("Edit failed", isWarning: true)
        toolTip = "Nothing was changed in the clipboard or the saved file."
    }

    private static let warningColor = NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.18, alpha: 1)

    private func setBadge(_ text: String, isWarning: Bool) {
        badge = (text, isWarning)
        setAccessibilityLabel(text)
        needsDisplay = true
    }

    private func makeActionButton(
        symbolName: String,
        accessibilityLabel: String,
        action: Selector
    ) -> NSButton {
        let btn = NSButton(frame: .zero)
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 11
        btn.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.82).cgColor
        btn.contentTintColor = .white
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel) {
            let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
            btn.image = sym.withSymbolConfiguration(config)
        } else {
            btn.title = symbolName == "xmark" ? "×" : "⌫"
        }
        btn.toolTip = accessibilityLabel
        btn.setAccessibilityLabel(accessibilityLabel)
        btn.target = self
        btn.action = action
        btn.alphaValue = 0.0
        btn.isHidden = true
        return btn
    }

    @objc private func handleClosePressed() {
        onDismiss()
    }

    @objc private func handleTrashPressed() {
        onTrash?()
    }

    @objc private func handleRedactPressed() {
        onRedact?()
    }

    @objc private func handleCoverPressed() {
        onCover?()
    }

    @objc private func handleFramePressed() {
        onFrameChange?(!isFramed)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        onHoverChange(true)
        layer?.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
        setActionButtonsVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        onHoverChange(false)
        layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        setActionButtonsVisible(false)
    }

    private func setActionButtonsVisible(_ visible: Bool) {
        // The redact button is part of the warning, so hovering does not control it.
        let buttons = actionButtons.filter { $0 !== redactButton }
        for btn in buttons {
            if visible { btn.isHidden = false }
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            for btn in buttons {
                btn.animator().alphaValue = visible ? 1.0 : 0.0
            }
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isHovered else { return }
                self.actionButtons.filter { $0 !== self.redactButton }.forEach { $0.isHidden = true }
            }
        })
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let insetBounds = bounds.insetBy(dx: 4, dy: 4)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .high
        let clipPath = NSBezierPath(roundedRect: insetBounds, xRadius: 8, yRadius: 8)
        clipPath.addClip()

        let imgSize = image.size
        if imgSize.width > 0 && imgSize.height > 0 {
            let viewRatio = insetBounds.width / max(insetBounds.height, 1)
            let imgRatio = imgSize.width / max(imgSize.height, 1)
            let ratioDelta = max(viewRatio / imgRatio, imgRatio / viewRatio)
            // Use aspect-fit for extreme wide/tall captures so edges stay visible; aspect-fill otherwise.
            // A frame is only recognizable when all four sides show.
            let scale = ratioDelta > 1.65 || isFramed
                ? min(insetBounds.width / imgSize.width, insetBounds.height / imgSize.height)
                : max(insetBounds.width / imgSize.width, insetBounds.height / imgSize.height)

            let drawW = imgSize.width * scale
            let drawH = imgSize.height * scale
            let rawRect = NSRect(
                x: insetBounds.midX - drawW / 2,
                y: insetBounds.midY - drawH / 2,
                width: drawW,
                height: drawH
            )
            let drawRect = backingAlignedRect(rawRect, options: .alignAllEdgesNearest)
            image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()

        if case .video = mediaKind {
            drawVideoPlayOverlay(in: insetBounds)
        }
        drawStatusBadge()
    }

    private func drawVideoPlayOverlay(in rect: NSRect) {
        let circleSize: CGFloat = 28
        let rawCircleRect = NSRect(
            x: rect.midX - circleSize / 2,
            y: rect.midY - circleSize / 2,
            width: circleSize,
            height: circleSize
        )
        let circleRect = backingAlignedRect(rawCircleRect, options: .alignAllEdgesNearest)
        let circlePath = NSBezierPath(ovalIn: circleRect)
        NSColor(calibratedWhite: 0.05, alpha: 0.72).setFill()
        circlePath.fill()
        NSColor.white.withAlphaComponent(0.65).setStroke()
        circlePath.lineWidth = 1.0
        circlePath.stroke()

        if let sym = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play") {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            let styled = sym.withSymbolConfiguration(config) ?? sym
            let symSize = styled.size
            let rawIconRect = NSRect(
                x: circleRect.midX - symSize.width / 2 + 1,
                y: circleRect.midY - symSize.height / 2,
                width: symSize.width,
                height: symSize.height
            )
            let iconRect = backingAlignedRect(rawIconRect, options: .alignAllEdgesNearest)
            styled.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 0.95)
        }
    }

    private var defaultBadgeText: String {
        switch mediaKind {
        case .image:
            return "Copied"
        case .blocked:
            return "Not copied"
        case .video(let duration, let copiedToClipboard):
            let statusWord = copiedToClipboard ? "Copied" : "Saved"
            if let duration, duration > 0 {
                let totalSeconds = max(1, Int(duration.rounded()))
                return String(format: "%@ · %d:%02d", statusWord, totalSeconds / 60, totalSeconds % 60)
            } else {
                return statusWord
            }
        }
    }

    private func drawStatusBadge() {
        let isWarning = badge?.isWarning ?? false
        let badgeText = (badge?.text ?? defaultBadgeText) as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: isWarning ? NSColor.black : NSColor.white
        ]
        let textSize = badgeText.size(withAttributes: attrs)
        var rawBadgeRect = NSRect(
            x: 10,
            y: bounds.height - textSize.height - 14,
            width: textSize.width + 12,
            height: textSize.height + 4
        )
        // On a narrow card the badge would run under the top buttons, so it sits below them instead.
        if let button = [trashButton, closeButton].compactMap({ $0 }).first(where: {
            $0.frame.intersects(rawBadgeRect)
        }) {
            rawBadgeRect.origin.y = button.frame.minY - rawBadgeRect.height - 4
        }
        let badgeRect = backingAlignedRect(rawBadgeRect, options: .alignAllEdgesNearest)
        (isWarning ? Self.warningColor : NSColor(calibratedWhite: 0.05, alpha: 0.78)).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6).fill()
        badgeText.draw(
            at: NSPoint(x: badgeRect.minX + 6, y: badgeRect.minY + 2),
            withAttributes: attrs
        )
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !didStartDrag else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dx = current.x - start.x
        let dy = current.y - start.y
        if hypot(dx, dy) < 5 { return }

        if dx > 28 && abs(dy) < 24 {
            didStartDrag = true
            onDismiss()
            return
        }

        didStartDrag = true
        // There is no safe file or image to hand to another app.
        if case .blocked = mediaKind { return }
        // Mid-edit the file may still hold the pixels being covered.
        if isEditing { return }
        let writer: any NSPasteboardWriting
        switch PreviewDrag.payload(for: mediaKind, hasFile: fileURL != nil, option: event.modifierFlags.contains(.option)) {
        case .file:
            guard let fileURL else { return }
            writer = fileURL as NSURL
        case .image:
            writer = image
        case .none:
            return
        }
        let draggingItem = NSDraggingItem(pasteboardWriter: writer)
        draggingItem.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        if !didStartDrag {
            onClick()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onDismiss()
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        return .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        onDismiss()
    }
}
