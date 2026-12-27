import AppKit
import Foundation

/// One capture can update only its own pasteboard revision. Check after encoding, beside the write.
@MainActor
final class ClipboardLease {
    private let board: NSPasteboard
    private let isCurrent: @Sendable () -> Bool
    private var revision: Int

    init(board: NSPasteboard, isCurrent: @escaping @Sendable () -> Bool) {
        self.board = board
        self.isCurrent = isCurrent
        revision = board.changeCount
    }

    func write(_ item: any NSPasteboardWriting, options: NSPasteboard.ContentsOptions) -> Bool {
        guard !Task.isCancelled, isCurrent(), revision == board.changeCount else { return false }
        revision = board.prepareForNewContents(with: options)
        guard board.changeCount == revision, board.writeObjects([item]) else { return false }
        return board.changeCount == revision
    }
}

struct ClipboardDelivery: Sendable {
    let writer: any PasteboardWriting
    let isCurrent: @Sendable () -> Bool
    let includeTiff: Bool

    func copy(_ artifact: CapturedArtifact) async -> Bool {
        for attempt in 0..<2 {
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
            }
            guard !Task.isCancelled, isCurrent() else { return false }
            if await writer.writeImage(data: artifact.data, contentType: artifact.contentType, includeTiff: includeTiff) {
                return true
            }
        }
        return false
    }
}

/// Hand off verified pixels before discarding the last on-disk copy.
public protocol CaptureRecovering: Sendable {
    @MainActor func offerRecovery(
        data: Data, fileExtension: String, retry: @escaping @Sendable () async -> Bool
    ) -> Bool
}
