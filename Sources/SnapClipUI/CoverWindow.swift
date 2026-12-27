import AppKit
import SnapClipCore

/// Shows one capture large enough to drag boxes over the parts that should be hidden.
@MainActor
final class CoverWindow: NSPanel, NSWindowDelegate {
    /// Applies the boxes. Returns a message when the user must still be told something, or nil to close.
    typealias Apply = @MainActor ([CGRect]) async throws -> String?

    private let apply: Apply
    private var onClose: (() -> Void)?
    private let canvas: CoverCanvasView
    private let hint = NSTextField(labelWithString: "Drag over anything you want to hide.")
    private lazy var undoButton = NSButton(title: "Undo", target: self, action: #selector(undoPressed))
    private lazy var cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
    private lazy var coverButton = NSButton(title: "Cover", target: self, action: #selector(coverPressed))
    private var isApplying = false

    init(image: CGImage, on screen: NSScreen?, apply: @escaping Apply, onClose: @escaping () -> Void) {
        self.apply = apply
        self.onClose = onClose
        let barHeight: CGFloat = 48
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Actual size when it fits; small captures are enlarged so there is something to aim at.
        let pixelsPerPoint = screen?.backingScaleFactor ?? 1
        let available = CGRect(x: 0, y: 0, width: visible.width * 0.85, height: visible.height * 0.85 - barHeight)
        let natural = CGSize(width: CGFloat(image.width) / pixelsPerPoint, height: CGFloat(image.height) / pixelsPerPoint)
        let fitted = CoverSelection(imageSize: natural, in: available, maxScale: 3).imageRect.size
        let grow = min(1, max(natural.width, 600) / max(fitted.width, 1))
        let canvasSize = CGSize(width: max(fitted.width * grow, 440), height: max(fitted.height * grow, 200))
        canvas = CoverCanvasView(
            frame: NSRect(x: 0, y: barHeight, width: canvasSize.width, height: canvasSize.height),
            image: image
        )
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: canvasSize.width, height: canvasSize.height + barHeight),
            // A panel that does not activate leaves the user's app in front and still takes the keyboard.
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = "Cover Areas"
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        delegate = self
        canvas.onChange = { [weak self] in self?.updateControls() }

        let content = NSView(frame: NSRect(origin: .zero, size: contentLayoutRect.size))
        content.addSubview(canvas)
        content.addSubview(makeBar(width: canvasSize.width, height: barHeight))
        contentView = content
        initialFirstResponder = canvas
        updateControls()
        setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
    }

    override var canBecomeKey: Bool { true }

    private func makeBar(width: CGFloat, height: CGFloat) -> NSView {
        hint.lineBreakMode = .byTruncatingTail
        hint.textColor = .secondaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cancelButton.keyEquivalent = "\u{1b}"
        coverButton.keyEquivalent = "\r"
        undoButton.toolTip = "Remove the last box (⌘Z)"

        let controls = NSStackView(views: [hint, undoButton, cancelButton, coverButton])
        controls.orientation = .horizontal
        controls.distribution = .fill
        controls.spacing = 8
        controls.translatesAutoresizingMaskIntoConstraints = false

        let bar = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        bar.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
            controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    private func updateControls() {
        undoButton.isEnabled = !canvas.regions.isEmpty && !isApplying
        coverButton.isEnabled = !canvas.regions.isEmpty && !isApplying
        cancelButton.isEnabled = !isApplying
        canvas.isLocked = isApplying
    }

    /// The process has no main menu, so the shortcut is handled here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoPressed()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func undoPressed() {
        guard !isApplying else { return }
        canvas.removeLast()
    }

    @objc private func cancelPressed() {
        guard !isApplying else { return }
        close()
    }

    @objc private func coverPressed() {
        guard !isApplying, !canvas.regions.isEmpty else { return }
        isApplying = true
        updateControls()
        Task {
            do {
                if let message = try await apply(canvas.regions) {
                    finish(saying: message)
                } else {
                    close()
                }
            } catch {
                isApplying = false
                updateControls()
                show("Could not cover: nothing was changed.")
            }
        }
    }

    /// The edit is done but only part of it could be applied, so the window stays to say so.
    private func finish(saying message: String) {
        show(message)
        undoButton.isHidden = true
        coverButton.isHidden = true
        cancelButton.title = "Close"
        cancelButton.isEnabled = true
        isApplying = false
        canvas.isLocked = true
    }

    private func show(_ message: String) {
        hint.stringValue = message
        hint.toolTip = message
        hint.textColor = .labelColor
        NSAccessibility.post(element: hint, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !isApplying }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
    }
}

/// Draws the capture and the boxes dragged over it.
@MainActor
private final class CoverCanvasView: NSView {
    var onChange: (() -> Void)?
    var isLocked = false
    private(set) var regions: [CGRect] = []
    private let image: CGImage
    private var drag: (start: NSPoint, end: NSPoint)?

    private var selection: CoverSelection {
        CoverSelection(
            imageSize: CGSize(width: image.width, height: image.height), in: bounds, maxScale: .greatestFiniteMagnitude
        )
    }

    init(frame: NSRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
        // A separate layer holds the picture, so dragging redraws only the boxes.
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        let picture = CALayer()
        picture.contents = image
        picture.contentsGravity = .resize
        picture.magnificationFilter = .nearest
        picture.minificationFilter = .trilinear
        picture.frame = selection.imageRect
        layer?.addSublayer(picture)
        let boxes = BoxesView(frame: bounds)
        boxes.canvas = self
        addSubview(boxes)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Screenshot. Drag over anything you want to hide.")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func removeLast() {
        guard !regions.isEmpty else { return }
        regions.removeLast()
        changed()
    }

    private func changed() {
        subviews.first?.needsDisplay = true
        onChange?()
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(selection.imageRect, cursor: .crosshair) }

    override func mouseDown(with event: NSEvent) {
        guard !isLocked else { return }
        let point = convert(event.locationInWindow, from: nil)
        drag = (point, point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard drag != nil else { return }
        drag?.end = convert(event.locationInWindow, from: nil)
        subviews.first?.needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        let end = convert(event.locationInWindow, from: nil)
        if !isLocked, let region = selection.region(from: drag.start, to: end) { regions.append(region) }
        changed()
    }

    fileprivate func drawBoxes() {
        for region in regions { draw(region, opacity: 1) }
        // See-through while dragging, so the text under it can still be lined up.
        if let drag, let region = selection.region(from: drag.start, to: drag.end) { draw(region, opacity: 0.6) }
    }

    private func draw(_ region: CGRect, opacity: CGFloat) {
        let rect = selection.viewRect(for: region)
        NSColor.black.withAlphaComponent(opacity).setFill()
        rect.fill()
        // Without an outline a box on a dark screenshot could not be seen.
        NSColor.white.withAlphaComponent(0.7).setStroke()
        NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

/// Transparent layer above the picture. Mouse events go to the canvas.
@MainActor
private final class BoxesView: NSView {
    weak var canvas: CoverCanvasView?
    override func draw(_ dirtyRect: NSRect) { canvas?.drawBoxes() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
