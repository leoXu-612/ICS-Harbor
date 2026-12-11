import CoreGraphics
import Darwin
import Foundation
import ImageIO

struct ImageFileVersion: Hashable {
    let path: String
    let seconds: Int
    let nanoseconds: Int
    let size: Int64

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        path = url.path
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        size = info.st_size
    }

    var cacheKey: String { "\(seconds):\(nanoseconds):\(size):\(path)" }
}

actor ArtworkCache {
    static let shared = ArtworkCache()
    private let storage = NSCache<NSString, CGImage>()

    init() {
        storage.countLimit = 80
        storage.totalCostLimit = 64 * 1024 * 1024
    }

    func image(path: String, maxPixelSize: Int) -> CGImage? {
        guard !Task.isCancelled, maxPixelSize > 0 else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let version = ImageFileVersion(url), !Task.isCancelled else { return nil }
        let key = "\(maxPixelSize):\(version.cacheKey)" as NSString
        if let cached = storage.object(forKey: key) { return cached }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = ImageThumbnail.decode(source, index: 0, maxPixelSize: maxPixelSize),
              !Task.isCancelled, ImageFileVersion(url) == version else { return nil }
        storage.setObject(image, forKey: key, cost: ImageThumbnail.cost(of: image))
        return image
    }
}

enum ImageThumbnail {
    static func decode(_ source: CGImageSource, index: Int, maxPixelSize: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }

    static func cost(of image: CGImage) -> Int { image.bytesPerRow * image.height }
}
