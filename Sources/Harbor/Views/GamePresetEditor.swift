import SwiftUI
import HarborCore

struct GamePresetEditor: View {
    @Bindable var model: AppModel
    let game: GameRecord
    @Environment(\.dismiss) private var dismiss
    @State private var draft = GamePreset()
    @State private var savedPreset: GamePreset?
    @State private var capabilities: DXMTCapabilities?
    @State private var showRestartGuidance = false
    @State private var isCheckingRuntime = false
    @State private var isSaving = false
    private var container: ContainerRecord? { model.container(game.containerID) }
    private var allowed: Bool { container.map { model.canCustomize($0) } ?? false }
    private var configuredWineLog: Bool {
        guard let container else { return false }
        return model.runtime[container.id]?.usesConfiguredWineLog == true
    }
    private var canEditDXMT: Bool { allowed && effectiveRenderer == "DXMT" }
    private var savedPresetChanged: Bool {
        savedPreset.map { $0 != model.preset(game.id) } ?? false
    }
    private var effectiveRenderer: String {
        if draft.sessionRenderer != .inherit { return draft.sessionRenderer.title }
        return container.map { model.originalRenderer($0) } ?? "待确认"
    }
    private var validation: String? {
        guard draft.hasDXMTOverrides else { return nil }
        guard let capabilities else { return "正在检查本地 DXMT 是否支持这些参数…" }
        do { try capabilities.validate(draft, renderer: effectiveRenderer); return nil }
        catch { return error.localizedDescription }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: CDSSpacing.snug) {
                CDSIconTile(symbol: "slider.horizontal.3", size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text("游戏参数").cdsType(19, .semibold)
                    Text(game.name).cdsType(11.5).foregroundStyle(CDSColor.textSecondary).lineLimit(2)
                }
                Spacer(minLength: CDSSpacing.tight)
                if let savedPreset, draft != savedPreset {
                    CDSPill(title: "未保存", symbol: "circle.fill", color: CDSColor.warning)
                }
            }
            .padding(.horizontal, CDSSpacing.roomy)
            .padding(.vertical, 18)
            Form {
                Section("生效范围") {
                    Text("按游戏保存，运行时参数应用到整个 Wine 会话。Steam 及其他 Windows 程序须先正常退出；保存预设本身不改运行中的环境。")
                        .font(.callout).foregroundStyle(.secondary)
                    if let container, !allowed {
                        Label("关联环境尚未授权参数管理", systemImage: "lock.shield").font(.callout.weight(.medium))
                        Button("备份并允许管理此环境…") { model.authorizeRuntimeParameters(container) }
                            .disabled(model.isWorking(in: container.id))
                        Text("只备份和管理有限图形参数，不改变关联身份，不动存档、键位或插件。下面的启动行为无需这项授权。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label("原始参数可恢复 · 修改前另存备份", systemImage: "checkmark.shield").font(.caption).foregroundStyle(CDSColor.signal)
                    }
                }
                if game.appID == LaunchPolicy.unbeatableAppID {
                    Section("UNBEATABLE") {
                        if container?.origin == .managed {
                            Toggle("存档兼容模式", isOn: Binding(
                                get: { draft.usesUnbeatableEngine },
                                set: { draft.unbeatableCompatibility = $0 }
                            ))
                            Text("启用后从 Harbor 启动，首次下载约 160 MiB。当前会话使用 WS11、DXMT 和 Direct3D 11。退出 Steam 和其他程序后，冷启动其他游戏或应用时自动恢复原引擎。")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("存档兼容模式需要 Harbor 托管环境。关联环境保留原引擎。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("显示与性能") {
                    Picker("图形后端", selection: $draft.renderer) {
                        ForEach(Renderer.allCases) { Text($0.title).tag($0) }
                    }.disabled(!allowed || draft.usesUnbeatableEngine)
                    Text(draft.usesUnbeatableEngine ? "已保留原图形后端，关闭兼容模式后恢复。" : draft.renderer.subtitle)
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("有效后端", value: effectiveRenderer)
                    Picker("DXMT 帧率上限", selection: $draft.frameLimit) {
                        ForEach(FrameLimit.allCases) { Text($0.title).tag($0) }
                    }.disabled(!canEditDXMT || capabilities?.frameLimit != true)
                    Picker("DXMT 强制 SDR", selection: $draft.forceSDR) {
                        ForEach(ParameterOverride.allCases) { Text($0.title).tag($0) }
                    }.disabled(!canEditDXMT || capabilities?.forceSDR != true)
                    Text("限帧不是保证帧率，实际节奏受显示器刷新率影响。强制 SDR 用于排查 HDR 异常；关闭它不代表启用 HDR。分辨率、画质及窗口模式请在游戏内设置。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("MetalFX 空间超分", selection: $draft.metalFXScale) {
                        ForEach(MetalFXScale.allCases) { Text($0.title).tag($0) }
                    }.disabled(!canEditDXMT || capabilities?.metalFXSpatial != true)
                    Text("先在游戏内选择较低渲染分辨率，例如 1280×800 或 720p，再选择放大倍率。Special K 等 dxgi.dll 插件可能拦截交换链，请逐游戏对照画质与帧时间。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("DXMT 着色器缓存位置", selection: $draft.dxmtShaderCache) {
                        Text("继承").tag(ParameterOverride.inherit)
                        Text("Harbor 持久缓存（按环境）").tag(ParameterOverride.enabled)
                        if draft.dxmtShaderCache == .disabled {
                            Text("沿用引擎默认位置").tag(ParameterOverride.disabled)
                        }
                    }.disabled(!canEditDXMT || capabilities?.shaderCachePath != true)
                    Text("将已转译的着色器保存在 Harbor 缓存目录。再次启动同一环境时可复用，减少重复编译造成的卡顿。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let validation {
                        Text(validation).font(.caption).foregroundStyle(.orange)
                        Button("清除 DXMT 专用参数") { draft.resetDXMT() }.controlSize(.small)
                    }
                }
                Section("同步与兼容性") {
                    Picker("同步方式", selection: $draft.sync) {
                        ForEach(SyncMode.allCases) { Text($0.title).tag($0) }
                    }.disabled(!allowed)
                    Text("M-Sync 与 E-Sync 分别控制 Wine 的同步路径，不是垂直同步。原双开方式保留用于兼容旧预设；性能与稳定性需逐游戏验证。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("DXMT 全屏切换处理", selection: $draft.handleAltTab) {
                        ForEach(ParameterOverride.allCases) { Text($0.title).tag($0) }
                    }.disabled(!canEditDXMT || capabilities?.handleAltTab != true)
                    Text("让 DXMT 处理独占全屏下的 Alt/Cmd + Tab。游戏自行处理时通常保持继承。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("诊断") {
                    Picker("Metal 性能浮层", selection: $draft.hud) {
                        ForEach(ParameterOverride.allCases) { Text($0.title).tag($0) }
                    }.disabled(!allowed)
                    Picker("Wine 调试启动日志", selection: $draft.logging) {
                        ForEach(WineLogLevel.allCases) { level in
                            Text(level.title).tag(level).disabled(level != .inherit && !configuredWineLog)
                        }
                    }.disabled(!allowed || (!configuredWineLog && draft.logging == .inherit))
                    Text(configuredWineLog ? "当前启动器使用已配置的 WINEDEBUG。静音会关闭 Wine 调试通道。" : "普通启动已静音。启动器进入调试模式后，才会使用这里保存的 Wine 日志等级。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("DXMT 日志等级", selection: $draft.dxmtLogLevel) {
                        ForEach(DXMTLogLevel.allCases) { Text($0.title).tag($0) }
                    }.disabled(!canEditDXMT || capabilities?.logLevel != true)
                    Text("此项控制 D3D11 与 DXGI 转译日志。排查渲染问题时可保留警告或错误。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("启动行为 · 只影响 Harbor") {
                    Toggle("自动展示启动进度", isOn: $draft.showProgress)
                    Toggle("窗口出现后尝试切到前台", isOn: $draft.focusOnWindow)
                    Picker("等待提醒", selection: $draft.waitThreshold) {
                        ForEach(LaunchWaitThreshold.allCases) { Text($0.title).tag($0) }
                    }
                    Text("提醒不会强制关闭程序。置前请求由 macOS / Wine 决定；关闭自动进度后，仍可在“启动与任务”查看。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).disabled(isSaving)
            CDSHairline()
            if savedPresetChanged {
                guidance {
                    Text("已保存的预设在此窗口打开后更新。请载入当前预设后再编辑。")
                    Button("载入当前预设", action: loadCurrentPreset).cdsButton(.outline, size: .sm)
                }
            } else if showRestartGuidance, draft == savedPreset, let container {
                restartGuidance(in: container)
            }
            HStack(spacing: CDSSpacing.tight) {
                Button("恢复默认") { draft = GamePreset() }.cdsButton(.ghost, size: .md).disabled(isSaving)
                Button("载入上次保存") {
                    if let previous = model.state.previousPresets[game.id] { draft = previous }
                }
                .cdsButton(.ghost, size: .md)
                .disabled(isSaving || model.state.previousPresets[game.id] == nil)
                Spacer()
                Button(showRestartGuidance && draft == savedPreset ? "完成" : "取消") { dismiss() }
                    .cdsButton(.ghost, size: .md)
                    .disabled(isSaving)
                Button(isSaving ? "正在保存…" : "保存预设", action: save)
                    .cdsButton(.primary, size: .md)
                    .disabled(isSaving || savedPreset == nil || draft == savedPreset || savedPresetChanged || isCheckingRuntime ||
                              validation != nil || (!allowed && draft.modifiesRuntime))
            }
            .padding(.horizontal, CDSSpacing.roomy)
            .padding(.vertical, 14)
        }
        .frame(width: 660, height: 720)
        .background(CDSColor.surface1)
        .interactiveDismissDisabled(isSaving)
        .onAppear {
            if savedPreset == nil { loadCurrentPreset() }
        }
        .task {
            guard let container else { return }
            capabilities = await Task.detached(priority: .utility) { DXMTCapabilities.read(container) }.value
        }
        .task(id: isCheckingRuntime) {
            guard isCheckingRuntime else { return }
            guard let container else { isCheckingRuntime = false; return }
            await model.syncObservations()
            guard !Task.isCancelled else { return }
            isCheckingRuntime = false
            if container == self.container, !savedPresetChanged, draft == savedPreset, runtimeStatus(in: container) == .idle {
                dismiss()
            }
        }
    }

    private func loadCurrentPreset() {
        let current = model.preset(game.id)
        savedPreset = current
        draft = current
        showRestartGuidance = false
        isCheckingRuntime = false
    }

    private func save() {
        guard let savedPreset, draft != savedPreset, !savedPresetChanged, !isCheckingRuntime, !isSaving else { return }
        let value = draft
        let runtimeChanged = value.runtimeParametersDiffer(from: savedPreset)
        isSaving = true
        Task {
            defer { isSaving = false }
            guard await model.savePreset(value, for: game, replacing: savedPreset) else { return }
            self.savedPreset = value
            guard runtimeChanged, container != nil else { dismiss(); return }
            showRestartGuidance = true
            isCheckingRuntime = true
        }
    }

    private enum RuntimeStatus: Equatable {
        case steam(SteamProcessIdentity), wine, idle, unknown
    }

    private func runtimeStatus(in container: ContainerRecord) -> RuntimeStatus {
        let id = container.id
        let signal = model.containerSignals[id]
        let observation = model.polling.steamSamples[id]?.observation
        if case .running(let client) = observation {
            guard model.steamExitWatches[id]?.client == client, signal?.steamPID == client.pid else { return .unknown }
            return .steam(client)
        }
        if signal?.steamPID != nil { return .unknown }
        if model.busy.contains(id) || signal?.runtimeRunning == true || signal?.gamePID != nil { return .wine }
        return observation == .inconclusive || model.polling.latestSnapshot == nil ? .unknown : .idle
    }

    private func restartGuidance(in container: ContainerRecord) -> some View {
        guidance {
            if isCheckingRuntime {
                Text("预设已保存。正在检查此环境的运行状态…")
            } else if model.steamPowerRequests[container.id] == false {
                Text("预设已保存。正在等待此环境的 Steam 正常退出…")
            } else {
                switch runtimeStatus(in: container) {
                case .steam(let client):
                    Text("预设已保存。请先退出此环境的 Steam 及其他 Windows 程序，再启动此游戏以应用新参数。")
                    Button("正常退出此环境的 Steam") {
                        guard self.container == container, runtimeStatus(in: container) == .steam(client),
                              !model.steamPowerDisabled(container) else { return }
                        model.requestSteamExit(container, displayedPID: client.pid)
                    }
                    .cdsButton(.outline, size: .sm)
                    .disabled(model.steamPowerDisabled(container))
                case .wine:
                    Text("预设已保存。此环境仍有 Wine 进程，未检测到可退出的 Steam 客户端。请先正常退出相关 Windows 程序，新参数会在环境空闲后下次启动时应用。")
                case .idle:
                    Text("预设已保存。下次从 Harbor 启动此游戏时会应用新参数。")
                case .unknown:
                    Text("预设已保存。暂时无法确认此环境的运行状态。若仍有 Windows 程序在运行，请先手动正常退出。")
                }
            }
        }
    }

    private func guidance<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: CDSSpacing.tight, content: content)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CDSSpacing.roomy)
            .padding(.vertical, CDSSpacing.snug)
            .background(CDSColor.surface3)
    }
}
