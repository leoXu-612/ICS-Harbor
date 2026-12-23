import Foundation

public enum Renderer: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, dxmt, dxvk, d3dmetal
    public var id: String { rawValue }
    public var title: String { switch self { case .inherit: return "继承原始配置"; case .dxmt: return "DXMT"; case .dxvk: return "DXVK"; case .d3dmetal: return "D3DMetal" } }
    public var subtitle: String { switch self { case .inherit: return "恢复该环境备份的原始参数"; case .dxmt: return "Direct3D 10/11 → Metal"; case .dxvk: return "对照测试 · 兼容性因游戏而异"; case .d3dmetal: return "Direct3D 11/12 → Metal · 需环境已安装此组件" } }
}
public enum SyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, enabled, msync, esync, disabled
    public var id: String { rawValue }
    public var title: String {
        switch self { case .inherit: return "继承原始配置"; case .enabled: return "M-Sync + E-Sync（原双开方式）"; case .msync: return "仅 M-Sync"; case .esync: return "仅 E-Sync"; case .disabled: return "全部关闭" }
    }
}
public enum ParameterOverride: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, enabled, disabled
    public var id: String { rawValue }
    public var title: String { switch self { case .inherit: return "继承"; case .enabled: return "开启"; case .disabled: return "关闭" } }
    public var boolValue: Bool? { self == .inherit ? nil : self == .enabled }
}
public enum FrameLimit: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, unlimited, fps30, fps60, fps90, fps120, fps144, fps165, fps240
    public var id: String { rawValue }
    public var value: Int? {
        switch self { case .inherit: return nil; case .unlimited: return 0; case .fps30: return 30; case .fps60: return 60; case .fps90: return 90; case .fps120: return 120; case .fps144: return 144; case .fps165: return 165; case .fps240: return 240 }
    }
    public var title: String { self == .inherit ? "继承" : self == .unlimited ? "不限制" : "\(value ?? 0) FPS" }
}
public enum WineLogLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, errors, warnings, silent
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .inherit: return "继承原始配置"
        case .errors: return "仅错误"
        case .warnings: return "错误与警告"
        case .silent: return "关闭日志（静音）"
        }
    }
    public var channels: String? {
        switch self {
        case .inherit: return nil
        case .errors: return "-all,err+all"
        case .warnings: return "-all,err+all,warn+all"
        case .silent: return "-all"
        }
    }
}
public enum MetalFXScale: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, disabled, scale125, scale150, scale200
    public var id: String { rawValue }
    fileprivate var factor: String? {
        switch self {
        case .inherit, .disabled: return nil
        case .scale125: return "1.25"
        case .scale150: return "1.5"
        case .scale200: return "2.0"
        }
    }
    public var title: String {
        if let factor { return "\(factor)×" }
        return self == .inherit ? "继承" : "关闭"
    }
}
public enum DXMTLogLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case inherit, none, error, warn
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .inherit: return "继承"
        case .none: return "关闭日志（静音）"
        case .error: return "仅错误"
        case .warn: return "错误与警告"
        }
    }
}
public enum LaunchWaitThreshold: Int, Codable, CaseIterable, Identifiable, Sendable {
    case seconds30 = 30, seconds45 = 45, seconds90 = 90, seconds180 = 180
    public var id: Int { rawValue }
    public var title: String { "\(rawValue) 秒无新状态" }
}

