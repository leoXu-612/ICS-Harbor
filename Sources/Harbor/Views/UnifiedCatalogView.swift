import SwiftUI
import HarborCore

enum CatalogInspectorPresentation: Equatable {
    case automatic
    case shown(CatalogRecord.ID, note: String? = nil)
    case dismissed(CatalogRecord.ID)

    func isVisible(for selection: CatalogRecord.ID?, sideBySide: Bool) -> Bool {
        guard let selection else { return false }
        switch self {
        case .automatic: return sideBySide
        case .shown(let id, _): return id == selection || sideBySide
        case .dismissed(let id): return id != selection && sideBySide
        }
    }

    func note(for selection: CatalogRecord.ID) -> String? {
        if case .shown(let id, let note) = self, id == selection { return note }
        return nil
    }

    func afterSelecting(_ selection: CatalogRecord.ID?) -> Self {
        switch self {
        case .shown(let id, _), .dismissed(let id): return id == selection ? self : .automatic
        case .automatic: return self
        }
    }
}

struct UnifiedCatalogView: View {
    let model: AppModel
    let source: CatalogSource?
    @State private var filter = UnifiedCatalogFilter()
    @State private var sort = UnifiedCatalogEntry.nameSort
    @State private var inspectorPresentation = CatalogInspectorPresentation.automatic
    @State private var focusAttempt: (id: CatalogRecord.ID, task: Task<Void, Never>)?
    @FocusState private var tableFocused: Bool
    @AppStorage("catalogPrimaryLaunch") private var primaryLaunch = true
    @State private var fileReadability: [String: Bool] = [:]
    @State private var showTraffic = false
    @State private var projection = CatalogProjection()
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let catalog = projection.snapshot(model: model, source: source, fileReadability: fileReadability,
                                          filter: filter, sort: sort)
        let fileCheck = self.fileCheck
        let selectedID = model.selectedCatalogID
        let selected = selectedID.flatMap { catalog[$0] }
        let selectionState = SelectionState(id: selectedID, isVisible: selected != nil, isKeyWindow: activeState == .key)
        GeometryReader { geometry in
            let width = geometry.size.width
            let sideBySide = width >= 710
            let inspected = inspectorPresentation.isVisible(for: selected?.id, sideBySide: sideBySide) ? selected : nil
            let covered = !sideBySide && inspected != nil
            let inspectorWidth = sideBySide ? min(360, max(296, width * 0.33)) : width
            ZStack(alignment: .trailing) {
                // Keep the table and its AppKit scroll view mounted under the narrow inspector.
                catalogPane(catalog, selected: selected?.id)
                    .frame(width: sideBySide && inspected != nil ? width - inspectorWidth - 1 : width)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .opacity(covered ? 0 : 1)
                    .disabled(covered)
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)

                if let inspected {
                    HStack(spacing: 0) {
                        if sideBySide { Divider().frame(width: 1) }
                        inspector(inspected)
                            .frame(width: inspectorWidth)
                    }
                }
            }
        }
        .focusedSceneValue(\.selectedCatalogEntry, selected)
        .background(CDSColor.surface1)
        .sheet(isPresented: $showTraffic) { CatalogTrafficSheet(model: model, application: nil) }
        .onChange(of: selectedID) { _, id in
            inspectorPresentation = inspectorPresentation.afterSelecting(id)
            if focusAttempt?.id != id { focusAttempt?.task.cancel() }
        }
        .onDisappear { focusAttempt?.task.cancel() }
        .onChange(of: selectionState, initial: true) { _, current in
            // Other windows can have different filters on this shared AppModel.
            guard current.isKeyWindow, !current.isVisible, let id = current.id,
                  model.selectedCatalogID == id else { return }
            model.selectedCatalogID = nil
        }
        .task(id: fileCheck) {
            let paths = fileCheck.paths
            guard !paths.isEmpty else {
                fileReadability = [:]
                return
            }
            // A removable disk can stall a read; don't stat all EXEs on each keystroke.
            let checked = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: paths.map { ($0, FileManager.default.isReadableFile(atPath: $0)) })
            }.value
            if !Task.isCancelled { fileReadability = checked }
        }
    }

    private func showInspector(_ id: CatalogRecord.ID, note: String? = nil) {
        model.selectedCatalogID = id
        inspectorPresentation = .shown(id, note: note)
    }

    private func activate(_ id: CatalogRecord.ID, from catalog: CatalogProjection.Snapshot) {
        guard let entry = catalog[id] else { return }
        focusAttempt?.task.cancel()
        model.selectedCatalogID = id
        switch entry.primaryAction(launchEnabled: primaryLaunch) {
        case .launch:
            if !entry.launchIfCurrent(in: model) { showInspector(id) }
        case .focus(let process):
            let section = model.section
            focusAttempt = (id, Task {
                let focused = await model.focusCatalogRecord(entry.record, expected: process)
                guard !focused, !Task.isCancelled, model.section == section, model.selectedCatalogID == id else { return }
                showInspector(id, note: "未能确认可前置的窗口。窗口可能已关闭或归属已改变。")
            })
        case .inspect:
            showInspector(id)
        }
    }

    private var recentFirst: Binding<Bool> {
        Binding(get: { sort == UnifiedCatalogEntry.recentSort }, set: {
            sort = $0 ? UnifiedCatalogEntry.recentSort : UnifiedCatalogEntry.nameSort
        })
    }

    private func catalogPane(_ catalog: CatalogProjection.Snapshot, selected: CatalogRecord.ID?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CatalogHeader(model: model, source: source, filter: $filter, recentFirst: recentFirst,
                          showDetails: selected.map { id in { showInspector(id) } },
                          showTraffic: { showTraffic = true })
            Divider()
            ZStack {
                UnifiedCatalogTable(model: model, rows: catalog.rows, tableFocus: $tableFocused,
                                    showDetails: { showInspector($0) }, activate: { activate($0, from: catalog) },
                                    selection: Binding(get: { model.selectedCatalogID.flatMap { catalog[$0]?.id } },
                                                       set: { model.selectedCatalogID = $0 }),
                                    sort: $sort)
                    .opacity(catalog.rows.isEmpty ? 0 : 1)
                    .accessibilityHidden(catalog.rows.isEmpty)
                if catalog.rows.isEmpty {
                    CatalogEmptyView(model: model, source: source, hasEntries: catalog.total != 0,
                                     clear: { filter = UnifiedCatalogFilter() })
                }
            }
            Divider()
            CatalogFooter(model: model, source: source, visible: catalog.rows.count, total: catalog.total)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct FileCheck: Equatable {
        let paths: Set<String>
        let refreshed: Date?
    }
    private var fileCheck: FileCheck {
        // Multiple catalog IDs can share one EXE; check the path only once.
        let paths = source == nil || source == .local ? Set(model.applications.lazy.map(\.executablePath)) : []
        return FileCheck(paths: paths, refreshed: paths.isEmpty ? nil : model.lastRefreshedAt)
    }

    private struct SelectionState: Equatable {
        let id: CatalogRecord.ID?
        let isVisible: Bool
        let isKeyWindow: Bool
    }

    private func inspector(_ entry: UnifiedCatalogEntry) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label(entry.sourceTitle, systemImage: entry.source.symbol)
                Text("·")
                Text(entry.kindTitle)
                Spacer(minLength: 4)
                Menu {
                    CatalogItemControls(model: model, entry: entry)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("收藏与分类")
                .help("收藏与分类")
                Button {
                    inspectorPresentation = .dismissed(entry.id)
                    tableFocused = true
                } label: {
                    Image(systemName: "sidebar.trailing")
                }
                .buttonStyle(.borderless)
                .help("关闭详情")
                .accessibilityLabel("关闭详情")
            }
            .cdsType(12, .medium)
            .foregroundStyle(CDSColor.textSecondary)
            .padding(.horizontal, CDSSpacing.base)
            .frame(height: 40)
            Divider()
            if let note = entry.inspectorNote ?? inspectorPresentation.note(for: entry.id) {
                Text(note)
                    .cdsType(10.5)
                    .foregroundStyle(CDSColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CDSSpacing.base)
                    .padding(.top, CDSSpacing.tight)
            }
            switch entry.record {
            case .steam(let game):
                GameInspector(model: model, game: game, entry: entry)
            case .local(let app):
                CatalogApplicationInspector(model: model, app: app, entry: entry)
            }
        }
        .id(entry.id)
        .background(CDSColor.surface0)
    }
}

