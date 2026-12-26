import Foundation

/// Lossless PNG rewriter that copies only the chunks needed to display an image.
enum PNGChunkFilter {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Chunks that describe pixels, transparency, colour, or density. Everything else is dropped, including unknown chunks.
    private static let displayChunks: Set<String> = [
        "IHDR", "PLTE", "tRNS", "IDAT", "IEND", "sBIT", "pHYs"
    ]
    private static let colorChunks: Set<String> = ["sRGB", "gAMA", "cICP", "iCCP"]
    /// Chunks that can hold one monitor's exact colours, so they are never copied from the source.
    static let deviceColorChunks: Set<String> = ["iCCP", "cHRM"]

    struct Chunk {
        let type: String
        /// Range of the whole chunk: length, type, payload, and CRC.
        let range: Range<Int>
    }

    struct Layout {
        let chunks: [Chunk]
        let hasTrailingData: Bool

        func contains(_ type: String) -> Bool {
            chunks.contains { $0.type == type }
        }
    }

    static func parse(_ bytes: [UInt8]) throws -> Layout {
        guard bytes.starts(with: signature) else { throw MetadataSanitizerError.malformedImage }
        var chunks: [Chunk] = []
        var offset = signature.count
        while offset + 12 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            let end = offset + 12 + length
            guard end <= bytes.count else { throw MetadataSanitizerError.malformedImage }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            guard !chunks.isEmpty || type == "IHDR" else { throw MetadataSanitizerError.malformedImage }
            chunks.append(Chunk(type: type, range: offset..<end))
            offset = end
            if type == "IEND" {
                let layout = Layout(chunks: chunks, hasTrailingData: offset < bytes.count)
                guard layout.contains("IDAT") else { throw MetadataSanitizerError.malformedImage }
                return layout
            }
        }
        throw MetadataSanitizerError.malformedImage
    }

    /// Rebuilds the file from its display chunks. `replacementColorChunks` substitutes every colour chunk when provided.
    static func rebuild(_ bytes: [UInt8], layout: Layout, replacementColorChunks: [UInt8]?) -> [UInt8] {
        var output = signature
        output.reserveCapacity(bytes.count)
        for chunk in layout.chunks {
            let keepsColor = replacementColorChunks == nil && colorChunks.contains(chunk.type)
            if displayChunks.contains(chunk.type) || keepsColor {
                output.append(contentsOf: bytes[chunk.range])
            }
            if chunk.type == "IHDR", let replacementColorChunks {
                output.append(contentsOf: replacementColorChunks)
            }
        }
        return output
    }

    /// Encodes a chunk with its length and checksum.
    static func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + payload
        var crc = UInt32.max
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return bigEndian(UInt32(payload.count)) + body + bigEndian(~crc)
    }

    /// Embeds a colour profile byte for byte. ImageIO can stamp the current time into profiles it writes itself.
    static func iccpChunk(profile: [UInt8]) -> [UInt8] {
        precondition(profile.count <= Int(UInt16.max), "Profile must fit one stored block")
        let length = UInt16(profile.count)
        let littleEndian = [length, ~length].flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
        var low: UInt32 = 1
        var high: UInt32 = 0
        for byte in profile {
            low = (low + UInt32(byte)) % 65521
            high = (high + low) % 65521
        }
        // A zlib stream holding one final, uncompressed block.
        let zlib = [0x78, 0x01, 0x01] + littleEndian + profile + bigEndian(high << 16 | low)
        return chunk("iCCP", Array("ICC Profile".utf8) + [0, 0] + zlib)
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    /// Names every part of the file that does not belong in a cleaned PNG.
    static func foreignParts(in bytes: [UInt8]) throws -> [String] {
        let layout = try parse(bytes)
        var foreign = layout.chunks.compactMap { chunk -> String? in
            if chunk.type == "iCCP" {
                let isPortable = PortableColorSpace.allCases.contains { space in
                    space.pngColorChunk == Array(bytes[chunk.range])
                }
                return isPortable ? nil : "iCCP"
            }
            return displayChunks.contains(chunk.type) || colorChunks.contains(chunk.type) ? nil : chunk.type
        }
        if layout.hasTrailingData { foreign.append("trailing data") }
        return foreign
    }
}