public struct GamePreset: Codable, Equatable, Sendable {
    public var renderer: Renderer = .inherit
    // nil means a pre-existing preset whose owner has not chosen a mode yet.
    public var unbeatableCompatibility: Bool?
    package var usesUnbeatableEngine: Bool { unbeatableCompatibility == true }
    package var sessionRenderer: Renderer { usesUnbeatableEngine ? .dxmt : renderer }
    public var sync: SyncMode = .inherit
    public var hud: ParameterOverride = .inherit
    public var logging: WineLogLevel = .inherit
    public var frameLimit: FrameLimit = .inherit
    public var forceSDR: ParameterOverride = .inherit
    public var handleAltTab: ParameterOverride = .inherit
    public var metalFXScale: MetalFXScale = .inherit
    /// Enabled selects a Harbor-managed location. Disabled leaves the original cache settings in effect.
    public var dxmtShaderCache: ParameterOverride = .inherit
    public var dxmtLogLevel: DXMTLogLevel = .inherit
    public var showProgress = true
    public var focusOnWindow = false
    public var waitThreshold: LaunchWaitThreshold = .seconds45
    public init(renderer: Renderer = .inherit, sync: SyncMode = .inherit, metalHUD: Bool = false) {
        self.renderer = renderer; self.sync = sync; hud = metalHUD ? .enabled : .inherit
    }
    // Kept for source callers; serialized old false values inherit the original
    // baseline, which matches the old linked-container protection behaviour.
    public var metalHUD: Bool { get { hud == .enabled } set { hud = newValue ? .enabled : .disabled } }
    public var hasDXMTOverrides: Bool {
        frameLimit != .inherit || forceSDR != .inherit || handleAltTab != .inherit
            || metalFXScale != .inherit || dxmtShaderCache != .inherit || dxmtLogLevel != .inherit
    }
    public var modifiesRuntime: Bool { sessionRenderer != .inherit || sync != .inherit || hud != .inherit || logging != .inherit || hasDXMTOverrides }
    public func runtimeParametersDiffer(from other: GamePreset) -> Bool {
        renderer != other.renderer || usesUnbeatableEngine != other.usesUnbeatableEngine
            || sync != other.sync || hud != other.hud || logging != other.logging
            || frameLimit != other.frameLimit || forceSDR != other.forceSDR || handleAltTab != other.handleAltTab
            || metalFXScale != other.metalFXScale || dxmtShaderCache != other.dxmtShaderCache || dxmtLogLevel != other.dxmtLogLevel
    }
    public var summary: String {
        var parts: [String] = []
        if usesUnbeatableEngine { parts.append("WS11 · DXMT · D3D11") }
        else if renderer != .inherit { parts.append(renderer.title) }
        if metalFXScale != .inherit { parts.append("MetalFX \(metalFXScale.title)") }
        if frameLimit != .inherit { parts.append(frameLimit.title) }
        if sync != .inherit { parts.append(sync == .enabled ? "双同步" : sync == .msync ? "M-Sync" : sync == .esync ? "E-Sync" : "同步关闭") }
        if hud != .inherit { parts.append(hud == .enabled ? "HUD 开" : "HUD 关") }
        if dxmtShaderCache != .inherit {
            parts.append(dxmtShaderCache == .enabled ? "Harbor 着色器缓存" : "DXMT 缓存沿用原设置")
        }
        if dxmtLogLevel != .inherit { parts.append("DXMT \(dxmtLogLevel.title)") }
        if logging == .silent { parts.append("Wine 日志静音") }
        if parts.isEmpty { return modifiesRuntime ? "自定义运行参数" : "继承原始配置" }
        return parts.joined(separator: " · ")
    }
    public mutating func resetDXMT() {
        frameLimit = .inherit
        forceSDR = .inherit
        handleAltTab = .inherit
        metalFXScale = .inherit
        dxmtShaderCache = .inherit
        dxmtLogLevel = .inherit
    }
    /// Environment values that can be generated without resolving a cache directory.
    public var runtimeEnvironment: [String: String] {
        var env: [String: String] = [:], options: [String] = []
        if let value = frameLimit.value { options.append("d3d11.preferredMaxFrameRate=\(value)") }
        if let value = forceSDR.boolValue { options.append("dxgi.forceSDR=\(value ? "True" : "False")") }
        if let value = handleAltTab.boolValue { options.append("dxgi.handleAltTab=\(value ? "True" : "False")") }
        if metalFXScale != .inherit { env["DXMT_METALFX_SPATIAL_SWAPCHAIN"] = metalFXScale == .disabled ? "0" : "1" }
        if let factor = metalFXScale.factor { options.append("d3d11.metalSpatialUpscaleFactor=\(factor)") }
        if !options.isEmpty { env["DXMT_CONFIG"] = options.joined(separator: ";") }
        if dxmtLogLevel != .inherit { env["DXMT_LOG_LEVEL"] = dxmtLogLevel.rawValue }
        if let value = hud.boolValue { env["MTL_HUD_ENABLED"] = value ? "1" : "0" }
        return env
    }
    /// Use for dispatch and its ledger. The caller prepares and owns the cache directory.
    public func runtimeEnvironment(shaderCacheDirectory: URL?) throws -> [String: String] {
        var env = runtimeEnvironment
        guard dxmtShaderCache == .enabled else { return env }
        guard let directory = shaderCacheDirectory, directory.isFileURL, directory.baseURL == nil,
              let components = URLComponents(url: directory, resolvingAgainstBaseURL: false),
              ["", "localhost"].contains(components.host?.lowercased() ?? ""),
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.hasPrefix("/"), !components.percentEncodedPath.contains("%00") else {
            throw HarborError.invalid("Harbor 着色器缓存需要有效的本地绝对目录。")
        }
        let path = directory.path
        guard path.hasPrefix("/") else {
            throw HarborError.invalid("Harbor 着色器缓存需要有效的本地绝对目录。")
        }
        // The DXMT Windows getter reserves one of its 260 UTF-16 units for NUL.
        guard path.utf16.count < 260 else {
            throw HarborError.invalid("DXMT 着色器缓存目录过长。路径最多可包含 259 个 UTF-16 码元。")
        }
        // The verified DXMT build skips the shader cache only for the exact value "0".
        // Override that inherited value whenever Harbor selects a managed directory.
        env["DXMT_SHADER_CACHE"] = "1"
        env["DXMT_SHADER_CACHE_PATH"] = path
        return env
    }
    enum CodingKeys: String, CodingKey {
        case unbeatableCompatibility
        case renderer, sync, metalHUD, hud, logging, frameLimit, forceSDR, handleAltTab
        case metalFXScale, dxmtShaderCache, dxmtLogLevel, showProgress, focusOnWindow, waitThreshold
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        renderer = try c.decodeIfPresent(Renderer.self, forKey: .renderer) ?? .inherit
        unbeatableCompatibility = try c.decodeIfPresent(Bool.self, forKey: .unbeatableCompatibility)
        sync = try c.decodeIfPresent(SyncMode.self, forKey: .sync) ?? .inherit
        hud = try c.decodeIfPresent(ParameterOverride.self, forKey: .hud) ?? ((try c.decodeIfPresent(Bool.self, forKey: .metalHUD) ?? false) ? .enabled : .inherit)
        logging = try c.decodeIfPresent(WineLogLevel.self, forKey: .logging) ?? .inherit
        frameLimit = try c.decodeIfPresent(FrameLimit.self, forKey: .frameLimit) ?? .inherit
        forceSDR = try c.decodeIfPresent(ParameterOverride.self, forKey: .forceSDR) ?? .inherit
        handleAltTab = try c.decodeIfPresent(ParameterOverride.self, forKey: .handleAltTab) ?? .inherit
        metalFXScale = try c.decodeIfPresent(MetalFXScale.self, forKey: .metalFXScale) ?? .inherit
        dxmtShaderCache = try c.decodeIfPresent(ParameterOverride.self, forKey: .dxmtShaderCache) ?? .inherit
        dxmtLogLevel = try c.decodeIfPresent(DXMTLogLevel.self, forKey: .dxmtLogLevel) ?? .inherit
        showProgress = try c.decodeIfPresent(Bool.self, forKey: .showProgress) ?? true
        focusOnWindow = try c.decodeIfPresent(Bool.self, forKey: .focusOnWindow) ?? false
        waitThreshold = try c.decodeIfPresent(LaunchWaitThreshold.self, forKey: .waitThreshold) ?? .seconds45
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(renderer, forKey: .renderer); try c.encode(sync, forKey: .sync)
        try c.encodeIfPresent(unbeatableCompatibility, forKey: .unbeatableCompatibility)
        try c.encode(hud, forKey: .hud); try c.encode(hud == .enabled, forKey: .metalHUD)
        try c.encode(logging, forKey: .logging); try c.encode(frameLimit, forKey: .frameLimit)
        try c.encode(forceSDR, forKey: .forceSDR); try c.encode(handleAltTab, forKey: .handleAltTab)
        try c.encode(metalFXScale, forKey: .metalFXScale)
        try c.encode(dxmtShaderCache, forKey: .dxmtShaderCache)
        try c.encode(dxmtLogLevel, forKey: .dxmtLogLevel)
        try c.encode(showProgress, forKey: .showProgress); try c.encode(focusOnWindow, forKey: .focusOnWindow)
        try c.encode(waitThreshold, forKey: .waitThreshold)
    }
}