private struct CatalogFooter: View {
    let model: AppModel
    let source: CatalogSource?
    let visible: Int
    let total: Int
    @State private var showWarnings = false

    var body: some View {
        HStack(spacing: 8) {
            Text(visible == total ? "\(total) 项" : "显示 \(visible) / \(total) 项")
            if source == nil || source == .steam {
                if !model.conflictingLibraries.isEmpty {
                    Button("游戏库冲突") { model.navigate(.containers) }
                        .foregroundStyle(CDSColor.fault)
                }
                let offlineCount = model.offlineCount
                if offlineCount > 0 {
                    Button("\(offlineCount) 项磁盘离线") { model.navigate(.containers) }
                }
                if !model.warnings.isEmpty {
                    Button("扫描提示") { showWarnings.toggle() }
                        .popover(isPresented: $showWarnings) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(model.warnings.indices, id: \.self) { Text(model.warnings[$0]) }
                                    Button("查看运行环境") { showWarnings = false; model.navigate(.containers) }
                                }
                                .padding()
                            }
                            .frame(width: 320, height: 180)
                            .background { FluoriteBackdrop(tone: CDSColor.surfacePopover) }
                        }
                }
            }
            Spacer(minLength: 4)
            if model.isRefreshing {
                ProgressView().controlSize(.mini)
                Text("正在刷新…")
            } else if let date = model.lastRefreshedAt {
                Text("刷新于 \(date.formatted(date: .omitted, time: .shortened))")
            }
        }
        .buttonStyle(.borderless)
        .cdsType(10.5)
        .foregroundStyle(CDSColor.textSecondary)
        .padding(.horizontal, CDSSpacing.base)
        .frame(height: 28)
    }
}
