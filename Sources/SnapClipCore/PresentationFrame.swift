import CoreGraphics
import Foundation

/// Puts an image on a larger background with padding, rounded corners, and a shadow. The image is never scaled.
enum PresentationFrame {
    static func render(_ data: Data) throws -> SanitizedImage {
        try MetadataSanitizer.redraw(
            data,
            canvasSize: { image in
                let padding = padding(for: image)
                return (image.width + padding * 2, image.height + padding * 2)
            },
            draw: { context, image in
                let padding = padding(for: image)
                let canvas = CGRect(x: 0, y: 0, width: context.width, height: context.height)
                // Whole-pixel offset at 1:1, so every source pixel lands on exactly one canvas pixel.
                let picture = CGRect(x: padding, y: padding, width: image.width, height: image.height)
                context.interpolationQuality = .none
                drawBackground(in: canvas, context: context)

                // Window captures bring their own corners and shadow.
                guard !hasTransparentCorner(image) else {
                    context.draw(image, in: picture)
                    return
                }
                let radius = min(CGFloat(padding) * 0.2, picture.width / 2, picture.height / 2)
                let outline = CGPath(roundedRect: picture, cornerWidth: radius, cornerHeight: radius, transform: nil)
                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -CGFloat(padding) * 0.15),
                    blur: CGFloat(padding) * 0.6,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45)
                )
                context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                context.addPath(outline)
                context.fillPath()
                context.restoreGState()

                context.addPath(outline)
                context.clip()
                context.draw(image, in: picture)
            }
        )
    }

    static func padding(for image: CGImage) -> Int {
        min(max(max(image.width, image.height) * 6 / 100, 32), 160)
    }

    private static func drawBackground(in canvas: CGRect, context: CGContext) {
        let colors = [
            CGColor(srgbRed: 0.42, green: 0.52, blue: 0.68, alpha: 1),
            CGColor(srgbRed: 0.72, green: 0.76, blue: 0.84, alpha: 1)
        ]
        guard let gradient = CGGradient(colorsSpace: context.colorSpace, colors: colors as CFArray, locations: nil) else {
            context.setFillColor(colors[0])
            context.fill(canvas)
            return
        }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: canvas.minX, y: canvas.maxY),
            end: CGPoint(x: canvas.maxX, y: canvas.minY),
            options: []
        )
    }

    private static func hasTransparentCorner(_ image: CGImage) -> Bool {
        guard ![.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo) else { return false }
        let corners = [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1)]
        return corners.contains { x, y in
            guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                  let context = CGContext(
                      data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                      space: PortableColorSpace.sRGB.cgColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            return bytes[3] < 255
        }
    }
}
