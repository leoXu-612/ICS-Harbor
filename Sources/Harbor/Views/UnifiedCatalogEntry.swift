import Foundation
import HarborCore

private extension CatalogRecord {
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
    case localReady = "本地就绪"
    case registered = "已登记"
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

    var help: String {
        switch self {
        case .localReady, .registered: "已登记程序入口。启动后通过进程与窗口确认运行状态。"
        default: rawValue
        }
    }

    static func resolve(_ record: CatalogRecord, action: CatalogQuickAction, hasLiveProcess: Bool, ambiguous: Bool, lastFailed: Bool,
                        hasEnvironment: Bool, hasConflict: Bool, localReadable: Bool?) -> Self {
        switch action {
        case .starting: return .starting
        case .close: return .running
        case .closing: return .closing
        case .unavailable, .launch: break
        }
        if ambiguous { return .uncertain }
        guard hasEnvironment else { return .noEnvironment }
        if hasLiveProcess { return .running }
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
            if localReadable == false { return .unreadable }
            if lastFailed { return .failed }
            return action == .launch && localReadable == true ? .localReady : .registered
        }
    }
}

enum CatalogPrimaryAction: Equatable {
    case launch
    case focus(CatalogLiveProcess)
    case inspect
}

struct UnifiedCatalogEntry: Identifiable {
    static let nameSort = [KeyPathComparator(\UnifiedCatalogEntry.name, comparator: .localizedStandard)]
    static let recentSort = [KeyPathComparator(\UnifiedCatalogEntry.lastLaunchedAt, order: .reverse)] + nameSort

    let record: CatalogRecord
    let kind: CatalogKind
    let environment: String
    let status: CatalogStatus
    let action: CatalogQuickAction
    let favorite: Bool
    let lastLaunchedAt: Date?
    private let closeTarget: CatalogLiveProcess?

    var id: CatalogRecord.ID { record.id }
    var name: String { record.name }
    var source: CatalogSource {
        switch record {
        case .steam: .steam
        case .local: .local
        }
    }
    var sourceTitle: String { source.title }
    var kindTitle: String { kind.title }
    var statusTitle: String { status.rawValue }

    func primaryAction(launchEnabled: Bool) -> CatalogPrimaryAction {
        guard launchEnabled else { return .inspect }
        if status == .running {
            if let closeTarget, closeTarget.hasWindow { return .focus(closeTarget) }
            return .inspect
        }
        return action == .launch ? .launch : .inspect
    }

    var inspectorNote: String? {
        switch action {
        case .unavailable(let reason): return reason
        case .starting: return "已请求启动，请稍候。"
        case .closing: return "已请求关闭，请留意程序的保存提示。"
        case .close where closeTarget?.hasWindow != true: return "检测到运行进程，暂未发现可前置的窗口。"
        case .launch where status == .localReady: return status.help
        case .close, .launch: return nil
        }
    }

    var actionTitle: String {
        if case .unavailable = action {
            switch status {
            case .offline, .incomplete, .missing, .unreadable, .noEnvironment, .conflict: return "启动"
            default: break
            }
        }
        return action.title
    }

    @MainActor init(record: CatalogRecord, model: AppModel, fileReadability: [String: Bool]) {
        self.record = record
        kind = model.contentKind(for: record)
        let key = record.id.catalogKey
        favorite = model.state.favorites.contains(key)
        lastLaunchedAt = model.state.lastLaunchedAt?[key]
        let container = model.container(record.containerID)
        environment = container?.name ?? "环境不可用"
        let conflict: Bool
        let localReadable: Bool?
        switch record {
        case .steam:
            conflict = container.map(model.hasLibraryConflict) ?? false
            localReadable = nil
        case .local(let app):
            conflict = false
            localReadable = fileReadability[app.executablePath]
        }
        let current = model.quickAction(for: record)
        if case .local = record, current == .launch, localReadable != true {
            action = .unavailable(localReadable == nil
                                  ? "正在检查 EXE 是否可读，请稍候。"
                                  : "EXE 不可读，请连接原磁盘或在“启动设置”中重新选择文件。")
        } else {
            action = current
        }
        let live = model.catalogSnapshotReady ? model.liveCatalogProcesses[key] : nil
        closeTarget = live?.count == 1 ? live?.first : nil
        let ambiguous = live.map { $0.count != 1 } == true
        status = .resolve(record, action: action, hasLiveProcess: closeTarget != nil, ambiguous: ambiguous,
                          lastFailed: record.latestProgress(in: model)?.outcome == .failed,
                          hasEnvironment: container != nil, hasConflict: conflict, localReadable: localReadable)
    }

    @MainActor func launchIfCurrent(in model: AppModel) -> Bool {
        guard action == .launch, model.quickAction(for: record) == .launch,
              model.stillRegistered(record) else { return false }
        model.performQuickAction(record)
        return true
    }

    @MainActor func perform(in model: AppModel) {
        // A menu can remain open across a poll. Never turn its displayed
        // Launch into Close (or repeat Close as Launch after the target exits).
        if action == .launch {
            _ = launchIfCurrent(in: model)
        } else if action == .close, let closeTarget {
            model.closeCatalogRecord(record, expected: closeTarget)
        }
    }

    @MainActor func focusableProgress(in model: AppModel) -> UUID? {
        guard model.catalogSnapshotReady, let live = model.liveCatalogProcesses[record.id.catalogKey],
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
