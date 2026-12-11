import Foundation

/// A catalog entry's launch record and identity remain stable when its classification changes.
package enum CatalogRecord {
    case steam(GameRecord)
    case local(WindowsApplication)

    package enum ID: Hashable {
        case steam(String)
        case local(UUID)

        /// Shared key for persisted catalog metadata and live process attribution.
        package var catalogKey: String {
            switch self {
            case .steam(let id): id
            case .local(let id): "local:" + id.uuidString
            }
        }
    }

    package var id: ID {
        switch self {
        case .steam(let game): .steam(game.id)
        case .local(let app): .local(app.id)
        }
    }

    package var containerID: UUID {
        switch self {
        case .steam(let game): game.containerID
        case .local(let app): app.containerID
        }
    }

    package var name: String {
        switch self {
        case .steam(let game): game.name
        case .local(let app): app.name
        }
    }

    package var defaultKind: CatalogKind {
        switch self {
        case .steam: .game
        case .local: .application
        }
    }
}

extension LaunchProgress {
    package var catalogID: CatalogRecord.ID? {
        if let applicationID { return .local(applicationID) }
        if let appID { return .steam(containerID.uuidString + ":" + appID) }
        return nil
    }
}
