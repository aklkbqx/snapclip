import CoreGraphics
import Foundation
import Vision

/// Where sensitive text sits in an upright image. The recognized text itself is never kept.
public struct SensitiveFinding: Equatable, Sendable {
    public let kind: SensitiveTextKind
    /// Fractions of the image size, measured from the bottom-left corner.
    public let bounds: CGRect

    public init(kind: SensitiveTextKind, bounds: CGRect) {
        self.kind = kind
        self.bounds = bounds
    }
}

public protocol SensitiveContentDetecting: Sendable {
    func findings(in imageData: Data) async throws -> [SensitiveFinding]
}

/// Reads text with Apple's Vision framework on this Mac. Nothing is sent over the network.
public final class VisionSensitiveContentDetector: SensitiveContentDetecting {
    // The first recognition in a process can block for over half a minute while macOS loads the model,
    // so the work stays off Swift's shared thread pool.
    private let queue = DispatchQueue(label: "snapclip.sensitive-text", qos: .utility)

    public init() {}

    /// Loads the recognition model in the background so the first real capture does not wait for it.
    public func preload() {
        queue.async {
            guard let image = Self.makeWarmUpImage() else { return }
            _ = try? Self.recognize(image)
        }
    }

    public func findings(in imageData: Data) async throws -> [SensitiveFinding] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try Self.recognize(MetadataSanitizer.uprightImage(in: imageData)) })
            }
        }
    }

    // Vision scales large images down and can then miss every line on a 5K or 6K screenshot.
    private static let tileSide = 2048
    /// Wide enough that a token cut by one tile's edge is whole in the next tile.
    private static let tileOverlap = 768

    private static func recognize(_ image: CGImage) throws -> [SensitiveFinding] {
        let canvas = CGSize(width: image.width, height: image.height)
        var result: [SensitiveFinding] = []
        for tile in tiles(width: image.width, height: image.height) {
            guard let part = image.cropping(to: tile) else { throw CocoaError(.fileReadCorruptFile) }
            let found = try autoreleasepool { try recognizeTile(part) }
            for finding in found {
                merge(
                    SensitiveFinding(kind: finding.kind, bounds: imageBounds(finding.bounds, in: tile, of: canvas)),
                    into: &result
                )
            }
        }
        return result
    }

    /// Overlapping pieces covering the image, in pixels from the top-left corner.
    static func tiles(width: Int, height: Int) -> [CGRect] {
        func spans(_ length: Int) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var start = 0
            while true {
                let end = min(start + tileSide, length)
                result.append(start..<end)
                if end == length { return result }
                start += tileSide - tileOverlap
            }
        }
        return spans(height).flatMap { y in
            spans(width).map { x in CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count) }
        }
    }

    /// Converts fractions of a tile (bottom-left origin) to fractions of the whole image.
    static func imageBounds(_ bounds: CGRect, in tile: CGRect, of canvas: CGSize) -> CGRect {
        CGRect(
            x: (tile.minX + bounds.minX * tile.width) / canvas.width,
            y: (canvas.height - tile.maxY + bounds.minY * tile.height) / canvas.height,
            width: bounds.width * tile.width / canvas.width,
            height: bounds.height * tile.height / canvas.height
        )
    }

    /// Text in an overlap or in both language passes is found twice, so boxes that mostly cover each other become one.
    static func merge(_ finding: SensitiveFinding, into result: inout [SensitiveFinding]) {
        let duplicate = result.firstIndex { other in
            let shared = other.bounds.intersection(finding.bounds)
            let smaller = min(other.bounds.width * other.bounds.height, finding.bounds.width * finding.bounds.height)
            return other.kind == finding.kind && !shared.isNull && shared.width * shared.height > smaller / 2
        }
        guard let duplicate else { return result.append(finding) }
        result[duplicate] = SensitiveFinding(
            kind: finding.kind, bounds: result[duplicate].bounds.union(finding.bounds)
        )
    }

    private static let readsThai: Bool = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        return ((try? request.supportedRecognitionLanguages()) ?? []).contains("th-TH")
    }()

    /// Reads the tile twice. One pass for both languages misreads long keys, and an English pass cannot read Thai labels.
    private static func recognizeTile(_ image: CGImage) throws -> [SensitiveFinding] {
        let handler = VNImageRequestHandler(cgImage: image)
        let english = try findings(using: handler, languages: ["en-US"])
        guard readsThai else { return english }
        // A failed Thai pass must not lose what the English pass found.
        return english + ((try? findings(using: handler, languages: ["th-TH", "en-US"])) ?? [])
    }

    private static func findings(
        using handler: VNImageRequestHandler, languages: [String]
    ) throws -> [SensitiveFinding] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        // Correction would "fix" keys and addresses into dictionary words.
        request.usesLanguageCorrection = false
        try handler.perform([request])

        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { (text: $0, bounds: observation.boundingBox) }
        }
        return SensitiveTextMatcher.matches(in: lines.map(\.text.string)).map { match in
            let line = lines[match.line]
            let box = (try? line.text.boundingBox(for: match.range))??.boundingBox
            // Without a precise box, hiding the whole line is the safe choice.
            return SensitiveFinding(kind: match.kind, bounds: box.flatMap { $0.isEmpty ? nil : $0 } ?? line.bounds)
        }
    }

    private static func makeWarmUpImage() -> CGImage? {
        guard let context = CGContext(
            data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: PortableColorSpace.sRGB.cgColorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
        context.setFillColor(gray: 0, alpha: 1)
        // Letter-like bars: recognition only loads fully when there is something that could be text.
        for x in stride(from: 20, to: 180, by: 16) {
            context.fill(CGRect(x: x, y: 18, width: 4, height: 24))
            context.fill(CGRect(x: x, y: 28, width: 11, height: 4))
        }
        return context.makeImage()
    }
}
