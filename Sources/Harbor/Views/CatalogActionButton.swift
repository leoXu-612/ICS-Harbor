import SwiftUI

struct CatalogActionButton: View {
    let model: AppModel
    let entry: UnifiedCatalogEntry

    var body: some View {
        Button(entry.actionTitle, systemImage: symbol) { entry.perform(in: model) }
            .labelStyle(.titleAndIcon)
            .disabled(!entry.action.enabled)
            .help(hint)
            .accessibilityLabel("\(entry.actionTitle)：\(entry.name)")
            .accessibilityHint(hint)
    }

    private var symbol: String {
        switch entry.action {
        case .launch: "play.fill"
        case .close: "stop"
        case .starting, .closing: "hourglass"
        case .unavailable: "minus.circle"
        }
    }

    private var hint: String {
        switch entry.action {
        case .launch: "启动“\(entry.name)”"
        case .close: "请求“\(entry.name)”正常退出。"
        case .starting: "已请求启动，请稍候。"
        case .closing: "已请求关闭，请留意程序的保存提示。"
        case .unavailable(let reason): reason
        }
    }
}

struct CatalogFocusButton: View {
    let model: AppModel
    let entry: UnifiedCatalogEntry

    var body: some View {
        if let id = entry.focusableProgress(in: model) {
            Button("显示窗口", systemImage: "macwindow") {
                guard entry.focusableProgress(in: model) == id else { return }
                model.focusLaunch(id)
            }
        }
    }
}

private struct SelectedCatalogEntryKey: FocusedValueKey {
    typealias Value = UnifiedCatalogEntry
}

extension FocusedValues {
    var selectedCatalogEntry: UnifiedCatalogEntry? {
        get { self[SelectedCatalogEntryKey.self] }
        set { self[SelectedCatalogEntryKey.self] = newValue }
    }
}
