import SwiftUI
import AppKit

struct LocalArtwork: View {
    var path: String?
    var symbol: String = "gamecontroller"

    var body: some View {
        if let path, let image = ArtworkCache.image(path) {
            Image(nsImage: image).resizable().scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [CDSColor.selectedRow, CDSColor.surface3, CDSColor.surface2],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: symbol)
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(CDSColor.marine)
            }
        }
    }
}

@MainActor private enum ArtworkCache {
    static let storage = NSCache<NSString, NSImage>()
    static func image(_ path: String) -> NSImage? {
        storage.countLimit = 80
        storage.totalCostLimit = 64 * 1024 * 1024
        if let cached = storage.object(forKey: path as NSString) { return cached }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        storage.setObject(image, forKey: path as NSString)
        return image
    }
}
