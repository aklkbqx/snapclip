import Foundation

/// Lossless JPEG rewriter that drops EXIF, XMP, IPTC, comments, thumbnails, and data appended after the image.
enum JPEGSegmentFilter {
    private static let jfifIdentifier = Array("JFIF\0".utf8)
    private static let adobeIdentifier = Array("Adobe".utf8)
    private static let iccIdentifier = Array("ICC_PROFILE\0".utf8)
    private static let exifIdentifier = Array("Exif\0\0".utf8)

    enum Part {
        case startOfImage
        case segment(marker: UInt8, range: Range<Int>)
        /// Compressed pixel data following a start-of-scan segment.
        case scanData(Range<Int>)
        case endOfImage
    }

    struct Layout {
        let parts: [Part]
        let hasTrailingData: Bool
    }

    static func parse(_ bytes: [UInt8]) throws -> Layout {
        let count = bytes.count
        guard count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { throw MetadataSanitizerError.malformedImage }
        var parts: [Part] = [.startOfImage]
        var offset = 2
        while offset + 1 < count {
            guard bytes[offset] == 0xFF else { throw MetadataSanitizerError.malformedImage }
            let marker = bytes[offset + 1]
            if marker == 0xFF {
                offset += 1
                continue
            }
            if marker == 0xD9 {
                return Layout(parts: parts + [.endOfImage], hasTrailingData: offset + 2 < count)
            }
            guard offset + 3 < count else { break }
            let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let end = offset + 2 + length
            guard length >= 2, end <= count else { break }
            parts.append(.segment(marker: marker, range: offset..<end))
            offset = end
            if marker == 0xDA {
                let scanEnd = endOfScan(in: bytes, from: offset)
                parts.append(.scanData(offset..<scanEnd))
                offset = scanEnd
            }
        }
        throw MetadataSanitizerError.malformedImage
    }

    /// Rebuilds the file without identifying segments, keeping rotation as a single minimal EXIF tag when it is not upright.
    static func rebuild(_ bytes: [UInt8], layout: Layout, orientation: Int, iccProfile: [UInt8]?) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var wroteHeaderExtras = false

        func writeHeaderExtrasIfNeeded() {
            guard !wroteHeaderExtras else { return }
            wroteHeaderExtras = true
            if orientation != 1 { output.append(contentsOf: orientationSegment(orientation)) }
            if let iccProfile { output.append(contentsOf: iccSegments(iccProfile)) }
        }

        for part in layout.parts {
            switch part {
            case .startOfImage:
                output.append(contentsOf: [0xFF, 0xD8])
            case .segment(let marker, let range):
                if marker == 0xE0 {
                    // JFIF must stay directly after the start of the image.
                    if let header = jfifWithoutThumbnail(bytes[range]) { output.append(contentsOf: header) }
                    continue
                }
                writeHeaderExtrasIfNeeded()
                if isDisplaySegment(marker: marker, segment: bytes[range]) {
                    output.append(contentsOf: bytes[range])
                }
            case .scanData(let range):
                output.append(contentsOf: bytes[range])
            case .endOfImage:
                output.append(contentsOf: [0xFF, 0xD9])
            }
        }
        return output
    }

    static func hasICCProfile(_ bytes: [UInt8], layout: Layout) -> Bool {
        layout.parts.contains { part in
            guard case .segment(0xE2, let range) = part else { return false }
            return payload(of: bytes[range]).starts(with: iccIdentifier)
        }
    }

    /// Names every part of the file that does not belong in a cleaned JPEG.
    static func foreignParts(in bytes: [UInt8]) throws -> [String] {
        let layout = try parse(bytes)
        let allowedICC = Set(PortableColorSpace.allCases.flatMap { splitICC($0.iccProfile) })
        let allowedOrientation = Set((2...8).map(orientationSegment))
        var foreign: [String] = []
        for case .segment(let marker, let range) in layout.parts {
            let segment = Array(bytes[range])
            let isAllowed = isDisplaySegment(marker: marker, segment: bytes[range])
                || (marker == 0xE0 && jfifWithoutThumbnail(bytes[range]) == segment)
                || (marker == 0xE1 && allowedOrientation.contains(segment))
                || (marker == 0xE2 && allowedICC.contains(segment))
            if !isAllowed {
                foreign.append(marker == 0xFE ? "COM" : marker >= 0xE0 && marker <= 0xEF ? "APP\(marker - 0xE0)" : "marker \(marker)")
            }
        }
        if layout.hasTrailingData { foreign.append("trailing data") }
        return foreign
    }

    private static func endOfScan(in bytes: [UInt8], from start: Int) -> Int {
        var index = start
        while index + 1 < bytes.count {
            guard bytes[index] == 0xFF else {
                index += 1
                continue
            }
            let next = bytes[index + 1]
            if next == 0x00 || (0xD0...0xD7).contains(next) {
                index += 2
            } else if next == 0xFF {
                index += 1
            } else {
                return index
            }
        }
        return bytes.count
    }

    /// Tables, frame headers, and scans, plus the Adobe marker that tells decoders how colours are encoded.
    private static func isDisplaySegment(marker: UInt8, segment: ArraySlice<UInt8>) -> Bool {
        switch marker {
        case 0xC0...0xCF, 0xDA...0xDD: return true
        case 0xEE: return segment.count == 16 && payload(of: segment).starts(with: adobeIdentifier)
        default: return false
        }
    }

    private static func payload(of segment: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        segment.dropFirst(4)
    }

    private static func jfifWithoutThumbnail(_ segment: ArraySlice<UInt8>) -> [UInt8]? {
        let content = payload(of: segment)
        guard content.starts(with: jfifIdentifier), content.count >= 14 else { return nil }
        return makeSegment(marker: 0xE0, payload: Array(content.prefix(12)) + [0, 0])
    }

    private static func orientationSegment(_ orientation: Int) -> [UInt8] {
        let tiff: [UInt8] = [
            0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08,
            0x00, 0x01,
            0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, UInt8(clamping: orientation), 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ]
        return makeSegment(marker: 0xE1, payload: exifIdentifier + tiff)
    }

    private static func iccSegments(_ profile: [UInt8]) -> [UInt8] {
        splitICC(profile).flatMap { $0 }
    }

    private static func splitICC(_ profile: [UInt8]) -> [[UInt8]] {
        let maxPayload = 65_000
        let total = (profile.count + maxPayload - 1) / maxPayload
        return (0..<total).map { index in
            let start = index * maxPayload
            let slice = profile[start..<min(start + maxPayload, profile.count)]
            return makeSegment(marker: 0xE2, payload: iccIdentifier + [UInt8(index + 1), UInt8(total)] + slice)
        }
    }

    private static func makeSegment(marker: UInt8, payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 2
        return [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }
}
