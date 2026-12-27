import CoreGraphics

/// Places an image inside a view and turns drags on that view into regions of the image.
public struct CoverSelection: Equatable, Sendable {
    /// Where the image is drawn, in view points measured from the bottom left.
    public let imageRect: CGRect

    /// Shows the whole image, centred. `maxScale` is the most view points one image pixel may take.
    public init(imageSize: CGSize, in bounds: CGRect, maxScale: CGFloat = 1) {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            imageRect = .zero
            return
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height, maxScale)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        imageRect = CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// The part of the image between two points, as fractions measured from the bottom left.
    /// Returns nil for a click and for a drag that never touches the image.
    public func region(from start: CGPoint, to end: CGPoint) -> CGRect? {
        let drag = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(start.x - end.x),
            height: abs(start.y - end.y)
        )
        guard drag.width >= 2, drag.height >= 2 else { return nil }
        let visible = drag.intersection(imageRect)
        guard !visible.isEmpty else { return nil }
        return CGRect(
            x: (visible.minX - imageRect.minX) / imageRect.width,
            y: (visible.minY - imageRect.minY) / imageRect.height,
            width: visible.width / imageRect.width,
            height: visible.height / imageRect.height
        )
    }

    /// Where a region is drawn in the view.
    public func viewRect(for region: CGRect) -> CGRect {
        CGRect(
            x: imageRect.minX + region.minX * imageRect.width,
            y: imageRect.minY + region.minY * imageRect.height,
            width: region.width * imageRect.width,
            height: region.height * imageRect.height
        )
    }
}
