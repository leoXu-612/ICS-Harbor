import SwiftUI

struct LocalArtwork: View {
    var path: String?
    var symbol: String = "gamecontroller"
    var maxPixelSize: Int = 96

    private struct Request: Equatable {
        let path: String
        let maxPixelSize: Int
    }

    @State private var loaded: (request: Request, image: CGImage)?

    var body: some View {
        let request = path.map { Request(path: $0, maxPixelSize: maxPixelSize) }
        Group {
            if let loaded, loaded.request == request {
                Image(decorative: loaded.image, scale: 1).resizable().scaledToFill()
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
        .task(id: request, priority: .utility) {
            guard !Task.isCancelled else { return }
            loaded = nil
            guard let request,
                  let image = await ArtworkCache.shared.image(path: request.path, maxPixelSize: request.maxPixelSize),
                  !Task.isCancelled else { return }
            loaded = (request, image)
        }
    }
}
