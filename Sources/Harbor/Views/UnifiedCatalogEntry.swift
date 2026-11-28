import Foundation
import HarborCore

/// The launch record is independent of the user-assigned display kind.
enum CatalogRecord {
    case steam(GameRecord)
    case local(WindowsApplication)

    enum ID: Hashable {
        case steam(String), local(UUID)
    }

    var id: ID {
        switch self {
        case .steam(let game): .steam(game.id)
        case .local(let app): .local(app.id)
        }
    }

    var source: CatalogSource {
        switch self {
        case .steam: .steam
        case .local: .local
        }
    }

    var containerID: UUID {
        switch self {
        case .steam(let game): game.containerID
        case .local(let app): app.containerID
        }
    }

    var name: String {
        switch self {
        case .steam(let game): game.name
        case .local(let app): app.name
        }
    }

    @MainActor func latestProgress(in model: AppModel) -> LaunchProgress? {
        switch self {
        case .steam(let game): model.progress(for: game)
        case .local(let app): model.applicationProgress(app)
        }
    }

    var searchIdentifier: String {
        switch self {
        case .steam(let game): game.appID
        case .local(let app): URL(fileURLWithPath: app.executablePath).lastPathComponent
        }
    }
}

enum CatalogStatus: String, CaseIterable {
    case installed = "已安装"
    case unverified = "未验证"
    case starting = "正在启动"
    case running = "运行中"
    case closing = "正在关闭"
    case uncertain = "进程待确认"
    case failed = "上次启动失败"
    case offline = "磁盘离线"
    case incomplete = "安装未完成"
    case missing = "文件待确认"
    case unreadable = "EXE 不可读"
    case noEnvironment = "环境不可用"
    case conflict = "游戏库冲突"

    static func resolve(_ record: CatalogRecord, action: CatalogQuickAction, ambiguous: Bool, lastFailed: Bool,
                        hasEnvironment: Bool, hasConflict: Bool, unreadable: Bool) -> Self {
        switch action {
        case .starting: return .starting
        case .close: return .running
        case .closing: return .closing
        case .unavailable, .launch: break
        }
        if ambiguous { return .uncertain }
        guard hasEnvironment else { return .noEnvironment }
        switch record {
        case .steam(let game):
            switch game.availability {
            case .offline: return .offline
            case .incomplete: return .incomplete
            case .missing: return .missing
            case .ready:
                if hasConflict { return .conflict }
                return lastFailed ? .failed : .installed
            }
        case .local:
            if unreadable { return .unreadable }
            return lastFailed ? .failed : .unverified
        }
    }
}

struct UnifiedCatalogEntry: Identifiable {
    let record: CatalogRecord
    let kind: CatalogKind
    let environment: String
    let status: CatalogStatus
    let action: CatalogQuickAction
    let favorite: Bool
    private let closeTarget: CatalogLiveProcess?

    var id: CatalogRecord.ID { record.id }
    var name: String { record.name }
    var sourceTitle: String { record.source.title }
    var kindTitle: String { kind.title }
    var statusTitle: String { status.rawValue }

    var actionTitle: String {
        if case .unavailable = action {
            switch status {
            case .offline, .incomplete, .missing, .unreadable, .noEnvironment, .conflict: return "启动"
            default: break
            }
        }
        return action.title
    }

    @MainActor init(record: CatalogRecord, model: AppModel, unreadablePaths: Set<String>) {
        self.record = record
        let container = model.container(record.containerID)
        environment = container?.name ?? "环境不可用"
        let conflict: Bool
        let unreadable: Bool
        switch record {
        case .steam(let game):
            kind = model.contentKind(for: game)
            favorite = model.state.favorites.contains(game.id)
            conflict = container.map(model.hasLibraryConflict) ?? false
            unreadable = false
        case .local(let app):
            kind = model.contentKind(for: app)
            favorite = model.state.favorites.contains(app.catalogKey)
            conflict = false
            unreadable = unreadablePaths.contains(app.executablePath)
        }
        let current = model.quickAction(for: record)
        // File readability is checked off the main thread by the catalog. It
        // can block a new launch, but must never block closing a live target.
        if case .launch = current, unreadable {
            action = .unavailable("EXE 不可读，请连接磁盘或重新选择文件。")
        } else {
            action = current
        }
        let live = model.liveCatalogProcesses[record.actionKey]
        closeTarget = live?.count == 1 ? live?.first : nil
        let ambiguous = model.catalogSnapshotReady && live.map { $0.count != 1 } == true
        status = .resolve(record, action: action, ambiguous: ambiguous,
                          lastFailed: record.latestProgress(in: model)?.outcome == .failed,
                          hasEnvironment: container != nil, hasConflict: conflict, unreadable: unreadable)
    }

    @MainActor func perform(in model: AppModel) {
        // A menu can remain open across a poll. Never turn its displayed
        // Launch into Close (or repeat Close as Launch after the target exits).
        switch (action, model.quickAction(for: record)) {
        case (.launch, .launch):
            model.performQuickAction(record)
        case (.close, .close):
            guard let closeTarget, let current = model.liveCatalogProcesses[record.actionKey]?.first,
                  closeTarget.hostPID == current.hostPID, closeTarget.startedAt == current.startedAt else { return }
            model.performQuickAction(record)
        default: break
        }
    }

    @MainActor func focusableProgress(in model: AppModel) -> UUID? {
        guard model.catalogSnapshotReady, let live = model.liveCatalogProcesses[record.actionKey],
              live.count == 1, let progress = record.latestProgress(in: model),
              progress.targetPID == live[0].hostPID else { return nil }
        return progress.id
    }
}

struct UnifiedCatalogFilter: Equatable {
    var query = ""
    var kind: CatalogKind?
    var environmentID: UUID?
    var status: CatalogStatus?
    var favoritesOnly = false

    func includes(_ entry: UnifiedCatalogEntry) -> Bool {
        guard kind == nil || kind == entry.kind,
              environmentID == nil || environmentID == entry.record.containerID,
              status == nil || status == entry.status,
              !favoritesOnly || entry.favorite else { return false }
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields = [entry.name, entry.sourceTitle, entry.kindTitle, entry.environment,
                      entry.statusTitle, entry.record.searchIdentifier]
        return words.allSatisfy { word in fields.contains { $0.localizedStandardContains(String(word)) } }
    }
}
