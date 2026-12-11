import Foundation

extension AppState {
    package mutating func removeApplication(_ app: WindowsApplication) {
        applications?.removeAll { $0.id == app.id }
        removeCatalogMetadata { $0 == app.catalogKey }
    }

    package mutating func removeContainer(_ id: UUID) {
        containers.removeAll { $0.id == id }
        let localKeys = Set((applications ?? []).filter { $0.containerID == id }.map(\.catalogKey))
        applications?.removeAll { $0.containerID == id }

        let prefix = id.uuidString + ":"
        presets = presets.filter { !$0.key.hasPrefix(prefix) }
        previousPresets = previousPresets.filter { !$0.key.hasPrefix(prefix) }
        removeCatalogMetadata { $0.hasPrefix(prefix) || localKeys.contains($0) }
        bindings.removeAll { $0.containerID == id }
    }

    private mutating func removeCatalogMetadata(where matches: (String) -> Bool) {
        lastLaunchedAt = lastLaunchedAt?.filter { !matches($0.key) }
        favorites = favorites.filter { !matches($0) }
        contentKinds = contentKinds?.filter { !matches($0.key) }
    }
}
