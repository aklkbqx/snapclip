import AppKit
import UniformTypeIdentifiers

/// Owns a failed copy independently of the auto-dismissing thumbnail.
@MainActor
final class RecoveryPanel: NSPanel {
    private let bytes: Data
    private let suffix: String
    private let retry: @Sendable () async -> Bool
    private let finished: () -> Void
    private let status = NSTextField(labelWithString: "SnapClip couldn't copy this screenshot.")
    private lazy var copyButton = NSButton(title: "Retry Copy", target: self, action: #selector(copyAgain))
    private lazy var saveButton = NSButton(title: "Save As…", target: self, action: #selector(saveImage))
    private lazy var discardButton = NSButton(title: "Discard", target: self, action: #selector(discard))

    init(data: Data, suffix: String, retry: @escaping @Sendable () async -> Bool, finished: @escaping () -> Void) {
        self.bytes = data
        self.suffix = suffix
        self.retry = retry
        self.finished = finished
        super.init(contentRect: NSRect(x: 0, y: 0, width: 410, height: 144),
                   styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Screenshot not copied · " + Date().formatted(date: .omitted, time: .standard)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        status.font = .boldSystemFont(ofSize: 14)
        let note = NSTextField(labelWithString: "Available until you choose an action or quit SnapClip.")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 12)
        copyButton.keyEquivalent = "\r"
        saveButton.keyEquivalent = "s"
        saveButton.keyEquivalentModifierMask = .command
        let row = NSStackView(views: [discardButton, saveButton, copyButton])
        let controls = NSStackView(views: [status, note, row])
        controls.orientation = .vertical
        controls.spacing = 12
        controls.translatesAutoresizingMaskIntoConstraints = false
        if let contentView {
            contentView.addSubview(controls)
            NSLayoutConstraint.activate([
                controls.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                controls.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
            ])
        }
        center()
    }

    func showStagingNotice() {
        title = "More screenshots remain in staging"
    }

    override var canBecomeKey: Bool { true }

    private func busy(_ value: Bool) {
        for button in [copyButton, saveButton, discardButton] { button.isEnabled = !value }
    }

    @objc private func copyAgain() {
        busy(true)
        Task {
            if await retry() {
                discard()
            } else {
                status.stringValue = "Copy failed. Try saving the screenshot."
                busy(false)
            }
        }
    }

    @objc private func saveImage() {
        let save = NSSavePanel()
        save.nameFieldStringValue = "image.\(suffix)"
        if let type = UTType(filenameExtension: suffix) { save.allowedContentTypes = [type] }
        save.beginSheetModal(for: self) { [weak self] response in
            guard let self, response == .OK, let url = save.url else { return }
            do {
                try self.bytes.write(to: url, options: .atomic)
                self.discard()
            } catch {
                self.status.stringValue = "Save failed. Choose another folder."
            }
        }
    }

    @objc private func discard() {
        orderOut(nil)
        finished()
    }
}
