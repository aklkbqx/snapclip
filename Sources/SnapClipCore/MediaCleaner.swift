import Foundation

public enum MediaCleanerError: LocalizedError, Equatable {
    case unsupportedType(String)
    case formatWouldChange(from: String, to: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedType(let name):
            "\(name) is not a supported image or video"
        case .formatWouldChange(let from, let to):
            "Cleaning turns .\(from) into .\(to), which cannot replace the original. Run without --in-place to get a copy"
        }
    }
}

/// Cleans image and video files that already exist on disk.
public struct MediaCleaner: Sendable {
    public enum Placement: Equatable, Sendable {
        case besideOriginal
        case directory(URL)
        case inPlace
    }

    private let store: DestinationStore

    public init(store: DestinationStore = DestinationStore()) {
        self.store = store
    }

    /// Writes a cleaned file and returns its location. The original changes only with `.inPlace`.
    public func clean(_ input: URL, placement: Placement, naming: FileNaming) throws -> URL {
        // Follow symlinks so an in-place clean changes the file and not the link.
        let original = input.resolvingSymlinksInPath()
        if SupportedMedia.isVideo(extension: original.pathExtension) {
            return try cleanMovie(original, input: input, placement: placement, naming: naming)
        }
        guard SupportedMedia.isImage(extension: original.pathExtension) else {
            throw MediaCleanerError.unsupportedType(input.lastPathComponent)
        }
        let revision = try FileRevision(original)
        let image = try MetadataSanitizer.sanitize(Data(contentsOf: original))

        switch placement {
        case .besideOriginal:
            return try writeCopy(of: image, original: input, to: input.deletingLastPathComponent(), naming: naming)
        case .directory(let directory):
            return try writeCopy(of: image, original: input, to: directory, naming: naming)
        case .inPlace:
            try replace(original, with: image, matching: revision)
            return original
        }
    }

    private func cleanMovie(_ original: URL, input: URL, placement: Placement, naming: FileNaming) throws -> URL {
        let directory: URL
        switch placement {
        case .inPlace:
            try store.replaceMovie(original, prepare: MovieMetadataCleaner.clean)
            return original
        case .besideOriginal: directory = input.deletingLastPathComponent()
        case .directory(let chosen): directory = chosen
        }
        let stem = input.deletingPathExtension().lastPathComponent
        let fileExtension = original.pathExtension.lowercased()
        let name = naming.fileName(
            forOriginal: "\(stem)-clean.\(fileExtension)", fileExtension: fileExtension, neutralPrefix: "video"
        )
        return try store.copyToDestination(original, fileName: name, toDirectory: directory) { copy in
            try MovieMetadataCleaner.clean(copy)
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

    private func replace(_ original: URL, with image: SanitizedImage, matching revision: FileRevision) throws {
        let currentExtension = original.pathExtension.lowercased()
        let normalized = currentExtension == "jpeg" ? "jpg" : currentExtension
        guard normalized == image.fileExtension else {
            throw MediaCleanerError.formatWouldChange(from: currentExtension, to: image.fileExtension)
        }
        try store.overwrite(original, with: image.data, matching: revision)
    }
}
