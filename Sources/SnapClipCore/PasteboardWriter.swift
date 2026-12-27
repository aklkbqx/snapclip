import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes encoded image payloads and file URLs to the system clipboard (or a test double).
public protocol PasteboardWriting: Sendable {
    /// Returns a writer scoped to the current clipboard revision, including subsequent edits.
    @MainActor func scoped(isCurrent: @escaping @Sendable () -> Bool) -> any PasteboardWriting
    func writeImage(data: Data, contentType: UTType, includeTiff: Bool) async -> Bool
    func writeFileURL(_ url: URL) async -> Bool
}

public extension PasteboardWriting {
    @MainActor func scoped(isCurrent: @escaping @Sendable () -> Bool) -> any PasteboardWriting { self }
    func writeFileURL(_ url: URL) async -> Bool { false }
}

/// Encoded representations ready to attach atomically to an `NSPasteboardItem`.
public struct EncodedPasteboardPayload: Sendable {
    public let pngData: Data
    public let tiffData: Data?

    public init(pngData: Data, tiffData: Data?) {
        self.pngData = pngData
        self.tiffData = tiffData
    }
}

/// Pure encoder converting any ImageIO-supported source format into valid PNG and optional LZW-compressed TIFF.
public enum PasteboardImageEncoder {
    public static func encode(
        data: Data,
        contentType: UTType,
        includeTiff: Bool
    ) -> EncodedPasteboardPayload? {
        encode(data: data, contentType: contentType, includeTiff: includeTiff) {
            try? MetadataSanitizer.sanitize($0).data
        }
    }

    static func encode(
        data: Data, contentType: UTType, includeTiff: Bool, verifyPNG: (Data) -> Data?
    ) -> EncodedPasteboardPayload? {
        let pngData: Data?
        if contentType == .png {
            pngData = data
        } else {
            // ImageIO adds its own EXIF block when it writes PNG.
            pngData = transcodeToPNG(data).flatMap(verifyPNG)
        }
        guard let validPNG = pngData else { return nil }

        var tiffData: Data?
        if includeTiff {
            tiffData = encodeCompressedTIFF(fromPNGOrImageData: validPNG)
        }
        return EncodedPasteboardPayload(pngData: validPNG, tiffData: tiffData)
    }

    public static func transcodeToPNG(_ data: Data) -> Data? {
        guard let cgImage = try? MetadataSanitizer.uprightImage(in: data) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    public static func encodeCompressedTIFF(fromPNGOrImageData data: Data) -> Data? {
        // The cleaned PNG carries the original display scale. CGImage alone would lose it.
        guard let rep = NSBitmapImageRep(data: data),
              let bytes = rep.tiffRepresentation(using: .lzw, factor: 0) ?? rep.tiffRepresentation,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyExifDictionary] == nil,
              properties[kCGImagePropertyGPSDictionary] == nil,
              properties[kCGImagePropertyIPTCDictionary] == nil else { return nil }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let privateFields = [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist,
                             kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFImageDescription]
        return privateFields.contains(where: { tiff[$0] != nil }) ? nil : bytes
    }
}

/// Writes screenshot images atomically onto `NSPasteboard.general`.
public final class SystemPasteboardWriter: PasteboardWriting {
    let options: NSPasteboard.ContentsOptions
    private let lease: ClipboardLease?

    private init(options: NSPasteboard.ContentsOptions, lease: ClipboardLease) {
        self.options = options
        self.lease = lease
    }

    @MainActor public func scoped(isCurrent: @escaping @Sendable () -> Bool) -> any PasteboardWriting {
        SystemPasteboardWriter(options: options, lease: ClipboardLease(board: .general, isCurrent: isCurrent))
    }

    /// With `thisMacOnly`, macOS does not offer the contents to the user's other devices.
    public init(thisMacOnly: Bool = false) {
        lease = nil
        options = thisMacOnly ? .currentHostOnly : []
    }

    public func writeImage(data: Data, contentType: UTType, includeTiff: Bool) async -> Bool {
        guard let payload = PasteboardImageEncoder.encode(
            data: data,
            contentType: contentType,
            includeTiff: includeTiff
        ) else {
            return false
        }

        return await MainActor.run {
            let item = NSPasteboardItem()
            guard item.setData(payload.pngData, forType: .png) else { return false }
            if let tiffData = payload.tiffData {
                _ = item.setData(tiffData, forType: .tiff)
            }
            if let lease { return lease.write(item, options: options) }
            return Self.write(item, to: .general, options: options)
        }
    }

    public func writeFileURL(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return await MainActor.run {
            if let lease { return lease.write(url as NSURL, options: options) }
            return Self.write(url as NSURL, to: .general, options: options)
        }
    }

    @MainActor
    static func write(
        _ object: any NSPasteboardWriting, to pasteboard: NSPasteboard, options: NSPasteboard.ContentsOptions
    ) -> Bool {
        pasteboard.prepareForNewContents(with: options)
        return pasteboard.writeObjects([object])
    }
}
