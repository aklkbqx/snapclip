import AppKit
import Foundation
import Testing
@testable import SnapClipCore

@Suite("PasteboardEncoderAndCache")
struct PasteboardWriterTests {
    @Test("Encodes PNG input directly and attaches readable TIFF representation")
    func encodesPNGAndTIFF() throws {
        let png = TestFixtures.makeValidPNGData(width: 36, height: 24)
        let payload = PasteboardImageEncoder.encode(data: png, contentType: .png, includeTiff: true)

        #expect(payload != nil)
        #expect(payload?.pngData == png)
        #expect(payload?.tiffData != nil)
        if let tiff = payload?.tiffData {
            let rep = NSBitmapImageRep(data: tiff)
            #expect(rep?.pixelsWide == 36)
            #expect(rep?.pixelsHigh == 24)
        }
    }

    @Test("Omits TIFF when disabled")
    func omitsTIFFWhenDisabled() {
        let png = TestFixtures.makeValidPNGData(width: 16, height: 16)
        let payload = PasteboardImageEncoder.encode(data: png, contentType: .png, includeTiff: false)

        #expect(payload != nil)
        #expect(payload?.tiffData == nil)
    }

    @Test("Transcodes JPEG input into valid PNG plus TIFF")
    func transcodesJPEGToPNG() {
        let jpeg = TestFixtures.makeValidJPEGData(width: 28, height: 14)
        let payload = PasteboardImageEncoder.encode(data: jpeg, contentType: .jpeg, includeTiff: true)

        #expect(payload != nil)
        if let png = payload?.pngData {
            let dims = StabilityReader.decodePixelDimensions(from: png)
            #expect(dims?.width == 28)
            #expect(dims?.height == 14)
        }
        #expect(payload?.tiffData != nil)
    }

    @Test("Returns nil for invalid image data")
    func returnsNilOnInvalidBytes() {
        let invalid = Data("not-an-image".utf8)
        let payload = PasteboardImageEncoder.encode(data: invalid, contentType: .jpeg, includeTiff: true)
        #expect(payload == nil)
    }

    @Test("BoundedKeyValueCache evicts oldest key after hitting capacity")
    func boundedCacheEviction() {
        var cache = BoundedKeyValueCache<String, String>(capacity: 2)
        cache["a"] = "1"
        cache["b"] = "2"
        cache["c"] = "3"

        #expect(cache["a"] == nil)
        #expect(cache["b"] == "2")
        #expect(cache["c"] == "3")
    }

    @Test("Writes file URL to an isolated pasteboard for video clipboard paste", arguments: [false, true])
    func writesFileURLToIsolatedPasteboard(thisMacOnly: Bool) async throws {
        let dir = try TestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mov = dir.appendingPathComponent("Screen Recording.mov")
        try await TestFixtures.makeValidMOVFile(at: mov, durationSeconds: 0.2)

        let options = SystemPasteboardWriter(thisMacOnly: thisMacOnly).options
        #expect(options == (thisMacOnly ? .currentHostOnly : []))
        let (wrote, readPaths) = await MainActor.run {
            let pb = NSPasteboard.withUniqueName()
            defer { pb.releaseGlobally() }
            let ok = SystemPasteboardWriter.write(mov as NSURL, to: pb, options: options)
            let objs = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
            return (ok, objs.map { $0.standardizedFileURL.path })
        }

        #expect(wrote == true)
        #expect(readPaths == [mov.standardizedFileURL.path])

        let missing = dir.appendingPathComponent("missing.mov")
        let missingResult = await SystemPasteboardWriter().writeFileURL(missing)
        #expect(missingResult == false)
    }
}

@Suite("Clipboard publication guards")
struct PublicationTests {
    @Test("Reject an unverified conversion")
    func failedConversion() {
        let jpeg = TestFixtures.makeValidJPEGData()
        let result = PasteboardImageEncoder.encode(data: jpeg, contentType: .jpeg, includeTiff: true) { _ in nil }
        #expect(result == nil)
    }

    @Test("Rebuilt representations do not contain marked properties")
    func cleanTypes() throws {
        let jpeg = ImageFixtures.encode([ImageFixtures.gradient()], as: .jpeg, orientation: 6)
        let result = try #require(PasteboardImageEncoder.encode(data: jpeg, contentType: .jpeg, includeTiff: true))
        let tiff = try #require(result.tiffData)
        for bytes in [result.pngData, tiff] {
            #expect(!ImageFixtures.leaksMarker(bytes))
            #expect(StabilityReader.decodePixelDimensions(from: bytes)?.width == 24)
        }
    }

    @MainActor
    @Test("An external copy or newer capture cancels a prepared write")
    func ownership() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let lease = ClipboardLease(board: board, isCurrent: { true })
        #expect(lease.write("first" as NSString, options: []))
        #expect(lease.write("second" as NSString, options: []))
        board.clearContents()
        board.setString("outside", forType: .string)
        #expect(!lease.write("stale edit" as NSString, options: []))
        let stale = ClipboardLease(board: board, isCurrent: { false })
        #expect(!stale.write("stale capture" as NSString, options: []))
        #expect(board.string(forType: .string) == "outside")
    }
}
