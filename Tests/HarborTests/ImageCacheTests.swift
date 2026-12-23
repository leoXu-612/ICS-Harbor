import CoreGraphics
import Foundation
import HarborCore
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Harbor

final class ImageCacheTests: XCTestCase {
    func testArtworkDownsamplesForEachTargetAndReusesDecodedPixelsUntilMtimeChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = fixture.root.appendingPathComponent("artwork.png")
        try Self.png(width: 960, height: 480).write(to: url)
        let cache = ArtworkCache()
        let thumbnail = await cache.image(path: url.path, maxPixelSize: 96)
        let hero = await cache.image(path: url.path, maxPixelSize: 720)
        let thumbnailImage = try XCTUnwrap(thumbnail)
        let heroImage = try XCTUnwrap(hero)
        XCTAssertEqual([thumbnailImage.width, thumbnailImage.height], [96, 48])
        XCTAssertEqual([heroImage.width, heroImage.height], [720, 360])
        XCTAssertEqual(ImageThumbnail.cost(of: thumbnailImage), thumbnailImage.bytesPerRow * 48)
        XCTAssertGreaterThanOrEqual(ImageThumbnail.cost(of: heroImage), 720 * 360 * 4)

        let warm = await cache.image(path: url.path, maxPixelSize: 96)
        XCTAssertTrue(warm === thumbnail)
        try fixture.setMtime(url, to: Date(timeIntervalSince1970: 1_000))
        let updated = await cache.image(path: url.path, maxPixelSize: 96)
        XCTAssertNotNil(updated)
        XCTAssertFalse(updated === thumbnail)
    }

    func testWindowsIconMemoryAndDiskHitsReusePixelsWithoutExtractingAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try fixture.executable("program", frame: Self.png(width: 96, height: 96), side: 96)
        let cache = WindowsIconCache(cacheDirectory: fixture.cache)
        let first = await cache.image(executablePath: file.path)
        let image = try XCTUnwrap(first)
        XCTAssertEqual([image.width, image.height], [64, 64])
        let warm = await cache.image(executablePath: file.path)
        XCTAssertTrue(warm === image)

        let entry = try XCTUnwrap(fixture.entries().first)
        let bytes = try Data(contentsOf: entry)
        XCTAssertEqual(bytes.count, 2 + 64 * 64 * 4)
        XCTAssertEqual(Array(bytes.prefix(6)), [64, 64, 255, 0, 0, 255])

        let cold = WindowsIconCache(cacheDirectory: fixture.cache, extract: Self.unexpectedExtraction)
        let diskHit = await cold.image(executablePath: file.path)
        let diskImage = try XCTUnwrap(diskHit)
        XCTAssertEqual(diskImage.dataProvider?.data.map { $0 as Data }, image.dataProvider?.data.map { $0 as Data })
        let diskWarm = await cold.image(executablePath: file.path)
        XCTAssertTrue(diskWarm === diskImage)
    }

    func testLegacyBitmapIconRemainsDecodable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let side = 32
        var bitmap = Data(repeating: 0, count: 40 + side * side * 4 + side * 4)
        Self.put(40, at: 0, into: &bitmap)
        Self.put(side, at: 4, into: &bitmap)
        Self.put(side * 2, at: 8, into: &bitmap)
        Self.put(1, at: 12, width: 2, into: &bitmap)
        Self.put(32, at: 14, width: 2, into: &bitmap)
        for row in 0..<side {
            for col in 0..<side {
                Self.put(0xff00ff00, at: 40 + (row * side + col) * 4, into: &bitmap)
            }
        }
        let file = try fixture.executable("legacy", frame: bitmap, side: side)
        let cache = WindowsIconCache(cacheDirectory: fixture.cache)
        let result = await cache.image(executablePath: file.path)
        let image = try XCTUnwrap(result)
        XCTAssertEqual([image.width, image.height], [side, side])
        XCTAssertEqual(Array(try Data(contentsOf: XCTUnwrap(fixture.entries().first)).prefix(6)),
                       [32, 32, 0, 255, 0, 255])
    }

    func testNegativeResultsPersistAndBothMtimeAndSizeInvalidateThem() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try fixture.executable("changing")
        let valid = try Data(contentsOf: file)
        let invalid = Data(repeating: 0, count: valid.count)
        let originalTime = Date(timeIntervalSince1970: 10_000)
        let changedTime = originalTime.addingTimeInterval(60)
        try invalid.write(to: file)
        try fixture.setMtime(file, to: originalTime)

        let cache = WindowsIconCache(cacheDirectory: fixture.cache)
        let missing = await cache.image(executablePath: file.path)
        XCTAssertNil(missing)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(fixture.entries().first)), Data([0, 0]))
        let cold = WindowsIconCache(cacheDirectory: fixture.cache, extract: Self.unexpectedExtraction)
        let missingOnDisk = await cold.image(executablePath: file.path)
        let missingInMemory = await cold.image(executablePath: file.path)
        XCTAssertNil(missingOnDisk)
        XCTAssertNil(missingInMemory)

        try valid.write(to: file)
        try fixture.setMtime(file, to: changedTime)
        let mtimeRefresh = await cache.image(executablePath: file.path)
        XCTAssertNotNil(mtimeRefresh)

        try (invalid + Data([0])).write(to: file)
        try fixture.setMtime(file, to: changedTime)
        let sizeRefresh = await cache.image(executablePath: file.path)
        XCTAssertNil(sizeRefresh)
        XCTAssertEqual(try fixture.entries().count, 3)
    }

    func testDiskBoundsEvictOldestAndExpiredEntries() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let limit = 2
        let maxAge: TimeInterval = 86_400
        let cache = WindowsIconCache(cacheDirectory: fixture.cache, entryLimit: limit, maxAge: maxAge)
        let a = try fixture.executable("a")
        let b = try fixture.executable("b")
        let c = try fixture.executable("c")
        _ = await cache.image(executablePath: a.path)
        let oldest = try XCTUnwrap(fixture.entries().first)
        try fixture.setMtime(oldest, to: Date().addingTimeInterval(-3_600))
        _ = await cache.image(executablePath: b.path)
        _ = await cache.image(executablePath: c.path)
        let bounded = try fixture.entries()
        XCTAssertEqual(bounded.count, limit)
        XCTAssertFalse(bounded.contains(oldest))

        for entry in bounded {
            try Data([0, 0]).write(to: entry)
            try fixture.setMtime(entry, to: Date().addingTimeInterval(-2 * maxAge))
        }
        let cold = WindowsIconCache(cacheDirectory: fixture.cache, entryLimit: limit, maxAge: maxAge)
        let renewed = await cold.image(executablePath: c.path)
        XCTAssertNotNil(renewed)
        XCTAssertEqual(try fixture.entries().count, 1)
    }

    func testDiskCacheDoesNotFollowDirectoryOrEntrySymlinks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let fm = FileManager.default
        let file = try fixture.executable("program")
        let target = fixture.root.appendingPathComponent("outside")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)

        let linkedRoot = fixture.root.appendingPathComponent("linked-root")
        try fm.createSymbolicLink(at: linkedRoot, withDestinationURL: target)
        let rootCache = WindowsIconCache(cacheDirectory: linkedRoot.appendingPathComponent("Cache"))
        let linkedRootImage = await rootCache.image(executablePath: file.path)
        XCTAssertNotNil(linkedRootImage)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)

        try fm.createSymbolicLink(at: fixture.cache, withDestinationURL: target)
        let linkedCache = WindowsIconCache(cacheDirectory: fixture.cache)
        let linkedCacheImage = await linkedCache.image(executablePath: file.path)
        XCTAssertNotNil(linkedCacheImage)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
        try fm.removeItem(at: fixture.cache)

        try fm.createDirectory(at: fixture.cache, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: fixture.icons, withDestinationURL: target)
        let linkedIcons = WindowsIconCache(cacheDirectory: fixture.cache)
        let linkedIconsImage = await linkedIcons.image(executablePath: file.path)
        XCTAssertNotNil(linkedIconsImage)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
        try fm.removeItem(at: fixture.icons)

        let normal = WindowsIconCache(cacheDirectory: fixture.cache)
        _ = await normal.image(executablePath: file.path)
        let entry = try XCTUnwrap(fixture.entries().first)
        try fm.removeItem(at: entry)
        let sentinel = target.appendingPathComponent("sentinel")
        try Data([0, 0]).write(to: sentinel)
        try fm.createSymbolicLink(at: entry, withDestinationURL: sentinel)
        let cold = WindowsIconCache(cacheDirectory: fixture.cache)
        let recovered = await cold.image(executablePath: file.path)
        XCTAssertNotNil(recovered)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([0, 0]))
    }

    func testCancelledLoadsReturnFallbackAndDoNotPersistResults() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try fixture.executable("cancelled")
        let artwork = fixture.root.appendingPathComponent("artwork.png")
        try Self.png(width: 96, height: 96).write(to: artwork)
        let artworkCache = ArtworkCache()
        let cancelledArtwork = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await artworkCache.image(path: artwork.path, maxPixelSize: 96)
        }.value
        XCTAssertNil(cancelledArtwork)

        let iconCache = WindowsIconCache(cacheDirectory: fixture.cache) { url in
            let icon = WindowsExecutableIcon.iconData(in: try Data(contentsOf: url))
            withUnsafeCurrentTask { $0?.cancel() }
            return icon
        }
        let cancelledIcon = await Task { await iconCache.image(executablePath: file.path) }.value
        XCTAssertNil(cancelledIcon)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.icons.path))
        let subsequent = WindowsIconCache(cacheDirectory: fixture.cache)
        let image = await subsequent.image(executablePath: file.path)
        XCTAssertNotNil(image)
    }

    private enum FixtureError: Error { case unexpectedExtraction }

    private static let unexpectedExtraction: @Sendable (URL) throws -> Data? = { _ in
        XCTFail("A cache hit reached the executable reader")
        throw FixtureError.unexpectedExtraction
    }

    private static func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func put(_ value: Int, at offset: Int, width: Int = 4, into data: inout Data) {
        for byte in 0..<width { data[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8)) }
    }

    private struct Fixture {
        let root: URL
        var cache: URL { root.appendingPathComponent("Cache") }
        var icons: URL { cache.appendingPathComponent("Icons") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func entries() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: icons, includingPropertiesForKeys: nil)
        }

        func setMtime(_ url: URL, to date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        func executable(_ name: String, frame: Data? = nil, side: Int = 32) throws -> URL {
            let frame = try frame ?? ImageCacheTests.png(width: side, height: side)
            // One PE32+ resource section with an RT_GROUP_ICON pointing at one RT_ICON frame.
            let resourceSize = 0x100 + frame.count
            var pe = Data(repeating: 0, count: 0x300)
            for (offset, value) in [
                (0x3c, 0x80), (0x80, 0x4550), (0x104, 16), (0x118, 0x1000), (0x11c, resourceSize),
                (0x194, 0x1000), (0x198, resourceSize), (0x19c, 0x200),
                (0x210, 3), (0x214, 0x80000020), (0x218, 14), (0x21c, 0x80000050),
                (0x230, 7), (0x234, 0x80000038), (0x248, 1033), (0x24c, 0x90),
                (0x260, 101), (0x264, 0x80000068), (0x278, 1033), (0x27c, 0xa0),
                (0x290, 0x1100), (0x294, frame.count), (0x2a0, 0x10c0), (0x2a4, 20), (0x2ce, frame.count)
            ] {
                ImageCacheTests.put(value, at: offset, into: &pe)
            }
            for (offset, value) in [
                (0, 0x5a4d), (0x86, 1), (0x94, 240), (0x98, 0x20b),
                (0x20e, 2), (0x22e, 1), (0x246, 1), (0x25e, 1), (0x276, 1),
                (0x2c2, 1), (0x2c4, 1), (0x2ca, 1), (0x2cc, 32), (0x2d2, 7)
            ] {
                ImageCacheTests.put(value, at: offset, width: 2, into: &pe)
            }
            pe[0x2c6] = UInt8(side)
            pe[0x2c7] = UInt8(side)
            pe.append(frame)
            let url = root.appendingPathComponent(name + ".exe")
            try pe.write(to: url)
            return url
        }
    }
}
