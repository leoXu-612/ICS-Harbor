import SwiftUI
import AppKit

@main struct HarborApp: App {
    @NSApplicationDelegateAdaptor(HarborDelegate.self) private var delegate
    @State private var model = AppModel()
    @AppStorage("appearance") private var appearance = "system"
    private var colorScheme: ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }
    @FocusedValue(\.selectedCatalogEntry) private var catalogEntry

    var body: some Scene {
        HarborMainWindow {
            ContentView(model: model)
                .preferredColorScheme(colorScheme)
                .onAppear { delegate.model = model }
        }
        .commands {
            CommandGroup(replacing: .newItem) { Button("创建运行环境…") { model.presentCreate() }.keyboardShortcut("n") }
            CommandMenu("资料库") {
                Button("全部内容") { model.navigate(.library) }.keyboardShortcut("1")
                Button("安装 EXE / MSI…") { model.openSourceSettings(.local); model.guideApplicationSetup() }
                Button("导入已安装程序…") { model.addApplication() }
                    .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(model.state.containers.isEmpty)
                Divider()
                if let entry = catalogEntry {
                    if case .launch = entry.action {
                        CatalogActionButton(model: model, entry: entry)
                            .keyboardShortcut(.return, modifiers: .command)
                    } else {
                        // Close is explicit. Repeating the launch shortcut must never quit the target.
                        CatalogActionButton(model: model, entry: entry)
                    }
                    CatalogFocusButton(model: model, entry: entry)
                } else {
                    Button("启动所选条目") {}.disabled(true)
                }
                Button("刷新资料库") { Task { await model.refresh() } }.keyboardShortcut("r")
                Button("关联现有容器…") { model.linkContainer() }.keyboardShortcut("o")
                Divider()
                Button("导出脱敏诊断…") { model.exportDiagnostics() }
            }
            HarborHelpCommands(model: model)
        }
        Settings { SettingsView(model: model, appearance: $appearance).preferredColorScheme(colorScheme) }
    }
}

struct HarborMainWindow<Content: View>: Scene {
    @ViewBuilder let content: () -> Content

    var body: some Scene {
        WindowGroup("Harbor", id: "main", content: content)
            .defaultSize(width: 1200, height: 800)
            .windowResizability(.contentMinSize)
    }
}

struct HarborHelpCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Harbor 使用指南") { model.section = .guide }
                .keyboardShortcut("?", modifiers: .command)
        }
    }
}

@MainActor final class HarborDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ notification: Notification) {
        model?.steamLibraryPrewarm.stop()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model?.isWorking == true else { return .terminateNow }
        return Panels.confirm(title: "组件任务还在进行", message: "退出可能中断下载或初始化。部分文件会保留，下次可重试。正在运行的游戏不会被强制退出。", action: "仍然退出") ? .terminateNow : .terminateCancel
    }
}
