import Foundation

public enum MovieCleanerError: LocalizedError, Equatable {
    case malformed(String)
    case unsupported(String)
    case notClean
    case system(String)

    public var errorDescription: String? {
        switch self {
        case .malformed(let detail): "The recording is damaged: \(detail)"
        case .unsupported(let detail): "The recording has a part SnapClip does not know how to clean: \(detail)"
        case .notClean: "The recording still had metadata after cleaning"
        case .system(let detail): detail
        }
    }
}

/// Removes metadata from a QuickTime or MP4 recording inside the file itself.
///
/// Only bytes in the movie header change and no box changes size, so the audio and video samples, and every offset
/// that points at them, stay as they were. A recording of several gigabytes needs no second copy on disk.
public enum MovieMetadataCleaner {
    /// Cleans the recording at `url`. The whole structure is checked before the first byte is written.
    public static func clean(_ url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        let patches = try plan(handle)
        for patch in patches {
            try handle.seek(toOffset: patch.offset)
            try handle.write(contentsOf: patch.bytes)
        }
        try handle.synchronize()
        guard try plan(handle).isEmpty else { throw MovieCleanerError.notClean }
        try removeExtendedAttributes(from: url)
    }

    /// Bytes to overwrite at an absolute file offset.
    struct Patch: Equatable {
        let offset: UInt64
        let bytes: Data
    }

    private struct Box {
        let type: String
        /// Where the box starts, including its header.
        let start: Int
        let body: Range<Int>
    }

    /// A 3 GB screen recording has a header of about 3 MB, so anything near this is not a normal recording.
    private static let maximumHeaderSize: UInt64 = 256 << 20
    private static let maximumPaddingSize: UInt64 = 16 << 20

    // MARK: - Planning

    /// Lists the writes that would clean the file. It is empty for a file that is already clean.
    static func plan(_ handle: FileHandle) throws -> [Patch] {
        let fileSize = try handle.seekToEnd()
        var patches: [Patch] = []
        var movieHeaders = 0
        var offset: UInt64 = 0

        while offset < fileSize {
            let header = try read(handle, at: offset, count: Int(min(16, fileSize - offset)))
            guard header.count >= 8 else { throw MovieCleanerError.malformed("cut off box header") }
            let type = fourCC(header, at: 4)
            var headerSize: UInt64 = 8
            var size = UInt64(bigEndian32(header, at: 0))
            if size == 1 {
                guard header.count == 16 else { throw MovieCleanerError.malformed("cut off box header") }
                size = UInt64(bigEndian32(header, at: 8)) << 32 | UInt64(bigEndian32(header, at: 12))
                headerSize = 16
            } else if size == 0 {
                size = fileSize - offset
            }
            guard size >= headerSize, size <= fileSize - offset else {
                throw MovieCleanerError.malformed("box \(type) does not fit in the file")
            }

            switch type {
            case "ftyp", "wide", "mdat":
                break
            case "free", "skip":
                guard size <= maximumPaddingSize else { throw MovieCleanerError.unsupported("large \(type) box") }
                let body = try read(handle, at: offset + headerSize, count: Int(size - headerSize))
                if let patch = zeroPatch(body, range: 0..<body.count, base: offset + headerSize) { patches.append(patch) }
            case "moov":
                movieHeaders += 1
                guard size <= maximumHeaderSize else { throw MovieCleanerError.unsupported("very large movie header") }
                let body = try read(handle, at: offset + headerSize, count: Int(size - headerSize))
                try planMovie(body, base: offset + headerSize, into: &patches)
            default:
                throw MovieCleanerError.unsupported("box \(type)")
            }
            offset += size
        }
        guard movieHeaders == 1 else { throw MovieCleanerError.malformed("expected one movie header, found \(movieHeaders)") }
        return patches
    }

    private static func planMovie(_ data: Data, base: UInt64, into patches: inout [Patch]) throws {
        for box in try boxes(in: data, range: 0..<data.count) {
            switch box.type {
            case "mvhd": try clearTimes(of: box, in: data, base: base, into: &patches)
            case "trak": try planTrack(box, in: data, base: base, into: &patches)
            case "iods": break
            default: try planShared(box, in: data, base: base, into: &patches)
            }
        }
    }

    private static func planTrack(_ track: Box, in data: Data, base: UInt64, into patches: inout [Patch]) throws {
        for box in try boxes(in: data, range: track.body) {
            switch box.type {
            case "tkhd": try clearTimes(of: box, in: data, base: base, into: &patches)
            case "mdia": try planMedia(box, in: data, base: base, into: &patches)
            case "edts", "tref", "tapt", "load": break
            default: try planShared(box, in: data, base: base, into: &patches)
            }
        }
    }

