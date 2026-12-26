import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum MetadataSanitizerError: LocalizedError, Equatable {
    case malformedImage
    case multipleFrames
    case conversionFailed
    case verificationFailed([String])

    public var errorDescription: String? {
        switch self {
        case .malformedImage: "The image is damaged or not a supported format"
        case .multipleFrames: "Animated and multi-page images are not supported"
        case .conversionFailed: "The image could not be converted"
        case .verificationFailed(let parts): "Metadata remained after cleaning: \(parts.joined(separator: ", "))"
        }
    }
}

/// Image bytes that passed the post-clean check, with the format they are now encoded in.
public struct SanitizedImage: Equatable, Sendable {
    public let data: Data
    public let contentType: UTType

    public var fileExtension: String { contentType == .jpeg ? "jpg" : "png" }
}

/// Removes metadata that identifies where an image came from while preserving how it looks.
///
/// PNG and JPEG are rewritten without touching pixels. HEIC, TIFF, and WebP become PNG. Images tagged with a
/// display-specific colour profile are converted to sRGB or Display P3, because the profile can name the monitor.
public enum MetadataSanitizer {
    private enum Format {
        case png, jpeg, other
    }

    /// Returns a cleaned image, or throws. It never returns bytes that failed the final check.
    public static func sanitize(_ data: Data) throws -> SanitizedImage {
        let bytes = [UInt8](data)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw MetadataSanitizerError.malformedImage
        }

        let format = detectFormat(bytes)
        let lossless: SanitizedImage?
        do {
            lossless = try stripWithoutReencoding(bytes, format: format, source: source)
        } catch MetadataSanitizerError.malformedImage {
            // ImageIO tolerates some structural damage, so give it a chance to rebuild the file.
            lossless = nil
        }
        let output = try lossless ?? reencode(source, format: format)
        try verify(output, source: source)
        return output
    }

    /// Lists parts of a PNG or JPEG that a cleaned file must not contain. An empty list means clean.
    public static func foreignParts(in data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        switch detectFormat(bytes) {
        case .png: return try PNGChunkFilter.foreignParts(in: bytes)
        case .jpeg: return try JPEGSegmentFilter.foreignParts(in: bytes)
        case .other: throw MetadataSanitizerError.malformedImage
        }
    }

    /// Cleans an in-memory sample that carries a known marker, proving cleaning works on this macOS version.
    public static func selfTest() -> Bool {
        let marker = "SnapClip self-test"
        guard let image = makeSolidImage(),
              let sample = try? encode(
                  image,
                  type: .png,
                  properties: [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: marker]]
              ),
              let before = try? foreignParts(in: sample), !before.isEmpty,
              let cleaned = try? sanitize(sample),
              let after = try? foreignParts(in: cleaned.data) else {
            return false
        }
        return after.isEmpty && cleaned.data.range(of: Data(marker.utf8)) == nil
    }

    private static func detectFormat(_ bytes: [UInt8]) -> Format {
        if bytes.starts(with: PNGChunkFilter.signature) { return .png }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        return .other
    }

    /// Returns nil when the image is valid but can only be cleaned by encoding it again.
    private static func stripWithoutReencoding(
        _ bytes: [UInt8],
        format: Format,
        source: CGImageSource,
        knownSpace: PortableColorSpace? = nil
    ) throws -> SanitizedImage? {
        let orientation = orientation(of: source)
        switch format {
        case .png:
            let layout = try PNGChunkFilter.parse(bytes)
            guard !layout.contains("acTL") else { throw MetadataSanitizerError.multipleFrames }
            guard orientation == 1 else { return nil }
            var colorChunks: [UInt8]?
            if layout.chunks.contains(where: { PNGChunkFilter.deviceColorChunks.contains($0.type) }) {
                guard let space = knownSpace ?? PortableColorSpace(matching: colorSpace(of: source)) else { return nil }
                colorChunks = space.pngColorChunk
            }
            let output = PNGChunkFilter.rebuild(bytes, layout: layout, replacementColorChunks: colorChunks)
            return SanitizedImage(data: Data(output), contentType: .png)
        case .jpeg:
            let layout = try JPEGSegmentFilter.parse(bytes)
            var profile: [UInt8]?
            if JPEGSegmentFilter.hasICCProfile(bytes, layout: layout) {
                guard let space = knownSpace ?? PortableColorSpace(matching: colorSpace(of: source)) else { return nil }
                profile = space.iccProfile
            }
            let output = JPEGSegmentFilter.rebuild(
                bytes,
                layout: layout,
                orientation: orientation,
                iccProfile: profile
            )
            return SanitizedImage(data: Data(output), contentType: .jpeg)
        case .other:
            return nil
        }
    }

    /// Decodes the main picture with its orientation applied.
    static func uprightImage(in data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = uprightImage(from: source) else {
            throw MetadataSanitizerError.malformedImage
        }
        return image
    }

    /// Draws the image on a new canvas and returns clean bytes: JPEG stays JPEG, everything else becomes PNG.
    static func redraw(
        _ data: Data,
        canvasSize: (CGImage) -> (width: Int, height: Int) = { ($0.width, $0.height) },
        draw: (CGContext, CGImage) -> Void
    ) throws -> SanitizedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw MetadataSanitizerError.malformedImage
        }
        let output = try reencode(source, format: detectFormat([UInt8](data.prefix(8))), canvasSize: canvasSize, draw: draw)
        let foreign = try foreignParts(in: output.data)
        guard foreign.isEmpty else { throw MetadataSanitizerError.verificationFailed(foreign) }
        return output
    }

    private static func reencode(
        _ source: CGImageSource,
        format: Format,
        canvasSize: (CGImage) -> (width: Int, height: Int) = { ($0.width, $0.height) },
        draw: (CGContext, CGImage) -> Void = { context, image in
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
    ) throws -> SanitizedImage {
        // Phone JPEGs can carry gain maps as extra frames; only the main picture is kept for those.
        guard format == .jpeg || CGImageSourceGetCount(source) == 1 else {
            throw MetadataSanitizerError.multipleFrames
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let image = uprightImage(from: source),
              image.dataProvider?.data != nil else {
            throw MetadataSanitizerError.malformedImage
        }

        let target = PortableColorSpace(matching: image.colorSpace)
            ?? (image.colorSpace?.isWideGamutRGB == true ? .displayP3 : .sRGB)
        let isOpaque = [.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo)
        let isDeep = image.bitsPerComponent > 8
        var bitmapInfo = (isOpaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        if isDeep { bitmapInfo |= CGBitmapInfo.byteOrder16Little.rawValue }
        let size = canvasSize(image)
        guard let context = CGContext(
            data: nil,
            width: size.width,
            height: size.height,
            bitsPerComponent: isDeep ? 16 : 8,
            bytesPerRow: 0,
            space: target.cgColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw MetadataSanitizerError.conversionFailed
        }
        draw(context, image)
        guard let rendered = context.makeImage() else { throw MetadataSanitizerError.conversionFailed }

        let type: UTType = format == .jpeg ? .jpeg : .png
        var properties = densityProperties(of: source)
        if type == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        let encoded = try encode(rendered, type: type, properties: properties)

        // ImageIO writes its own EXIF block and profile, so its output goes through the same filter.
        guard let encodedSource = CGImageSourceCreateWithData(encoded as CFData, nil),
              let stripped = try stripWithoutReencoding(
                  [UInt8](encoded),
                  format: type == .jpeg ? .jpeg : .png,
                  source: encodedSource,
                  knownSpace: target
              ) else {
            throw MetadataSanitizerError.conversionFailed
        }
        return stripped
    }

    private static func verify(_ output: SanitizedImage, source: CGImageSource) throws {
        let foreign = try foreignParts(in: output.data)
        guard foreign.isEmpty else { throw MetadataSanitizerError.verificationFailed(foreign) }
        guard let result = CGImageSourceCreateWithData(output.data as CFData, nil),
              let before = pixelSize(of: source),
              let after = pixelSize(of: result),
              before == after || (orientation(of: source) >= 5 && before == (after.1, after.0)) else {
            throw MetadataSanitizerError.verificationFailed(["pixel size mismatch"])
        }
    }

    private static func uprightImage(from source: CGImageSource) -> CGImage? {
        guard orientation(of: source) != 1, let size = pixelSize(of: source) else {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(size.0, size.1)
        ] as CFDictionary)
    }

    private static func properties(of source: CGImageSource) -> [CFString: Any] {
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }

    private static func orientation(of source: CGImageSource) -> Int {
        let value = properties(of: source)[kCGImagePropertyOrientation] as? Int ?? 1
        return (1...8).contains(value) ? value : 1
    }

    private static func pixelSize(of source: CGImageSource) -> (Int, Int)? {
        let values = properties(of: source)
        guard let width = values[kCGImagePropertyPixelWidth] as? Int,
              let height = values[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (width, height)
    }

    private static func densityProperties(of source: CGImageSource) -> [CFString: Any] {
        properties(of: source).filter { $0.key == kCGImagePropertyDPIWidth || $0.key == kCGImagePropertyDPIHeight }
    }

    private static func colorSpace(of source: CGImageSource) -> CGColorSpace? {
        CGImageSourceCreateImageAtIndex(source, 0, nil)?.colorSpace
    }

    private static func encode(_ image: CGImage, type: UTType, properties: [CFString: Any]) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw MetadataSanitizerError.conversionFailed
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw MetadataSanitizerError.conversionFailed }
        return output as Data
    }

    private static func makeSolidImage() -> CGImage? {
        CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: PortableColorSpace.sRGB.cgColorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )?.makeImage()
    }
}

