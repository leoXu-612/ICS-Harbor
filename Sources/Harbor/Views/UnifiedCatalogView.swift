import SwiftUI
import HarborCore

struct UnifiedCatalogView: View {
    let model: AppModel
    let source: CatalogSource?
    @State private var filter = UnifiedCatalogFilter()
    @State private var sort = [KeyPathComparator(\UnifiedCatalogEntry.name, comparator: .localizedStandard)]
    @State private var unreadablePaths: Set<String> = []
    @State private var showTraffic = false
    @State private var projection = CatalogProjection()
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let catalog = projection.snapshot(model: model, source: source, unreadablePaths: unreadablePaths,
                                          filter: filter, sort: sort)
        let fileCheck = self.fileCheck
        let selectedID = model.selectedCatalogID
        let selected = selectedID.flatMap { catalog[$0] }
        let selectionState = SelectionState(id: selectedID, isVisible: selected != nil, isKeyWindow: activeState == .key)
        GeometryReader { geometry in
            let width = geometry.size.width
            let sideBySide = width >= 710
            let covered = !sideBySide && selected != nil
            let inspectorWidth = sideBySide ? min(360, max(296, width * 0.33)) : width
            ZStack(alignment: .trailing) {
                // Keep the table and its AppKit scroll view mounted under the narrow inspector.
                catalogPane(catalog)
                    .frame(width: sideBySide && selected != nil ? width - inspectorWidth - 1 : width)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .opacity(covered ? 0 : 1)
                    .disabled(covered)
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)

                if let selected {
                    HStack(spacing: 0) {
                        if sideBySide { Divider().frame(width: 1) }
                        inspector(selected)
                            .frame(width: inspectorWidth)
                    }
                }
            }
        }
        .focusedSceneValue(\.selectedCatalogEntry, selected)
        .background(CDSColor.surface1)
        .sheet(isPresented: $showTraffic) { CatalogTrafficSheet(model: model, application: nil) }
        .onChange(of: selectionState, initial: true) { _, current in
            // Other windows can have different filters on this shared AppModel.
            guard current.isKeyWindow, !current.isVisible, let id = current.id,
                  model.selectedCatalogID == id else { return }
            model.selectedCatalogID = nil
        }
        .task(id: fileCheck) {
            let paths = fileCheck.paths
            guard !paths.isEmpty else {
                unreadablePaths = []
                return
            }
            // A removable disk can stall a read; don't stat all EXEs on each keystroke.
            let unreadable = await Task.detached(priority: .utility) {
                Set(paths.filter { !FileManager.default.isReadableFile(atPath: $0) })
            }.value
            if !Task.isCancelled { unreadablePaths = unreadable }
        }
    }

    private func catalogPane(_ catalog: CatalogProjection.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CatalogHeader(model: model, source: source, filter: $filter, showTraffic: { showTraffic = true })
            Divider()
            ZStack {
                UnifiedCatalogTable(model: model, rows: catalog.rows,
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
        let paths: [String]
        let refreshed: Date?
    }
    private var fileCheck: FileCheck {
        let paths = source == nil || source == .local ? model.applications.map(\.executablePath) : []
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
                Button { model.selectedCatalogID = nil } label: {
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
