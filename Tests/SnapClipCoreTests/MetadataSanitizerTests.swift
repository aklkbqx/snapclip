import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SnapClipCore

@Suite("MetadataSanitizer")
struct MetadataSanitizerTests {
    private static let allowedPNGChunks: Set<String> = [
        "IHDR", "PLTE", "tRNS", "IDAT", "IEND", "sBIT", "pHYs", "sRGB", "gAMA", "cICP", "iCCP"
    ]

    @Test("PNG loses every metadata chunk and keeps identical pixels", arguments: PortableColorSpace.allCases)
    func cleansPNGLosslessly(portable: PortableColorSpace) throws {
        let space = portable.cgColorSpace
        var input = ImageFixtures.encode([ImageFixtures.gradient(space: space)], as: .png, dpi: 144)
        if portable == .adobeRGB { input = ImageFixtures.replacingProfile(inPNG: input, with: portable.pngColorChunk) }
        for type in ["tEXt", "zTXt", "iTXt", "tIME", "prVt"] {
            input = ImageFixtures.inserting(
                ImageFixtures.pngChunk(type, Array("Comment\0\(ImageFixtures.marker)".utf8)), intoPNG: input
            )
        }
        #expect(ImageFixtures.leaksMarker(input))

        let output = try MetadataSanitizer.sanitize(input)

        #expect(output.fileExtension == "png")
        #expect(!ImageFixtures.leaksMarker(output.data))
        #expect(Set(ImageFixtures.pngChunkTypes(output.data)).isSubset(of: Self.allowedPNGChunks))
        #expect(ImageFixtures.rawPixels(output.data) == ImageFixtures.rawPixels(input))
        #expect(ImageFixtures.image(output.data).colorSpace?.name == space.name)
        let dpi = ImageFixtures.properties(output.data)[kCGImagePropertyDPIWidth] as? Double
        #expect(abs((dpi ?? 0) - 144) < 0.1)
    }