/// Colour spaces shared by millions of devices, so tagging an image with one reveals nothing about its source.
enum PortableColorSpace: CaseIterable, Sendable {
    case sRGB, displayP3, adobeRGB

    init?(matching space: CGColorSpace?) {
        guard let space, let profile = (space.baseColorSpace ?? space).copyICCData() as Data? else { return nil }
        let bytes = [UInt8](profile)
        guard let match = Self.allCases.first(where: { $0.iccProfile == bytes }) else { return nil }
        self = match
    }

    var cgColorSpace: CGColorSpace {
        switch self {
        case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)!
        case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)!
        case .adobeRGB: CGColorSpace(name: CGColorSpace.adobeRGB1998)!
        }
    }

    var iccProfile: [UInt8] { Self.encodings[self]?.icc ?? [] }

    /// The single PNG chunk that tags an image with this space. It is the same on every Mac.
    var pngColorChunk: [UInt8] { Self.encodings[self]?.chunk ?? [] }

    private static let encodings: [PortableColorSpace: (icc: [UInt8], chunk: [UInt8])] = Dictionary(
        uniqueKeysWithValues: allCases.compactMap { space in
            guard let data = space.cgColorSpace.copyICCData() as Data? else { return nil }
            let icc = [UInt8](data)
            let chunk = space == .sRGB
                ? PNGChunkFilter.chunk("sRGB", [0])
                : PNGChunkFilter.iccpChunk(profile: icc)
            return (space, (icc, chunk))
        }
    )
}
