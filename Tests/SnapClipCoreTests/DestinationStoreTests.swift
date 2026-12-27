import Foundation
import Testing
@testable import SnapClipCore

@Suite("DestinationStore")
struct DestinationStoreTests {
    @Test("Sorts supported media oldest-first and ignores unsupported extensions")
    func sortsChronologicallyAndFilters() throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DestinationStore()
        let first = dir.appendingPathComponent("b-first.png")
        let second = dir.appendingPathComponent("a-second.mov")
        let ignored = dir.appendingPathComponent("notes.txt")

        try Data("one".utf8).write(to: first)
        Thread.sleep(forTimeInterval: 0.03)
        try Data("two".utf8).write(to: second)
        try Data("skip".utf8).write(to: ignored)

        let all = store.sortedMediaURLs(in: dir, includeVideos: true)
        #expect(all.map(\.lastPathComponent) == ["b-first.png", "a-second.mov"])

        let imagesOnly = store.sortedMediaURLs(in: dir, includeVideos: false)
        #expect(imagesOnly.map(\.lastPathComponent) == ["b-first.png"])
    }

    @Test("Resolves filename collisions with numbered suffixes")
    func resolvesCollisions() throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DestinationStore()
        let name = "Screenshot.png"
        let first = store.uniqueDestinationURL(for: name, in: dir)
        #expect(first.lastPathComponent == "Screenshot.png")
        try Data("1".utf8).write(to: first)

        let second = store.uniqueDestinationURL(for: name, in: dir)
        #expect(second.lastPathComponent == "Screenshot (2).png")
        try Data("2".utf8).write(to: second)

        let third = store.uniqueDestinationURL(for: name, in: dir)
        #expect(third.lastPathComponent == "Screenshot (3).png")
    }

    @Test("Moves files cleanly to destination and trashing moves out of directory")
    func movesAndTrashesFiles() throws {
        let staging = try TestFixtures.makeTempDirectory()
        let dest = try TestFixtures.makeTempDirectory()
        var trashedURL: URL?
        defer {
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.removeItem(at: dest)
            if let trashedURL {
                try? FileManager.default.removeItem(at: trashedURL)
            }
        }

        let source = staging.appendingPathComponent("cap.png")
        try Data("payload".utf8).write(to: source)

        let store = DestinationStore()
        let moved = try store.moveToDestination(from: source, toDirectory: dest)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(FileManager.default.fileExists(atPath: moved.path))

        trashedURL = try store.trashFile(at: moved)
        #expect(!FileManager.default.fileExists(atPath: moved.path))
    }
}

@Suite("Transactional placement")
struct TransactionalPlacementTests {
    @Test("A failed source removal rolls back cross-volume placement")
    func sourceRemovalFailure() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("old.mov")
        let dest = root.appendingPathComponent("new.mov")
        try Data([1, 2, 3]).write(to: source)
        #expect(throws: POSIXError.self) {
            try DestinationStore().copyAcrossVolumes(from: source, to: dest) { _ in throw POSIXError(.EACCES) }
        }
        #expect(try Data(contentsOf: source) == Data([1, 2, 3]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["old.mov"])
    }

    @Test("Failed movie preparation never replaces the original")
    func interruptedMovie() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.mp4")
        try Data([1, 2, 3]).write(to: source)
        #expect(throws: POSIXError.self) {
            try DestinationStore().replaceMovie(source) { copy in
                try Data([4]).write(to: copy)
                throw POSIXError(.ENOSPC)
            }
        }
        #expect(try Data(contentsOf: source) == Data([1, 2, 3]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["original.mp4"])
    }
}

extension TransactionalPlacementTests {
    @Test("An image replaced during cleaning wins over a stale edit")
    func changedImage() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("image.png")
        try Data([1, 2]).write(to: image)
        let before = try FileRevision(image)
        try Data([3, 4]).write(to: image, options: .atomic)
        #expect(throws: POSIXError.self) {
            try DestinationStore().overwrite(image, with: Data([5, 6]), matching: before)
        }
        #expect(try Data(contentsOf: image) == Data([3, 4]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["image.png"])
    }

    @Test("An interrupted move cannot roll back another application's replacement")
    func replacedDestination() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("target.mov")
        try Data([1, 2]).write(to: source)
        #expect(throws: POSIXError.self) {
            _ = try DestinationStore().copyAcrossVolumes(from: source, to: destination) { _ in
                try Data([3, 4]).write(to: destination, options: .atomic)
                throw POSIXError(.EACCES)
            }
        }
        #expect(try Data(contentsOf: destination) == Data([3, 4]))
        #expect(try Data(contentsOf: source) == Data([1, 2]))
    }
}

extension TransactionalPlacementTests {
    @Test("If the source vanishes during cleanup the last copy survives")
    func missingOriginal() throws {
        let root = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        let destination = root.appendingPathComponent("target.mov")
        try Data([1, 2]).write(to: source)
        #expect(throws: (any Error).self) {
            _ = try DestinationStore().copyAcrossVolumes(from: source, to: destination) { url in
                try FileManager.default.removeItem(at: url)
                throw POSIXError(.EIO)
            }
        }
        #expect(try Data(contentsOf: destination) == Data([1, 2]))
    }
}