    private static func planMedia(_ media: Box, in data: Data, base: UInt64, into patches: inout [Patch]) throws {
        for box in try boxes(in: data, range: media.body) {
            switch box.type {
            case "mdhd":
                try clearTimes(of: box, in: data, base: base, into: &patches)
            case "hdlr":
                guard box.body.count >= 12 else { throw MovieCleanerError.malformed("short hdlr box") }
                // Other track kinds, such as timed metadata and timecode, can hold a place or a time in their samples.
                let kind = fourCC(data, at: box.body.lowerBound + 8)
                guard kind == "vide" || kind == "soun" else { throw MovieCleanerError.unsupported("\(kind) track") }
            case "minf", "elng":
                break
            default:
                try planShared(box, in: data, base: base, into: &patches)
            }
        }
    }

    /// Metadata boxes become empty padding of the same size. Any box that is not known is refused, not passed on.
    private static func planShared(_ box: Box, in data: Data, base: UInt64, into patches: inout [Patch]) throws {
        switch box.type {
        case "meta", "udta", "uuid":
            // The type goes first: if writing stops here, the file still plays and the next clean finishes the job.
            patches.append(Patch(offset: base + UInt64(box.start + 4), bytes: Data("free".utf8)))
        case "free", "skip":
            break
        default:
            throw MovieCleanerError.unsupported("box \(box.type)")
        }
        if let patch = zeroPatch(data, range: box.body, base: base) { patches.append(patch) }
    }

    /// `mvhd`, `tkhd`, and `mdhd` all start with a version, flags, a creation time, and a modification time.
    private static func clearTimes(of box: Box, in data: Data, base: UInt64, into patches: inout [Patch]) throws {
        guard box.body.count >= 4 else { throw MovieCleanerError.malformed("short \(box.type) box") }
        let length: Int
        switch data[box.body.lowerBound] {
        case 0: length = 8
        case 1: length = 16
        default: throw MovieCleanerError.unsupported("\(box.type) version")
        }
        let start = box.body.lowerBound + 4
        guard start + length <= box.body.upperBound else { throw MovieCleanerError.malformed("short \(box.type) box") }
        if let patch = zeroPatch(data, range: start..<(start + length), base: base) { patches.append(patch) }
    }

    // MARK: - Bytes

    private static func zeroPatch(_ data: Data, range: Range<Int>, base: UInt64) -> Patch? {
        guard data[range].contains(where: { $0 != 0 }) else { return nil }
        return Patch(offset: base + UInt64(range.lowerBound), bytes: Data(count: range.count))
    }

    private static func boxes(in data: Data, range: Range<Int>) throws -> [Box] {
        var found: [Box] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            // QuickTime allows a list of boxes to end with four zero bytes.
            if range.upperBound - offset == 4, bigEndian32(data, at: offset) == 0 { break }
            guard range.upperBound - offset >= 8 else { throw MovieCleanerError.malformed("cut off box header") }
            let type = fourCC(data, at: offset + 4)
            let size = Int(bigEndian32(data, at: offset))
            guard size >= 8, size <= range.upperBound - offset else {
                throw MovieCleanerError.malformed("box \(type) does not fit in its parent")
            }
            found.append(Box(type: type, start: offset, body: (offset + 8)..<(offset + size)))
            offset += size
        }
        return found
    }

    /// `FileHandle` returns data whose indices start at zero, so offsets in these helpers are plain integers.
    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw MovieCleanerError.malformed("the file ended early")
        }
        return data
    }

    private static func bigEndian32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func fourCC(_ data: Data, at offset: Int) -> String {
        String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
    }

    // MARK: - Extended attributes

    /// macOS protects a few attributes, such as provenance. Only the ones that describe the capture must be gone.
    private static func removeExtendedAttributes(from url: URL) throws {
        for name in try extendedAttributes(of: url) {
            removexattr(url.path, name, 0)
        }
        if let left = try extendedAttributes(of: url).first(where: { $0.hasPrefix("com.apple.metadata:") }) {
            throw MovieCleanerError.system("The attribute \(left) could not be removed")
        }
    }

    private static func extendedAttributes(of url: URL) throws -> [String] {
        let length = listxattr(url.path, nil, 0, 0)
        guard length >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard length > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        let written = buffer.withUnsafeMutableBytes { raw in
            listxattr(url.path, raw.bindMemory(to: CChar.self).baseAddress, raw.count, 0)
        }
        guard written >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return buffer.prefix(written).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }
}
