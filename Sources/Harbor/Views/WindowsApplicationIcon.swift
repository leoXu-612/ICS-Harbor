import SwiftUI

struct WindowsApplicationIcon: View {
    let executablePath: String
    @State private var loaded: (path: String, image: CGImage)?

    var body: some View {
        Group {
            if let loaded, loaded.path == executablePath {
                Image(decorative: loaded.image, scale: 1).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "macwindow").resizable().scaledToFit().padding(5).foregroundStyle(CDSColor.marine)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
        .task(id: executablePath, priority: .utility) {
            guard !Task.isCancelled else { return }
            loaded = nil
            guard let image = await WindowsIconCache.shared.image(executablePath: executablePath),
                  !Task.isCancelled else { return }
            loaded = (executablePath, image)
        }
    }
}