    @Test("The encoding time macOS writes into Adobe RGB profiles is not kept", arguments: [UTType.png, .jpeg, .tiff])
    func dropsProfileTimestamp(type: UTType) throws {
        let space = CGColorSpace(name: CGColorSpace.adobeRGB1998)!
        let output = try MetadataSanitizer.sanitize(ImageFixtures.encode([ImageFixtures.gradient(space: space)], as: type))

        let profile = [UInt8](try #require(ImageFixtures.image(output.data).colorSpace?.copyICCData() as Data?))
        let year = Int(profile[24]) << 8 | Int(profile[25])
        #expect(year < Calendar(identifier: .gregorian).component(.year, from: Date()))
        #expect(PortableColorSpace.allCases.contains { $0.iccProfile == profile })
    }

    @Test("The clipboard TIFF holds only the shared colour profile", arguments: PortableColorSpace.allCases)
    func clipboardTIFFUsesSharedProfile(portable: PortableColorSpace) throws {
        var input = ImageFixtures.encode([ImageFixtures.gradient(space: portable.cgColorSpace)], as: .png, dpi: 144)
        if portable == .adobeRGB { input = ImageFixtures.replacingProfile(inPNG: input, with: portable.pngColorChunk) }
        let png = try MetadataSanitizer.sanitize(input).data
        #expect(ImageFixtures.image(png).colorSpace?.name == portable.cgColorSpace.name)
        let payload = try #require(PasteboardImageEncoder.encode(data: png, contentType: .png, includeTiff: true))
        let tiff = try #require(payload.tiffData)
        #expect(tiff.range(of: Data(portable.iccProfile)) != nil)
        #expect(ImageFixtures.rawPixels(tiff) == ImageFixtures.rawPixels(png))
        let properties = ImageFixtures.properties(tiff)
        #expect(abs((properties[kCGImagePropertyDPIWidth] as? Double ?? 0) - 144) < 0.1)
        let tags = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(tags?[kCGImagePropertyTIFFCompression] as? Int == 5)
        #expect(tags?[kCGImagePropertyTIFFDateTime] == nil && tags?[kCGImagePropertyTIFFSoftware] == nil)
    }

    @Test("Monitor primaries stored in a cHRM chunk are not kept")
    func dropsMonitorPrimaries() throws {
        let plain = ImageFixtures.encode([ImageFixtures.gradient(hasAlpha: false)], as: .png)
        let primaries = [31271, 32902, 64123, 33017, 30011, 60007, 15013, 6011].flatMap { value -> [UInt8] in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        }
        let gamma: [UInt8] = [0, 0, 0xB1, 0x8F]
        var input = ImageFixtures.removing("sRGB", fromPNG: plain)
        input = ImageFixtures.inserting(ImageFixtures.pngChunk("cHRM", primaries), intoPNG: input)
        input = ImageFixtures.inserting(ImageFixtures.pngChunk("gAMA", gamma), intoPNG: input)

        let output = try MetadataSanitizer.sanitize(input)

        #expect(!ImageFixtures.pngChunkTypes(output.data).contains("cHRM"))
        let name = ImageFixtures.image(output.data).colorSpace?.name
        #expect(name == CGColorSpace.sRGB || name == CGColorSpace.displayP3)
    }

    @Test("Cleaning twice changes nothing the second time", arguments: [UTType.png, .jpeg])
    func isIdempotent(type: UTType) throws {
        let once = try MetadataSanitizer.sanitize(ImageFixtures.encode([ImageFixtures.gradient()], as: type))
        #expect(try MetadataSanitizer.sanitize(once.data) == once)
    }

    @Test("A monitor's own colour profile is replaced while colours stay the same", arguments: [UTType.png, .jpeg])
    func replacesDeviceProfile(type: UTType) throws {
        let monitor = CGColorSpace(
            calibratedRGBWhitePoint: [0.9505, 1, 1.089],
            blackPoint: [0, 0, 0],
            gamma: [2.1, 2.1, 2.1],
            matrix: [0.42, 0.22, 0.02, 0.35, 0.70, 0.12, 0.18, 0.08, 0.94]
        )!
        let profile = try #require(monitor.copyICCData() as Data?)
        let custom = try #require(CGColorSpace(iccData: profile as CFData))
        let input = ImageFixtures.encode([ImageFixtures.gradient(space: custom, hasAlpha: false)], as: type)

        let output = try MetadataSanitizer.sanitize(input)

        let name = ImageFixtures.image(output.data).colorSpace?.name
        #expect(name == CGColorSpace.sRGB || name == CGColorSpace.displayP3)
        #expect(!ImageFixtures.leaksMarker(output.data))
        let difference = ImageFixtures.largestDifference(
            ImageFixtures.sRGBPixels(ImageFixtures.image(input)),
            ImageFixtures.sRGBPixels(ImageFixtures.image(output.data))
        )
        // JPEG is compressed a second time here, so it is allowed more drift.
        #expect(difference <= (type == .png ? 3 : 40))
    }

    @Test("Data hidden after the end of the image is dropped", arguments: [UTType.png, .jpeg])
    func dropsTrailingData(type: UTType) throws {
        let input = ImageFixtures.encode([ImageFixtures.gradient()], as: type, marked: false)
            + Data(ImageFixtures.marker.utf8)
        #expect(try !MetadataSanitizer.foreignParts(in: input).isEmpty)
        let output = try MetadataSanitizer.sanitize(input)
        #expect(!ImageFixtures.leaksMarker(output.data))
        #expect(ImageFixtures.rawPixels(output.data) == ImageFixtures.rawPixels(input))
    }

    @Test("JPEG loses EXIF and comments, keeps identical pixels and its rotation")
    func cleansJPEGLosslessly() throws {
        var input = ImageFixtures.encode([ImageFixtures.gradient(hasAlpha: false)], as: .jpeg, orientation: 6)
        let comment = Array(ImageFixtures.marker.utf8)
        input = input.prefix(2) + Data([0xFF, 0xFE, 0, UInt8(comment.count + 2)] + comment) + input.dropFirst(2)
        #expect(ImageFixtures.leaksMarker(input))

        let output = try MetadataSanitizer.sanitize(input)

        #expect(output.fileExtension == "jpg")
        #expect(!ImageFixtures.leaksMarker(output.data))
        #expect(ImageFixtures.rawPixels(output.data) == ImageFixtures.rawPixels(input))
        #expect(ImageFixtures.properties(output.data)[kCGImagePropertyOrientation] as? Int == 6)
    }

    @Test("HEIC and TIFF become clean PNG files", arguments: [UTType.heic, .tiff])
    func convertsOtherFormats(type: UTType) throws {
        let input = ImageFixtures.encode([ImageFixtures.gradient(hasAlpha: false)], as: type)
        #expect(ImageFixtures.leaksMarker(input))
        let output = try MetadataSanitizer.sanitize(input)
        #expect(output.contentType == .png)
        #expect(!ImageFixtures.leaksMarker(output.data))
        #expect(try MetadataSanitizer.foreignParts(in: output.data).isEmpty)
        let difference = ImageFixtures.largestDifference(
            ImageFixtures.sRGBPixels(ImageFixtures.image(input)),
            ImageFixtures.sRGBPixels(ImageFixtures.image(output.data))
        )
        #expect(difference <= 1)
    }

    @Test("A rotated TIFF is turned upright because PNG output carries no rotation tag")
    func bakesRotation() throws {
        let input = ImageFixtures.encode([ImageFixtures.gradient(width: 40, height: 24)], as: .tiff, orientation: 6)
        let image = ImageFixtures.image(try MetadataSanitizer.sanitize(input).data)
        #expect(image.width == 24)
        #expect(image.height == 40)
    }

    @Test("A damaged metadata chunk does not let metadata through")
    func handlesBrokenChunk() throws {
        var chunk = ImageFixtures.pngChunk("tEXt", Array("Comment\0\(ImageFixtures.marker)".utf8))
        chunk[chunk.count - 1] ^= 0xFF
        let input = ImageFixtures.inserting(
            chunk, intoPNG: ImageFixtures.encode([ImageFixtures.gradient()], as: .png, marked: false)
        )
        let output = try MetadataSanitizer.sanitize(input)
        #expect(!ImageFixtures.leaksMarker(output.data))
    }

    @Test("Animated, multi-page, truncated, and non-image data is refused")
    func refusesUnsupportedInput() {
        let frames = [ImageFixtures.gradient(), ImageFixtures.gradient(space: CGColorSpace(name: CGColorSpace.displayP3)!)]
        #expect(throws: MetadataSanitizerError.multipleFrames) {
            try MetadataSanitizer.sanitize(ImageFixtures.encode(frames, as: .png))
        }
        #expect(throws: MetadataSanitizerError.multipleFrames) {
            try MetadataSanitizer.sanitize(ImageFixtures.encode(frames, as: .tiff))
        }
        #expect(throws: (any Error).self) {
            try MetadataSanitizer.sanitize(ImageFixtures.encode([frames[0]], as: .png).prefix(60))
        }
        #expect(throws: MetadataSanitizerError.malformedImage) {
            try MetadataSanitizer.sanitize(Data("not an image".utf8))
        }
    }

    @Test("The doctor self-test passes on this Mac")
    func selfTestPasses() {
        #expect(MetadataSanitizer.selfTest())
    }
}
