import SwiftUI
import HarborCore

struct UnifiedCatalogTable: View {
    let model: AppModel
    let rows: [UnifiedCatalogEntry]
    let tableFocus: FocusState<Bool>.Binding
    let showDetails: (CatalogRecord.ID) -> Void
    let activate: (CatalogRecord.ID) -> Void
    @Binding var selection: CatalogRecord.ID?
    @Binding var sort: [KeyPathComparator<UnifiedCatalogEntry>]
    @State private var columnCustomization = TableColumnCustomization<UnifiedCatalogEntry>()

    private enum DetailColumn: String, CaseIterable {
        case source, kind, environment
    }

    var body: some View {
        GeometryReader { geometry in
            catalog(width: geometry.size.width)
        }
    }

    private func nameColumn(compact: Bool) -> some TableColumnContent<UnifiedCatalogEntry, KeyPathComparator<UnifiedCatalogEntry>> {
        TableColumn("名称", value: \UnifiedCatalogEntry.name) { entry in
            HStack(spacing: 8) {
                switch entry.record {
                case .steam(let game):
                    LocalArtwork(path: game.coverPath ?? game.heroPath)
                        .frame(width: 32, height: 36)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: CDSRadius.md))
                case .local(let app):
                    WindowsApplicationIcon(executablePath: app.executablePath)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name).cdsType(12.5, .medium).lineLimit(1)
                    if compact {
                        Text("\(entry.sourceTitle) · \(entry.environment)")
                            .cdsType(10).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if entry.favorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                        .accessibilityLabel("已收藏")
                }
            }
            .padding(.vertical, 4)
            .help(entry.name)
        }
        .width(min: 110, ideal: 210)
    }

    private var actionColumn: some TableColumnContent<UnifiedCatalogEntry, KeyPathComparator<UnifiedCatalogEntry>> {
        TableColumn("操作", value: \UnifiedCatalogEntry.actionTitle) { entry in
            CatalogActionButton(model: model, entry: entry)
                .cdsButton(.secondary, size: .xs)
        }
        .width(96)
    }

    private var statusColumn: some TableColumnContent<UnifiedCatalogEntry, KeyPathComparator<UnifiedCatalogEntry>> {
        TableColumn("状态", value: \UnifiedCatalogEntry.statusTitle) { entry in
            CatalogStatusLabel(status: entry.status)
        }
        .width(86)
    }

    private func catalog(width: CGFloat) -> some View {
        let compact = width < 660
        let customization = Binding(get: {
            var columns = columnCustomization
            for column in DetailColumn.allCases {
                columns[visibility: column.rawValue] = compact ? .hidden : .visible
            }
            return columns
        }, set: { columnCustomization = $0 })

        return Table(rows, selection: $selection, sortOrder: $sort, columnCustomization: customization) {
            nameColumn(compact: compact)
            actionColumn
            TableColumn("来源", value: \.sourceTitle) { entry in
                Label(entry.sourceTitle, systemImage: entry.source.symbol)
                    .labelStyle(.titleAndIcon).lineLimit(1)
            }
            .width(max(88, width * 0.13))
            .customizationID(DetailColumn.source.rawValue)
            .disabledCustomizationBehavior(.visibility)
            TableColumn("类型", value: \.kindTitle)
                .width(max(40, width * 0.07))
                .customizationID(DetailColumn.kind.rawValue)
                .disabledCustomizationBehavior(.visibility)
            TableColumn("环境", value: \.environment) { entry in
                Text(entry.environment).lineLimit(1).help(entry.environment)
            }
            .width(max(72, width * 0.14))
            .customizationID(DetailColumn.environment.rawValue)
            .disabledCustomizationBehavior(.visibility)
            statusColumn
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: CatalogRecord.ID.self) { ids in
            if let entry = rows.first(where: { ids.contains($0.id) }) {
                CatalogActionButton(model: model, entry: entry)
                CatalogFocusButton(model: model, entry: entry)
                Button("显示详情", systemImage: "sidebar.trailing") { showDetails(entry.id) }
                switch entry.record {
                case .steam(let game):
                    if let path = game.installDirectory {
                        Button("显示安装目录", systemImage: "folder") { model.reveal(path) }
                    }
                case .local(let app):
                    Button("启动设置…") { model.editApplication(app) }
                    Button("显示 EXE 文件", systemImage: "folder") { model.reveal(app.executablePath) }
                }
                Divider()
                CatalogItemControls(model: model, entry: entry)
            }
        } primaryAction: { ids in
            if let id = ids.first { activate(id) }
        }
        .focused(tableFocus)
        .onKeyPress(.return, phases: [.down, .repeat]) { press in
            guard let selection else { return .ignored }
            if press.phase == .down, press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty {
                activate(selection)
            }
            // The native table otherwise forwards modified Return to primaryAction.
            return .handled
        }
        .accessibilityLabel("内容目录")
    }
}

struct CatalogItemControls: View {
    let model: AppModel
    let entry: UnifiedCatalogEntry

    var body: some View {
        Button(entry.favorite ? "取消收藏" : "加入收藏",
               systemImage: entry.favorite ? "star.slash" : "star") {
            Task { await model.toggleFavorite(entry.record) }
        }
        Menu("划分为") {
            Picker("类型", selection: Binding(get: { entry.kind }, set: { kind in
                Task { await model.setContentKind(kind, for: entry.record) }
            })) {
                Text(CatalogKind.game.title).tag(CatalogKind.game)
                Text(CatalogKind.application.title).tag(CatalogKind.application)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

struct CatalogStatusLabel: View {
    let status: CatalogStatus

    private var color: Color {
        switch status {
        case .installed, .localReady, .running: CDSColor.signal
        case .starting, .closing: CDSColor.marine
        case .conflict, .failed: CDSColor.fault
        case .incomplete, .unreadable, .noEnvironment, .uncertain: CDSColor.warning
        case .offline, .missing, .registered: CDSColor.textMuted
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(status.rawValue).lineLimit(1)
        }
        .help(status.help)
    }
}
