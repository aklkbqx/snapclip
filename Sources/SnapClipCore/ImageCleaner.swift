import Foundation

public enum ImageCleanerError: LocalizedError, Equatable {
    case notAnImage(String)
    case formatWouldChange(from: String, to: String)

    public var errorDescription: String? {
        switch self {
        case .notAnImage(let name):
            "\(name) is not a supported image"
        case .formatWouldChange(let from, let to):
            "Cleaning turns .\(from) into .\(to), which cannot replace the original. Run without --in-place to get a copy"
        }
    }
}

/// Cleans image files that already exist on disk.
public struct ImageCleaner: Sendable {
    public enum Placement: Equatable, Sendable {
        case besideOriginal
        case directory(URL)
        case inPlace
    }

    private let store: DestinationStore

    public init(store: DestinationStore = DestinationStore()) {
        self.store = store
    }

    /// Writes a cleaned image and returns its location. The original changes only with `.inPlace`.
    public func clean(_ input: URL, placement: Placement, naming: FileNaming) throws -> URL {
        // Follow symlinks so an in-place clean replaces the image and not the link.
        let original = input.resolvingSymlinksInPath()
        guard SupportedMedia.isImage(extension: original.pathExtension.lowercased()) else {
            throw ImageCleanerError.notAnImage(input.lastPathComponent)
        }
        let image = try MetadataSanitizer.sanitize(Data(contentsOf: original))

        switch placement {
        case .besideOriginal:
            return try writeCopy(of: image, original: input, to: input.deletingLastPathComponent(), naming: naming)
        case .directory(let directory):
            return try writeCopy(of: image, original: input, to: directory, naming: naming)
        case .inPlace:
            try replace(original, with: image)
            return original
        }
    }

    private func writeCopy(
        of image: SanitizedImage,
        original: URL,
        to directory: URL,
        naming: FileNaming
    ) throws -> URL {
        let stem = original.deletingPathExtension().lastPathComponent
        let name = naming.fileName(forOriginal: "\(stem)-clean.\(image.fileExtension)", fileExtension: image.fileExtension)
        return try store.writeToDestination(image.data, fileName: name, toDirectory: directory)
    }

    private func replace(_ original: URL, with image: SanitizedImage) throws {
        let currentExtension = original.pathExtension.lowercased()
        let normalized = currentExtension == "jpeg" ? "jpg" : currentExtension
        guard normalized == image.fileExtension else {
            throw ImageCleanerError.formatWouldChange(from: currentExtension, to: image.fileExtension)
        }
        try store.overwrite(original, with: image.data)
    }
}
