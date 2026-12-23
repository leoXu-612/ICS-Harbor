import AppKit
import UniformTypeIdentifiers

@MainActor enum Panels {
    static func chooseUnbeatableCompatibility() -> Bool? {
        let alert = NSAlert()
        alert.messageText = "为 UNBEATABLE 启用存档兼容模式？"
        alert.informativeText = """
        如果游戏卡在加载画面，兼容模式会改用 WS11 和 DXMT，并指定 Direct3D 11。首次需要下载约 160 MiB 的 Sikarugir 引擎。

        请先正常退出此环境中的 Steam 和其他程序。整个 Wine 会话使用同一引擎。下次从 Harbor 冷启动其他游戏、应用或 Steam 时会切回原引擎。游戏文件和存档保持原位。

        选择会保存在此游戏的「启动选项」中，可随时更改。
        """
        alert.addButton(withTitle: "启用并启动")
        alert.addButton(withTitle: "按原设置启动")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    static func chooseWindowsFile(installer: Bool, directory: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.title = installer ? "选择 Windows 安装包" : "选择已安装或便携版 EXE"
        panel.message = installer ? "仅运行你信任的来源。许可和登录需要本人处理。" : "选择程序本身，不要选择安装器。只保存启动入口，文件保留原位。"
        panel.allowedContentTypes = (installer ? ["exe", "msi"] : ["exe"]).compactMap { UTType(filenameExtension: $0) }
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true; panel.directoryURL = directory
        return panel.runModal() == .OK ? panel.url : nil
    }
    static func chooseDirectory(_ initial: URL?) -> URL? {
        let panel = NSOpenPanel(); panel.title = "选择工作目录"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true; panel.directoryURL = initial
        return panel.runModal() == .OK ? panel.url : nil
    }
    static func chooseWrapper() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "关联现有 Wine 容器"
        panel.message = "选择 Sikarugir 的 .app。不复制账号或存档，不在关联环境中安装新软件。"
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]; panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Sikarugir")
        return panel.runModal() == .OK ? panel.url : nil
    }
    static func exportText(_ makeText: @escaping @Sendable () -> String) async throws {
        let panel = NSSavePanel(); panel.title = "导出脱敏诊断"
        panel.allowedContentTypes = [.plainText]; panel.nameFieldStringValue = "Harbor-diagnostics.txt"
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard response == .OK, let url = panel.url else { return }
        try await Task.detached(priority: .userInitiated) {
            try makeText().write(to: url, atomically: true, encoding: .utf8)
        }.value
    }
    static func confirm(title: String, message: String, action: String) -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: action); alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
