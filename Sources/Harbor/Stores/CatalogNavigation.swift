import SwiftUI
import HarborCore

enum CatalogSource: CaseIterable, Hashable {
    case steam, local, epic, gog
    var title: String { switch self {
    case .steam: "Steam"
    case .local: "本地导入"
    case .epic: "Epic Games"
    case .gog: "GOG"
    }}
    var symbol: String { switch self {
    case .steam: "circle.hexagongrid.fill"
    case .local: "tray.and.arrow.down"
    case .epic: "shield.lefthalf.filled"
    case .gog: "square.grid.3x3.square"
    }}
    var isAvailable: Bool { self == .steam || self == .local }
}

enum AppSection: Hashable, Identifiable {
    case library, containers, presets, activity, guide
    case source(CatalogSource)

    var id: Self { self }
    var catalogSource: CatalogSource? {
        if case .source(let source) = self { return source }
        return nil
    }
    var title: String {
        switch self {
        case .source(let source): return source.title
        case .library: return "全部内容"
        case .containers: return "运行环境"
        case .presets: return "参数说明"
        case .activity: return "任务与诊断"
        case .guide: return "使用指南"
        }
    }
    var symbol: String {
        switch self {
        case .source(let source): return source.symbol
        case .library: return "square.grid.2x2"
        case .containers: return "square.3.layers.3d"
        case .activity: return "waveform.path.ecg"
        case .guide: return "book"
        case .presets: return "slider.horizontal.3"
        }
    }
}

extension AppModel {
    func navigate(_ target: AppSection, selecting selection: CatalogRecord.ID? = nil) {
        sourceSettingsVisible = target.catalogSource?.isAvailable == false
        section = target
        selectedCatalogID = selection
    }
    func openSourceSettings(_ source: CatalogSource) {
        navigate(.source(source))
        sourceSettingsVisible = true
    }

    func contentKind(for game: GameRecord) -> CatalogKind { state.kind(for: game.id, default: .game) }
    func contentKind(for app: WindowsApplication) -> CatalogKind { state.kind(for: app.catalogKey, default: .application) }
    func setContentKind(_ kind: CatalogKind, for game: GameRecord) { classify(kind, key: game.id, fallback: .game) }
    func setContentKind(_ kind: CatalogKind, for app: WindowsApplication) { classify(kind, key: app.catalogKey, fallback: .application) }
    private func classify(_ kind: CatalogKind, key: String, fallback: CatalogKind) {
        editIndex { $0.classify(key, as: kind, default: fallback) }
    }
    func toggleFavorite(_ game: GameRecord) { toggleFavorite(key: game.id) }
    func toggleFavorite(_ app: WindowsApplication) { toggleFavorite(key: app.catalogKey) }
    private func toggleFavorite(key: String) {
        editIndex { candidate in
            if !candidate.favorites.insert(key).inserted { candidate.favorites.remove(key) }
        }
    }
}
