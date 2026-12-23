import CoreGraphics
import CryptoKit
import Foundation
import HarborCore
import ImageIO

actor WindowsIconCache {
    static let shared = WindowsIconCache()

    private final class Entry {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    private let storage = NSCache<NSString, Entry>()
    private let disk: WindowsIconDiskCache
    private let extract: @Sendable (URL) throws -> Data?

    init(
        cacheDirectory: URL? = nil,
        entryLimit: Int = 1024,
        maxAge: TimeInterval = 30 * 24 * 60 * 60,
        extract: @escaping @Sendable (URL) throws -> Data? = { url in
            WindowsExecutableIcon.iconData(in: try Data(contentsOf: url, options: .mappedIfSafe))
        }
    ) {
        disk = WindowsIconDiskCache(cacheDirectory: cacheDirectory, entryLimit: entryLimit, maxAge: maxAge)
        self.extract = extract
        storage.countLimit = 256
        storage.totalCostLimit = 4 * 1024 * 1024
    }

    func image(executablePath: String) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let url = URL(fileURLWithPath: executablePath)
        guard let version = ImageFileVersion(url), !Task.isCancelled else { return nil }
        let key = version.cacheKey as NSString
        if let cached = storage.object(forKey: key) { return cached.image }

        let hash = SHA256.hash(data: Data(version.cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = "v1-\(hash)"
        if let bytes = disk.read(name), !Task.isCancelled, let entry = Self.entry(from: bytes) {
            return remember(entry, key: key)
        }

        guard !Task.isCancelled else { return nil }
        let bytes: Data
        do {
            bytes = try extract(url).flatMap(Self.pixels(from:)) ?? IconPixels.noIcon
        } catch {
            // A failed read can recover without the executable's metadata changing.
            return nil
        }
        guard !Task.isCancelled, ImageFileVersion(url) == version, let entry = Self.entry(from: bytes) else { return nil }
        disk.write(bytes, name: name)
        return remember(entry, key: key)
    }

    private func remember(_ entry: Entry, key: NSString) -> CGImage? {
        storage.setObject(entry, forKey: key, cost: entry.image.map(ImageThumbnail.cost) ?? 1)
        return entry.image
    }

    private static func entry(from bytes: Data) -> Entry? {
        if bytes == IconPixels.noIcon { return Entry(nil) }
        return IconPixels.image(from: bytes).map(Entry.init)
    }

    private static func pixels(from ico: Data) -> Data? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(ico as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }

        // Prefer the smallest frame at or above Retina size, then the largest smaller frame.
        let frames = (0..<CGImageSourceGetCount(source)).compactMap { index -> (index: Int, size: Int)? in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { return nil }
            return (index, max(width, height))
        }.sorted {
            if ($0.size >= IconPixels.maxSide) != ($1.size >= IconPixels.maxSide) { return $0.size >= IconPixels.maxSide }
            return $0.size >= IconPixels.maxSide ? $0.size < $1.size : $0.size > $1.size
        }
        for frame in frames {
            if let image = ImageThumbnail.decode(source, index: frame.index, maxPixelSize: IconPixels.maxSide),
               let bytes = IconPixels.encode(image) { return bytes }
        }
        return nil
    }
}

enum IconPixels {
    static let maxSide = 64
    static let maxBytes = 2 + maxSide * maxSide * 4
    static let noIcon = Data([0, 0])
    private static let format = CGBitmapInfo.byteOrder32Big.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    )
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // Two dimension bytes followed by tightly packed premultiplied RGBA8 pixels.
    static func encode(_ image: CGImage) -> Data? {
        let width = image.width
        let height = image.height
        guard (1...maxSide).contains(width), (1...maxSide).contains(height),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace, bitmapInfo: format.rawValue),
              let buffer = context.data else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var bytes = Data([UInt8(width), UInt8(height)])
        bytes.append(buffer.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        return bytes
    }

    static func image(from bytes: Data) -> CGImage? {
        let dimensions = Array(bytes.prefix(2))
        guard dimensions.count == 2 else { return nil }
        let width = Int(dimensions[0])
        let height = Int(dimensions[1])
        guard (1...maxSide).contains(width), (1...maxSide).contains(height),
              bytes.count == 2 + width * height * 4,
              let provider = CGDataProvider(data: bytes.dropFirst(2) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace, bitmapInfo: format, provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }
}
