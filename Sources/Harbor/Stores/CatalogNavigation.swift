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

    func contentKind(for record: CatalogRecord) -> CatalogKind {
        state.kind(for: record.id.catalogKey, default: record.defaultKind)
    }
    func setContentKind(_ kind: CatalogKind, for record: CatalogRecord) async {
        await editIndex { candidate in
            guard record.id.exists(in: candidate) else { throw HarborError.unavailable("目录条目已移除。") }
            candidate.classify(record.id.catalogKey, as: kind, default: record.defaultKind)
        }
    }
    func toggleFavorite(_ record: CatalogRecord) async {
        let key = record.id.catalogKey
        await editIndex { candidate in
            guard record.id.exists(in: candidate) else { throw HarborError.unavailable("目录条目已移除。") }
            if !candidate.favorites.insert(key).inserted { candidate.favorites.remove(key) }
        }
    }
}

extension CatalogRecord.ID {
    func exists(in state: AppState) -> Bool {
        switch self {
        case .local(let id):
            return state.applications?.contains(where: { $0.id == id }) == true
        case .steam(let key):
            guard let first = key.split(separator: ":", maxSplits: 1).first,
                  let id = UUID(uuidString: String(first)) else { return false }
            return state.containers.contains { $0.id == id }
        }
    }
}
