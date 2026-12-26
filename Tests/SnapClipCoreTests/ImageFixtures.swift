import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Images carrying a marker string in their metadata, plus tools for reading files back without SnapClip's own parsers.
enum ImageFixtures {
    static let marker = "TRACE-ME-42"

    /// A gradient with varied pixels, so a changed colour or a shifted row cannot go unnoticed.
    static func gradient(
        width: Int = 40,
        height: Int = 24,
        space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
        hasAlpha: Bool = true
    ) -> CGImage {
        let info: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: info.rawValue
        )!
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(x * 255 / width)
                pixels[i + 1] = UInt8(y * 255 / height)
                pixels[i + 2] = UInt8((x * 7 + y * 13) % 256)
                pixels[i + 3] = 255
            }
        }
        return context.makeImage()!
    }

    static func encode(
        _ images: [CGImage],
        as type: UTType,
        dpi: Int? = nil,
        orientation: Int? = nil,
        marked: Bool = true
    ) -> Data {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, images.count, nil)!
        var properties: [CFString: Any] = [:]
        if marked {
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: marker]
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: marker]
        }
        if let dpi {
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        precondition(CGImageDestinationFinalize(destination))
        return output as Data
    }

    static func properties(_ data: Data) -> [CFString: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    }

    static func image(_ data: Data) -> CGImage {
        CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data as CFData, nil)!, 0, nil)!
    }

    static func rawPixels(_ data: Data) -> Data {
        image(data).dataProvider!.data! as Data
    }

    /// Pixels as they would appear in sRGB, for comparing images stored in different colour spaces.
    static func sRGBPixels(_ image: CGImage) -> [UInt8] {
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let count = image.width * image.height * 4
        return Array(UnsafeRawBufferPointer(start: context.data!, count: count))
    }

    static func largestDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return .max }
        return zip(a, b).enumerated().filter { $0.offset % 4 != 3 }.map { abs(Int($0.element.0) - Int($0.element.1)) }.max() ?? 0
    }

    /// True when the marker is in the raw bytes or in anything ImageIO reports about the file.
    static func leaksMarker(_ data: Data) -> Bool {
        data.range(of: Data(marker.utf8)) != nil || "\(properties(data))".contains(marker)
    }

    static func pngChunkTypes(_ data: Data) -> [String] {
        let bytes = [UInt8](data)
        var types: [String] = []
        var i = 8
        while i + 12 <= bytes.count {
            let length = bytes[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            types.append(String(decoding: bytes[i + 4..<i + 8], as: UTF8.self))
            i += 12 + length
        }
        return types
    }

    /// Builds a chunk with a valid checksum.
    static func pngChunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + payload
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        crc = ~crc
        func bigEndian(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        return bigEndian(UInt32(payload.count)) + body + bigEndian(crc)
    }

    /// Inserts bytes straight after the PNG header chunk.
    static func inserting(_ chunk: [UInt8], intoPNG data: Data) -> Data {
        data.prefix(33) + Data(chunk) + data.dropFirst(33)
    }

    static func removing(_ type: String, fromPNG data: Data) -> Data {
        let bytes = [UInt8](data)
        var output = Array(bytes.prefix(8))
        var i = 8
        while i + 12 <= bytes.count {
            let end = i + 12 + bytes[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            if String(decoding: bytes[i + 4..<i + 8], as: UTF8.self) != type { output += bytes[i..<end] }
            i = end
        }
        return Data(output)
    }

    static func replacingProfile(inPNG data: Data, with chunk: [UInt8]) -> Data {
        inserting(chunk, intoPNG: removing("iCCP", fromPNG: data))
    }

    static func extendedAttributes(of url: URL) -> [String] {
        let size = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = buffer.withUnsafeMutableBytes {
            listxattr(url.path, $0.baseAddress!.assumingMemoryBound(to: CChar.self), size, XATTR_NOFOLLOW)
        }
        return buffer.prefix(max(0, read)).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    static func setExtendedAttribute(_ name: String, on url: URL) -> Bool {
        let value = Array(marker.utf8)
        return setxattr(url.path, name, value, value.count, 0, 0) == 0
    }
}
