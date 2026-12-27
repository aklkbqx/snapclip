import Foundation

/// Manages chronological discovery, collision-safe placement, and trash operations for staged media files.
public struct DestinationStore: Sendable {
    public init() {}

    /// Lists supported media URLs in `directory` ordered oldest-first so rapid captures preserve final order.
    public func sortedMediaURLs(in directory: URL, includeVideos: Bool = true) -> [URL] {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let filtered = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            if SupportedMedia.isImage(extension: ext) { return true }
            return includeVideos && SupportedMedia.isVideo(extension: ext)
        }

        return filtered.sorted { lhs, rhs in
            let lDate = captureTimestamp(for: lhs)
            let rDate = captureTimestamp(for: rhs)
            if lDate != rDate {
                return lDate < rDate
            }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }

    /// Resolves a collision-safe destination path in `directory`, checking `(2)...(99)` and falling back to a unique timestamp suffix.
    public func uniqueDestinationURL(for fileName: String, in directory: URL) -> URL {
        let candidate = directory.appendingPathComponent(fileName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }

        let ext = candidate.pathExtension
        let base = candidate.deletingPathExtension().lastPathComponent
        for idx in 2...99 {
            let numbered = ext.isEmpty ? "\(base) (\(idx))" : "\(base) (\(idx)).\(ext)"
            let numberedURL = directory.appendingPathComponent(numbered)
            if !fm.fileExists(atPath: numberedURL.path) {
                return numberedURL
            }
        }

        let suffix = UUID().uuidString.prefix(8)
        let fallbackName = ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
        return directory.appendingPathComponent(fallbackName)
    }

    /// Moves a staged file to `directory` safely, including cross-volume atomic fallback.
    ///
    /// `fileName` renames the file as it moves; the staged name is kept when it is nil.
    public func moveToDestination(
        from sourceURL: URL,
        toDirectory directory: URL,
        fileName: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let destURL = uniqueDestinationURL(for: fileName ?? sourceURL.lastPathComponent, in: directory)
        do {
            try fm.moveItem(at: sourceURL, to: destURL)
            return destURL
        } catch {
            // Cross-volume moves can fail if staging and destination reside on different filesystems.
            let tempURL = directory.appendingPathComponent(".snapclip-tmp-\(UUID().uuidString)")
            try fm.copyItem(at: sourceURL, to: tempURL)
            do {
                try fm.moveItem(at: tempURL, to: destURL)
                try? fm.removeItem(at: sourceURL)
                return destURL
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
        }
    }

    /// Writes `data` as a new file, so it carries none of the extended attributes macOS put on the staged capture.
    public func writeToDestination(_ data: Data, fileName: String, toDirectory directory: URL) throws -> URL {
        try placeNewFile(named: fileName, in: directory) { try data.write(to: $0) }
    }

    /// Copies a file and gives it its final name only after `prepare` has changed the copy. A failure leaves no copy.
    public func copyToDestination(
        _ sourceURL: URL,
        fileName: String,
        toDirectory directory: URL,
        prepare: (URL) throws -> Void
    ) throws -> URL {
        let fm = FileManager.default
        return try placeNewFile(named: fileName, in: directory) { copy in
            try fm.copyItem(at: sourceURL, to: copy)
            // The copy of a locked or read-only file is locked or read-only too.
            try? fm.setAttributes([.immutable: false], ofItemAtPath: copy.path)
            let mode = try fm.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int ?? 0o600
            try fm.setAttributes([.posixPermissions: mode | 0o200], ofItemAtPath: copy.path)
            try prepare(copy)
            // A copy keeps the original's dates, which tell when it was recorded.
            let now = Date()
            try fm.setAttributes([.creationDate: now, .modificationDate: now], ofItemAtPath: copy.path)
        }
    }

    /// Lets `create` write a hidden temporary file, then moves it to a free name. A failure leaves nothing behind.
    private func placeNewFile(named fileName: String, in directory: URL, create: (URL) throws -> Void) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let tempURL = directory.appendingPathComponent(".snapclip-tmp-\(UUID().uuidString)")
        do {
            try create(tempURL)
            let destURL = uniqueDestinationURL(for: fileName, in: directory)
            try fm.moveItem(at: tempURL, to: destURL)
            return destURL
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Atomically replaces the bytes of an existing file and keeps its permissions.
    public func overwrite(_ url: URL, with data: Data) throws {
        let fm = FileManager.default
        let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions]
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".snapclip-tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tempURL)
            if let permissions { try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: tempURL.path) }
            // rename(2) swaps the file atomically; FileManager.replaceItemAt would carry the old extended attributes over.
            guard rename(tempURL.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Moves a file to the user's macOS Trash instead of permanently unlinking it.
    @discardableResult
    public func trashFile(at url: URL) throws -> URL? {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
        return resultingURL as URL?
    }

    private func captureTimestamp(for url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }
}
