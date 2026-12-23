import Foundation

public enum LaunchPolicy {
    package static let unbeatableAppID = "2240620"
    package static func validateStandaloneRuntime(_ container: ContainerRecord, installing: Bool) throws {
        let info = RuntimeInfo.read(container)
        guard container.layout.hasExecutableLauncher, installing ? info.applicationReady : info.initialized else {
            throw HarborError.unavailable("请先完成这个运行环境的准备。")
        }
    }
    package static func validateSteamRuntime(_ container: ContainerRecord) throws {
        let layout = container.layout
        guard layout.hasExecutableLauncher, layout.hasSteam else {
            throw HarborError.unavailable("尚未找到启动器或 Steam.exe，请先准备运行环境。")
        }
    }

    public static func validate(game: GameRecord, container: ContainerRecord, preset: GamePreset, busy: Bool, linkedAuthorized: Bool = false) throws {
        guard SteamScanner.isAppID(game.appID) else { throw HarborError.invalid("Steam App ID 不合法。") }
        guard game.containerID == container.id else { throw HarborError.invalid("游戏与容器不匹配。") }
        guard game.availability == .ready else { throw HarborError.unavailable("\(game.availability.title)。请先连接游戏磁盘并在 Steam 确认安装状态。") }
        if preset.usesUnbeatableEngine && (game.appID != unbeatableAppID || container.origin != .managed) {
            throw HarborError.protected("兼容引擎仅用于 Harbor 托管环境中的 Steam 版 UNBEATABLE。")
        }
        if preset.modifiesRuntime {
            guard RuntimeControl.canCustomize(container, linkedAuthorized: linkedAuthorized) else { throw HarborError.protected("此游戏关联的是外部容器。请先允许并备份图形参数管理，或继续继承原始配置。") }
            guard !busy else { throw HarborError.protected("此容器仍有后台进程。先在游戏内保存并退出 Steam，再应用预设。Harbor 不会中断正在运行的游戏。") }
        }
    }
    public static func batch(appID: String?) throws -> String {
        let suffix: String
        if let appID {
            guard SteamScanner.isAppID(appID) else { throw HarborError.invalid("Steam App ID 不合法。") }
            suffix = " -applaunch " + appID
        } else { suffix = "" }
        return "@echo off\r\n\"\(WrapperLayout.windowsSteamExecutable)\"" + suffix + "\r\n"
    }
    public static let shutdownBatch = "@echo off\r\n\"\(WrapperLayout.windowsSteamExecutable)\" -shutdown\r\n"

    /// Projects settings that can be computed without a resolved cache directory.
    public static func applying(_ preset: GamePreset, to dictionary: [String: Any]) -> [String: Any] {
        applying(preset, to: dictionary, environment: preset.runtimeEnvironment)
    }

    public static func applying(_ preset: GamePreset, to dictionary: [String: Any],
                                shaderCacheDirectory: URL?) throws -> [String: Any] {
        let environment = try preset.runtimeEnvironment(shaderCacheDirectory: shaderCacheDirectory)
        return applying(preset, to: dictionary, environment: environment)
    }

    private static func applying(_ preset: GamePreset, to dictionary: [String: Any],
                                 environment: [String: String]) -> [String: Any] {
        var result = dictionary
        if preset.sessionRenderer != .inherit {
            result["D3DMETAL"] = preset.sessionRenderer == .d3dmetal ? 1 : 0
            result["DXVK"] = preset.sessionRenderer == .dxvk ? 1 : 0
        }
        if preset.sync != .inherit {
            result["WINEESYNC"] = preset.sync == .enabled || preset.sync == .esync ? 1 : 0
            result["WINEMSYNC"] = preset.sync == .enabled || preset.sync == .msync ? 1 : 0
        }
        if let value = preset.hud.boolValue { result["METAL_HUD"] = value ? 1 : 0 }
        if let value = preset.logging.channels { result["WINEDEBUG"] = value }
        // Record the overrides dispatched to the launcher so a warm Steam cannot
        // silently retain the previous game's environment.
        result["HarborSessionEnvironment"] = environment.isEmpty ? nil : environment
        return result
    }
    public static func apply(_ preset: GamePreset, container: ContainerRecord, backupRoot: URL,
                             busy: Bool, shaderCacheDirectory: URL? = nil) throws {
        try apply(preset, container: container, backupRoot: backupRoot,
                  busy: busy, shaderCacheDirectory: shaderCacheDirectory, beforeWrite: { true })
    }

    package static func apply(_ preset: GamePreset, container: ContainerRecord, backupRoot: URL,
                              busy: Bool = false, shaderCacheDirectory: URL? = nil,
                              beforeWrite: () throws -> Bool) throws {
        if !RuntimeControl.isAuthorized(container, root: backupRoot) {
            guard !preset.modifiesRuntime else { throw HarborError.protected("未授权修改关联容器的图形配置。") }
            return
        }
        let baseline = try RuntimeControl.baseline(container, root: backupRoot)
        if preset.hasDXMTOverrides { try DXMTCapabilities.read(container).validate(preset, renderer: RuntimeControl.effectiveRenderer(preset, baseline: baseline)) }
        let file = container.layout.infoPlist
        let previous = try Data(contentsOf: file)
        guard let plist = try PropertyListSerialization.propertyList(from: previous, format: nil) as? [String: Any] else { throw HarborError.invalid("运行时配置不可解析。") }
        // Inherited fields come from this container's original baseline, not the last game.
        // Only managed graphics keys change; all unrelated current settings remain intact.
        let desired = try applying(preset, to: baseline, shaderCacheDirectory: shaderCacheDirectory)
        var updated = plist
        for key in ["D3DMETAL", "DXVK", "WINEESYNC", "WINEMSYNC", "METAL_HUD", "WINEDEBUG", "HarborSessionEnvironment"] { updated[key] = desired[key] }
        guard !NSDictionary(dictionary: updated).isEqual(to: plist) else { return }
        guard !busy else { throw HarborError.protected("切换或恢复预设需要先结束这个托管容器。运行中的环境未被修改。") }
        let replacement = try PropertyListSerialization.data(fromPropertyList: updated, format: .xml, options: 0)
        let fm = FileManager.default
        try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        let backup = backupRoot.appendingPathComponent(container.id.uuidString + "-" + UUID().uuidString + ".plist")
        try previous.write(to: backup, options: .atomic)
        var writeStarted = false
        defer { if !writeStarted { try? fm.removeItem(at: backup) } }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        guard try beforeWrite() else { return }
        writeStarted = true
        try replacement.write(to: file, options: .atomic)
    }
}
