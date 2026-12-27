import CoreGraphics
import Foundation

/// Paints solid boxes over parts of an image. Nothing under a box survives in the returned bytes.
enum ImageRedactor {
    /// `regions` are fractions of the upright image, measured from the bottom-left corner.
    /// `growing` adds a margin for recognition boxes; areas chosen by hand are covered as drawn.
    static func redact(_ data: Data, regions: [CGRect], growing: Bool = true) throws -> SanitizedImage {
        try MetadataSanitizer.redraw(data) { context, image in
            let canvas = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.draw(image, in: canvas)
            // Copy mode without smoothing replaces every covered pixel; a blurred edge could still hint at letters.
            context.setBlendMode(.copy)
            context.setShouldAntialias(false)
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            for region in regions {
                context.fill(pixelBox(for: region, in: canvas, growing: growing))
            }
        }
    }

    /// Grows the box a little because recognition boxes can clip ascenders and the first or last letter.
    static func pixelBox(for region: CGRect, in canvas: CGRect, growing: Bool = true) -> CGRect {
        let box = CGRect(
            x: region.minX * canvas.width,
            y: region.minY * canvas.height,
            width: region.width * canvas.width,
            height: region.height * canvas.height
        )
        // Any touched pixel is covered whole. The tiny inset keeps rounding errors from adding a row or column.
        guard growing else { return box.insetBy(dx: 1e-6, dy: 1e-6).integral.intersection(canvas) }
        let margin = max(3, box.height * 0.2)
        return box.insetBy(dx: -margin, dy: -margin).integral.intersection(canvas)
    }
}
