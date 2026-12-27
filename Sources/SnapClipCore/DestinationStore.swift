import Darwin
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
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return false }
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
        // Never overwrite a file created after the name lookup. Only EXDEV warrants a copy.
        do {
            try moveExclusively(sourceURL, to: destURL)
            return destURL
        } catch let error as POSIXError where error.code == .EXDEV {
            return try copyAcrossVolumes(from: sourceURL, to: destURL) { try fm.removeItem(at: $0) }
        }
    }

    private func moveExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func copyAcrossVolumes(from source: URL, to destination: URL, removeSource: (URL) throws -> Void) throws -> URL {
        try publishReplacement(from: source, matching: FileRevision(source), to: destination, create: {
            try FileManager.default.copyItem(at: source, to: $0)
        }, removeSource: removeSource)
    }

    func replaceFormat(of source: URL, matching revision: FileRevision, with data: Data, named name: String) throws -> URL {
        let destination = uniqueDestinationURL(for: name, in: source.deletingLastPathComponent())
        return try publishReplacement(from: source, matching: revision, to: destination, create: {
            try data.write(to: $0)
        }, removeSource: { try FileManager.default.removeItem(at: $0) })
    }

    private func publishReplacement(
        from source: URL, matching original: FileRevision, to destination: URL,
        create: (URL) throws -> Void, removeSource: (URL) throws -> Void
    ) throws -> URL {
        let fm = FileManager.default
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".snapclip-tmp-\(UUID())")
        defer { try? fm.removeItem(at: temp) }
        try create(temp)
        let copy = try FileRevision(temp)
        try original.check(source)
        try moveExclusively(temp, to: destination)
        do {
            try copy.check(destination)
            try original.check(source)
            try removeSource(source)
        } catch {
            // Roll back only while the original and our published copy are both intact.
            try original.check(source)
            try copy.check(destination)
            try fm.removeItem(at: destination)
            throw error
        }
        return destination
    }

    /// A user's existing video must survive even if cleaning stops between header writes.
    func replaceMovie(_ original: URL, prepare: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let temp = original.deletingLastPathComponent().appendingPathComponent(".snapclip-tmp-\(UUID())")
        let revision = try FileRevision(original)
        let created = try fm.attributesOfItem(atPath: original.path)[.creationDate]
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: original, to: temp)
        try prepare(temp)
        if let created {
            try fm.setAttributes([.creationDate: created], ofItemAtPath: temp.path)
        }
        try revision.check(original)
        guard rename(temp.path, original.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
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
            try moveExclusively(tempURL, to: destURL)
            return destURL
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Atomically replaces the bytes of an existing file and keeps its permissions.
    public func overwrite(_ url: URL, with data: Data) throws {
        try overwrite(url, with: data, matching: FileRevision(url))
    }

    func overwrite(_ url: URL, with data: Data, matching revision: FileRevision) throws {
        let fm = FileManager.default
        let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions]
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".snapclip-tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tempURL)
            if let permissions { try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: tempURL.path) }
            try revision.check(url)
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
