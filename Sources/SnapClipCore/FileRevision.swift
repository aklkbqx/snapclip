import Foundation

/// A path can be reused while a capture is encoding or waiting for the clipboard.
struct FileRevision: Equatable, Sendable {
    private let volume: UInt64
    private let inode: UInt64
    private let modified: Date
    private let size: UInt64

    init(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let volume = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else { throw POSIXError(.EINVAL) }
        self.volume = volume.uint64Value
        self.inode = inode.uint64Value
        self.modified = modified
        self.size = size.uint64Value
    }

    func check(_ url: URL) throws {
        guard try FileRevision(url) == self else { throw POSIXError(.EBUSY) }
    }
}
