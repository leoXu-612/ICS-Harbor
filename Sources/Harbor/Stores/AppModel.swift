import SwiftUI
import AppKit
import HarborCore
import OSLog
import Observation

@MainActor @Observable final class AppModel {
    let live = LiveObservationState()
    let polling = ObservationPolling()
    let taskRegistry = TaskRegistry()
    nonisolated let paths: AppPaths
    let storage: StorageMaintenance
    @ObservationIgnored var preparingCommandFiles: Set<UUID> = []
    var storageProtection: StorageMaintenance.Protection {
        var ids = preparingCommandFiles.union(taskRegistry.protectedActivityIDs).union(launchTargets.keys)
        ids.formUnion(launchProgress.values.filter { $0.isPending || $0.isObservedRunning }.map(\.id))
        return .init(taskIDs: ids, requestNames: taskRegistry.protectedRequestNames)
    }
    var state = AppState()
    var games: [GameRecord] = []
    var libraries: [LibraryRecord] = []
    var volumes: [MountedVolume] = []
    var runtime: [UUID: RuntimeInfo] = [:]
    var runtimeAuthorized: Set<UUID> = []
    var baselineRenderers: [UUID: String] = [:]
    var busy: Set<UUID> {
        get { live.busy }
        set { live.busy = newValue }
    }
    var warnings: [String] = []
    var conflictingLibraries: Set<String> = []
    var errorMessage: String?
    var notice: String?
    var sourceSettingsVisible = false
    var section: AppSection = .library
    var selectedCatalogID: CatalogRecord.ID?
    var showCreate = false
    var creationPurpose: ContainerPurpose = .applications
    var preferredInstallContainerID: UUID?
    var showBind = false
    var showAddApplication = false
    var showInstallApplication = false
    var editingApplication: WindowsApplication?
    var isRefreshing: Bool {
        get { live.isRefreshing }
        set { live.isRefreshing = newValue }
    }
    var liveCatalogProcesses: [String: [CatalogLiveProcess]] {
        get { live.liveCatalogProcesses }
        set { live.liveCatalogProcesses = newValue }
    }
    var catalogSnapshotReady: Bool {
        get { live.catalogSnapshotReady }
        set { live.catalogSnapshotReady = newValue }
    }
    var catalogRequests: [String: CatalogQuickAction] {
        get { live.catalogRequests }
        set { live.catalogRequests = newValue }
    }
    @ObservationIgnored var catalogScanID: UInt64 = 0
    var launchProgress: [UUID: LaunchProgress] {
        get { live.launchProgress }
        set { live.launchProgress = newValue }
    }
    let steamLibraryPrewarm = SteamLibraryPrewarm()
    var revealingSteam: Set<UUID> = []
    @ObservationIgnored var pendingSteamReveal: Set<UUID> = []
    var steamPowerRequests: [UUID: Bool] {
        get { live.steamPowerRequests }
        set { live.steamPowerRequests = newValue }
    }
    var containerSignals: [UUID: LaunchEvidence] {
        get { live.containerSignals }
        set { live.containerSignals = newValue }
    }
    @ObservationIgnored var steamExitWatches: [UUID: SteamExitWatch] = [:]
    var focusedLaunchID: UUID?
    var lastRefreshedAt: Date?
    @ObservationIgnored private let store: StateStore
    @ObservationIgnored private var canPersist = true
    @ObservationIgnored var launchTargets: [UUID: LaunchProbeTarget] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let logger = Logger(subsystem: "local.harbor.desktop", category: "workflow")

    convenience init() {
        let store = StateStore(root: AppPaths.root)
        let firstRun = !FileManager.default.fileExists(atPath: store.stateURL.path)
        self.init(store: store)
        if canPersist {
            state.interruptActivities()
            if firstRun { state.containers.append(contentsOf: ContainerDiscovery.discover()) }
            save()
        }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.volumeChanged() }
            })
        }
        startObservationPolling()
        let startup = Date()
        let protection = storageProtection
        Task {
            do { _ = try await storage.retainOnStartup(protecting: protection, before: startup) }
            catch { logger.error("Startup retention: \(error.localizedDescription, privacy: .public)") }
        }
        Task {
            await refresh()
            if let id = UserDefaults.standard.string(forKey: "prewarmSteamContainer"),
               let target = installedSteamEnvironments.first(where: { $0.id.uuidString == id }),
               containerSignals[target.id]?.steamPID == nil, !busy.contains(target.id) {
                setSteamPower(true, in: target, silently: true)
            }
            if canPersist { await recoverSteamResidualsAtStartup(before: startup) }
        }
    }

    init(store: StateStore) {
        self.store = store
        self.paths = AppPaths(dataRoot: store.root)
        self.storage = StorageMaintenance(root: store.root)
        do { state = try store.load() }
        catch { canPersist = false; errorMessage = "Harbor 配置无法读取，原文件未覆盖。\n\(error.localizedDescription)" }
    }

    var readyCount: Int { games.filter { $0.availability == .ready }.count }
    var offlineCount: Int { games.filter { $0.availability == .offline }.count }
    func container(_ id: UUID) -> ContainerRecord? { state.containers.first { $0.id == id } }
    func preset(_ id: String) -> GamePreset { state.presets[id] ?? .init() }

    @discardableResult func save() -> Bool {
        canPersist && writeState(state)
    }

    @discardableResult func editIndex(_ edit: (inout AppState) -> Void) -> Bool {
        guard canPersist else { return false }
        var candidate = state
        edit(&candidate)
        guard writeState(candidate) else { return false }
        state = candidate
        return true
    }

    private func writeState(_ candidate: AppState) -> Bool {
        do { try store.save(candidate); return true } catch { errorMessage = "无法保存 Harbor 配置：\(error.localizedDescription)"; return false }
    }
    private func volumeChanged() async {
        let before = offlineCount
        await refresh()
        guard offlineCount != before else { return }
        notice = offlineCount > before ? "有游戏磁盘离线，未触发重新下载。连接后可再次刷新。" : "磁盘已重新连接，游戏库记录已刷新。"
    }
    func canCustomize(_ container: ContainerRecord) -> Bool {
        RuntimeControl.canCustomize(container, linkedAuthorized: runtimeAuthorized.contains(container.id))
    }
    func originalRenderer(_ container: ContainerRecord) -> String {
        baselineRenderers[container.id] ?? runtime[container.id]?.renderer ?? "待确认"
    }
    func authorizeRuntimeParameters(_ container: ContainerRecord) {
        Task {
            await withMaintenance(in: container, unavailable: "请先完成当前环境的任务。") { model, _ in
                guard Panels.confirm(title: "允许管理 \(container.name) 的图形参数？", message: "会先验证并备份原始 Info.plist。仅修改图形后端、同步、HUD、日志级别及 Harbor 会话标记；不改存档、键位、插件、登录资料或启动脚本。配置只在环境停止后应用，关联身份不会改变。", action: "备份并允许") else { return }
                let root = self.paths.backups
                let renderer = try await Task.detached(priority: .userInitiated) {
                    try RuntimeMaintenance.requireIdle(container, message: "请先正常退出这个环境中的 Steam 和其他 Windows 程序，再保存原始配置。")
                    try RuntimeControl.authorizeLinked(container, root: root, busy: false)
                    return (try? RuntimeControl.baseline(container, root: root)).map(RuntimeControl.rendererName)
                }.value
                model.baselineRenderers[container.id] = renderer
                model.runtimeAuthorized.insert(container.id)
                model.notice = "原始配置已备份并验证。现在可保存图形参数；保存不会立即改动运行中的环境。"
            }
        }
    }
    func restoreRuntimeParameters(_ container: ContainerRecord) {
        Task {
            await withMaintenance(in: container, unavailable: "请先完成当前环境的任务。") { model, _ in
                guard Panels.confirm(title: "恢复原始图形参数？", message: "只恢复 Harbor 管理的参数，保留其他现有配置。请先正常退出此环境中的 Windows 程序；已保存的逐游戏预设仍保留，下一次启动游戏时可能再次应用。", action: "恢复原始参数") else { return }
                let root = self.paths.backups
                try await Task.detached(priority: .userInitiated) {
                    try RuntimeMaintenance.applyGraphics(.init(), container: container, backupRoot: root)
                }.value
                model.notice = "原始图形参数已恢复，游戏和存档未改变。"
                Task { await model.refresh() }
            }
        }
    }
    @discardableResult func savePreset(_ value: GamePreset, for game: GameRecord) -> Bool {
        guard canPersist, let container = container(game.containerID) else { return false }
        if !canCustomize(container) && value.modifiesRuntime { errorMessage = "请先允许并备份此环境的图形参数管理。启动行为选项无需这项授权。"; return false }
        if value.hasDXMTOverrides {
            do {
                let baseline = try RuntimeControl.baseline(container, root: self.paths.backups)
                try DXMTCapabilities.read(container).validate(value, renderer: RuntimeControl.effectiveRenderer(value, baseline: baseline))
            } catch { errorMessage = error.localizedDescription; return false }
        }
        let saved = editIndex { candidate in
            candidate.previousPresets[game.id] = candidate.presets[game.id] ?? .init()
            candidate.presets[game.id] = value
        }
        guard saved else { return false }
        notice = "预设已保存。启动行为在下次请求生效；运行时参数只在环境停止后应用，不影响正在运行的游戏。"
        return true
    }
    func restorePreset(for game: GameRecord) {
        guard let previous = state.previousPresets[game.id] else { return }
        let saved = editIndex { candidate in
            candidate.previousPresets[game.id] = candidate.presets[game.id] ?? .init()
            candidate.presets[game.id] = previous
        }
        guard saved else { return }
        notice = "已恢复上一次保存的预设。运行中配置未改变。"
    }
    func linkContainer() {
        guard canPersist, let url = Panels.chooseWrapper() else { return }
        Task {
            do {
                let discovered = try await Task.detached(priority: .userInitiated) {
                    try ContainerDiscovery.validateWrapper(url)
                }.value
                if state.containers.contains(where: { URL(fileURLWithPath: $0.wrapperPath).standardizedFileURL == url.standardizedFileURL }) {
                    notice = "这个容器已经关联。"
                    return
                }
                guard editIndex({ $0.containers.append(discovered) }) else { return }
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }
    func createContainer(name: String, purpose: ContainerPurpose = .steam) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 60 else { errorMessage = "容器名称需要 1–60 个字符。"; return }
        guard !hasGlobalTask else { errorMessage = "请等待当前任务结束。"; return }
        let id = UUID()
        let path = self.paths.containers.appendingPathComponent(id.uuidString).appendingPathComponent("Runtime.app").path
        var record = ContainerRecord(id: id, name: cleaned, wrapperPath: path, origin: .managed)
        record.purpose = purpose
        guard editIndex({ $0.containers.append(record) }) else { return }
        showCreate = false; section = .activity
        provision(record)
    }
    func provision(_ container: ContainerRecord, installSteam: Bool? = nil) {
        guard container.origin == .managed else { errorMessage = "不会重建关联的外部容器。"; return }
        Task {
            await withMaintenance(in: container, unavailable: "请先完成当前环境的任务。") { model, owner in
                let bootstrap = try await Task.detached(priority: .userInitiated) {
                    guard let bootstrap = ShippedResource.bootstrap.url() else {
                        throw HarborError.unavailable("安装资源包缺失，请重新解压或构建 Harbor。未修改容器。")
                    }
                    try RuntimeMaintenance.requireIdle(container, message: "此容器还有后台进程。请先完成或关闭其 Steam 安装器，再重试准备任务。")
                    return bootstrap
                }.value
                var env = ProcessInfo.processInfo.environment
                env["HARBOR_APP_DIR"] = container.wrapperPath
                env["HARBOR_CACHE_DIR"] = self.paths.cache.path
                env["HARBOR_CONTAINER_ID"] = container.id.uuidString
                let steam = installSteam ?? container.preparesSteam
                model.run(title: "准备 \(container.name)", containerID: container.id, owner: owner, executable: "/bin/bash", arguments: [bootstrap.path, steam ? "install" : "prepare"], environment: env, success: steam ? "运行时检查通过，Steam 安装请求已发出。请本人完成安装、许可和登录；这不代表游戏已经可玩。" : "通用 Windows 环境已准备，未安装 Steam。可在 Windows 应用页安装 EXE/MSI 或导入已有 EXE。")
            }
        }
    }
    func canOpenSteam(_ container: ContainerRecord) -> Bool {
        let request = steamPowerRequests[container.id]
        return request == true || (request == nil && !isWorking(in: container.id))
    }

    func openSteam(_ container: ContainerRecord) {
        guard self.container(container.id) == container, canOpenSteam(container) else { return }
        if steamPowerRequests[container.id] == true {
            pendingSteamReveal.insert(container.id)
            return
        }
        Task {
            let hasSteam = await Task.detached(priority: .userInitiated) { container.layout.hasSteam }.value
            guard self.container(container.id) == container, canOpenSteam(container) else { return }
            if steamPowerRequests[container.id] == true {
                pendingSteamReveal.insert(container.id)
                return
            }
            guard hasSteam else {
                if container.origin == .managed { provision(container, installSteam: true) }
                else { errorMessage = "关联容器中未找到默认路径的 Steam.exe；请先在原容器中完成 Steam 安装。" }
                return
            }
            if steamLibraryPrewarm.phase(in: container) != nil || containerSignals[container.id]?.steamPID != nil {
                showRunningSteam(container)
            } else {
                beginLaunch(container: container, game: nil)
            }
        }
    }
    func launchGame(_ game: GameRecord) {
        guard let container = container(game.containerID) else { return }
        beginLaunch(container: container, game: game)
    }
    func dispatchLaunch(container: ContainerRecord, game: GameRecord?, activityID: UUID, owner: TaskOwner, runtimeEnvironment: [String: String] = [:]) {
        do {
            guard taskRegistry.owns(owner), owner.containerID == container.id, owner.id == activityID,
                  launchProgress[activityID]?.isPending == true else { return }
            let command = try SteamClientCommand.command(game.map { .game($0.appID) } ?? .open, in: container, requestID: activityID, requests: self.paths.requests)
            var environment = ProcessInfo.processInfo.environment
            environment.merge(runtimeEnvironment) { _, selected in selected }
            run(title: "启动 \(game?.name ?? "Steam")", containerID: container.id, owner: owner, executable: command.executable, arguments: command.arguments, environment: environment, success: "启动请求已发送，等待实际进程与窗口。", requested: true, activityID: activityID)
        } catch { failLaunch(activityID, reason: error.localizedDescription) }
    }
    func endManagedRuntime(_ container: ContainerRecord) {
        guard container.origin == .managed else { return }
        Task {
            await withMaintenance(in: container, unavailable: "请先完成当前环境的任务。", whilePrewarmed: true) { model, _ in
                let containers = model.state.containers
                let server = try await Task.detached(priority: .userInitiated) {
                    try RuntimeMaintenance.managedServer(in: container, among: containers)
                }.value
                guard Panels.confirm(title: "强制结束 \(container.name)？", message: "会关闭这个托管容器中的所有 Windows 程序，未保存的进度可能丢失。请先保存并退出游戏。其他容器不受影响。结束后才可切换图形预设。", action: "已保存，结束此环境") else { return }
                let currentContainers = model.state.containers
                try await Task.detached(priority: .userInitiated) {
                    try RuntimeMaintenance.endManagedRuntime(server, in: container, among: currentContainers)
                }.value
                let message = "已请求结束此托管环境。请以容器页的实时进程状态为准。"
                model.state.prependActivity(ActivityRecord(title: "结束托管环境", detail: message, state: .succeeded))
                model.save()
                model.notice = message
                Task { await model.refresh() }
            }
        }
    }
    func forgetContainer(_ container: ContainerRecord) {
        let unavailable = "请先结束此容器的运行任务，再移除记录。"
        Task {
            await withMaintenance(in: container, unavailable: unavailable) { model, _ in
                guard Panels.confirm(title: "从 Harbor 移除 \(container.name)？", message: "只移除列表记录和 Harbor 的应用入口、游戏预设、收藏、磁盘绑定。容器文件、应用、游戏和存档全部保留；之后可重新关联。", action: "移除记录，保留文件") else { return }
                try await Task.detached(priority: .userInitiated) {
                    try RuntimeMaintenance.requireIdle(container, message: unavailable)
                }.value
                guard model.editIndex({ $0.removeContainer(container.id) }) else { return }
                if case .steam = model.selectedCatalogID { model.selectedCatalogID = nil }
                model.notice = "记录已移除，原文件保留在原位置。"
                Task { await model.refresh() }
            }
        }
    }
    func bindDrive(container: ContainerRecord, letter: String, volume: MountedVolume) {
        guard canPersist else { return }
        guard let uuid = volume.uuid else { errorMessage = "无法读取卷标识，未建立自动恢复绑定。"; return }
        let binding = DriveBinding(containerID: container.id, letter: letter, volumeUUID: uuid, volumeName: volume.name)
        Task {
            let applied = await applyDriveBinding(binding, target: URL(fileURLWithPath: volume.path), verifyMountedVolume: true) {
                Panels.confirm(title: "绑定 \(letter.uppercased()): → \(volume.name)？", message: "保存磁盘唯一标识；重连或重新打开 Harbor 时自动补回缺失的盘符。不会替换已有映射、改写 Steam 库配置或停止程序。Steam 可能需要正常退出后重开，才能重新识别这个库。", action: "建立映射")
            }
            guard applied else { return }
            notice = "盘符已映射。是否登记为 Steam 游戏库，需要在 Wine Steam 内确认。"
            showBind = false
            await refresh()
        }
    }

    func applyDriveBinding(_ binding: DriveBinding, target: URL, verifyMountedVolume: Bool = false,
                           confirm: (() -> Bool)? = nil) async -> Bool {
        guard canPersist, let container = container(binding.containerID) else { return false }
        guard let owner = reserveMaintenance(in: container, whilePrewarmed: true, title: "建立盘符绑定") else {
            errorMessage = "请先完成当前环境的任务。"
            return false
        }
        defer { taskRegistry.release(owner) }
        guard confirm?() != false else { return false }
        do {
            try await Task.detached(priority: .userInitiated) {
                if verifyMountedVolume, DriveMapper.target(for: binding, volumes: VolumeScanner.mounted())?.path != target.standardizedFileURL.path {
                    throw HarborError.unavailable("磁盘挂载位置已改变，请重新选择磁盘。")
                }
                try DriveMapper.createMissingLink(container: container, letter: binding.letter, target: target, allowLinkedRepair: true) {
                    try RuntimeMaintenance.requireIdle(container, message: "请先退出此环境中的程序，再绑定盘符。")
                }
            }.value
        } catch { errorMessage = error.localizedDescription; return false }

        var binding = binding
        binding.letter = binding.letter.uppercased()
        let saved = editIndex { candidate in
            candidate.bindings.removeAll { $0.id == binding.id }
            candidate.bindings.append(binding)
        }
        // A matching link can already exist. Retrying the same binding is safe.
        if !saved {
            errorMessage = "盘符已映射，自动恢复绑定未保存。可以重试同一绑定。\n\(errorMessage ?? "")"
        }
        return saved
    }
    func repair(_ binding: DriveBinding) {
        guard let container = container(binding.containerID), state.bindings.contains(binding) else { return }
        let unavailable = "请先正常退出此环境中的 Steam 和其他 Windows 程序。"
        Task {
            await withMaintenance(in: container, unavailable: unavailable) { model, _ in
                let target = await Task.detached(priority: .userInitiated) {
                    DriveMapper.target(for: binding, volumes: VolumeScanner.mounted())
                }.value
                guard let target else {
                    throw HarborError.unavailable("没有发现该卷标识对应的磁盘，请先连接原磁盘。")
                }
                guard Panels.confirm(title: "恢复 \(binding.letter): 映射？", message: "按保存的卷标识将盘符固定到 \(target.path)，替换该盘符的链接并清除 Wine 的自动设备关联。", action: "恢复") else { return }
                try await Task.detached(priority: .userInitiated) {
                    let volumes = VolumeScanner.mounted()
                    guard DriveMapper.target(for: binding, volumes: volumes) == target else {
                        throw HarborError.unavailable("磁盘挂载位置已改变，请重新确认。")
                    }
                    try DriveMapper.repairBinding(binding, container: container, volumes: volumes) {
                        try RuntimeMaintenance.requireIdle(container, message: unavailable)
                    }
                }.value
                model.notice = "盘符已恢复。重新打开 Steam 后可查看游戏库。"
                Task { await model.refresh() }
            }
        }
    }

    @discardableResult
    func run(title: String, containerID: UUID?, owner: TaskOwner? = nil, executable: String, arguments: [String],
             environment: [String: String]? = nil, success: String, requested: Bool = false, activityID: UUID? = nil) -> Bool {
        guard let work = owner ?? reserveTask(in: containerID, title: title),
              work.containerID == containerID, taskRegistry.owns(work) else {
            errorMessage = "请等待当前环境任务结束。"
            return false
        }
        defer { if owner == nil { taskRegistry.release(work) } }
        guard taskRegistry.canSpawn(for: work, activityID: activityID) else {
            errorMessage = "此环境已有子任务。"
            return false
        }

        let id = state.beginTaskActivity(title: title, reusing: activityID)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        var requestOutput: FileHandle?
        defer { try? requestOutput?.close() }

        do {
            // Normal launches may leave the wrapper process alive after a window
            // appears. LaunchProgress owns the pending lock for those requests.
            let locksScope = !requested || owner == nil || launchProgress[id]?.isInstaller == true
            guard taskRegistry.attach(process, activityID: id, title: title, locksScope: locksScope, to: work) else {
                throw HarborError.unavailable("此环境已有子任务。")
            }
            save()
            let cacheUse = environment?["HARBOR_CACHE_DIR"] == nil ? nil : try storage.acquireCacheUse()
            if requested {
                let logs = store.root.appendingPathComponent("Logs")
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                let log = logs.appendingPathComponent("\(id.uuidString).log")
                FileManager.default.createFile(atPath: log.path, contents: nil)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
                requestOutput = try FileHandle(forWritingTo: log)
                process.standardOutput = requestOutput
                process.standardError = requestOutput
            } else {
                process.standardOutput = pipe
                process.standardError = pipe
                pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                    let text = LogRedactor.redact(String(decoding: data, as: UTF8.self))
                    Task { @MainActor in self?.appendLog(text, id: id, owner: work) }
                }
            }
            process.terminationHandler = { [weak self, cacheUse] stopped in
                withExtendedLifetime(cacheUse) {}
                Task { @MainActor in
                    guard let self, self.taskRegistry.detach(stopped, activityID: id, from: work) else { return }
                    let status = stopped.terminationStatus
                    self.recordProcessExit(status, id: id, usesExistingActivity: activityID != nil,
                                           requested: requested, success: success)
                    self.save()
                    await self.refresh()
                    self.logger.info("Task completed with exit \(status)")
                }
            }
            try process.run()
            logger.info("Task started: \(title, privacy: .public)")
            if requested {
                if let index = state.activity.firstIndex(where: { $0.id == id }) {
                    state.activity[index].markRequestSubmitted()
                }
                if activityID == nil { notice = success; if let index = state.activity.firstIndex(where: { $0.id == id }) { state.activity[index].detail = success } }
                if let entry = launchProgress[id]?.catalogID {
                    editIndex { state in
                        if state.lastLaunchedAt == nil { state.lastLaunchedAt = [:] }
                        state.lastLaunchedAt?[entry.catalogKey] = Date()
                    }
                } else {
                    save()
                }
                Task { await self.syncObservations() }
            }
            return true
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            _ = taskRegistry.detach(process, activityID: id, from: work)
            errorMessage = error.localizedDescription
            recordTaskFailure(id, reason: error.localizedDescription)
            if activityID != nil { failLaunch(id, reason: error.localizedDescription) }
            save()
            return false
        }
    }

    private func recordProcessExit(_ status: Int32, id: UUID, usesExistingActivity: Bool,
                                   requested: Bool, success: String) {
        if usesExistingActivity, let progress = launchProgress[id] {
            if let reason = progress.launcherExitFailure(status) { failLaunch(id, reason: reason) }
            return
        }
        guard let index = state.activity.firstIndex(where: { $0.id == id }) else { return }
        if !usesExistingActivity {
            state.activity[index].recordTaskExit(status, requested: requested, success: success)
        } else if status != 0, state.activity[index].state == .requested {
            state.activity[index].state = .failed
            state.activity[index].detail = "启动器返回错误（\(status)）"
        }
    }

    private func recordTaskFailure(_ id: UUID, reason: String) {
        guard let index = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[index].state = .failed
        state.activity[index].detail = reason
    }

    private func appendLog(_ text: String, id: UUID, owner: TaskOwner) {
        guard let index = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[index].log = String((state.activity[index].log + text).suffix(24_000))
        guard var presentation = taskRegistry.presentation(for: id) else { return }
        if text.contains("下载官方文件") { presentation.progress = nil }
        if let pattern = try? NSRegularExpression(pattern: #"(\d{1,3}(?:\.\d+)?)%"#),
           let match = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
           let range = Range(match.range(at: 1), in: text), let percent = Double(text[range]), percent <= 100 {
            presentation.progress = percent / 100
            presentation.stage = String(format: "正在下载当前组件 · %.1f%%", percent)
        } else if let last = text.components(separatedBy: .newlines).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                  last.count < 160, !last.contains("###") {
            presentation.stage = last
            presentation.progress = nil
        }
        taskRegistry.updatePresentation(presentation, for: id, owner: owner)
    }
    func exportDiagnostics() {
        let version = AppPaths.version
        let overview = "Harbor \(version) · 本地诊断\n系统：\(ProcessInfo.processInfo.operatingSystemVersionString)\n容器：\(state.containers.count) · 游戏记录：\(games.count) · 已安装：\(readyCount) · 离线：\(offlineCount)\n"
        let containers = state.containers.map { "\($0.name) | \($0.displayOrigin) | \(Format.path($0.wrapperPath))" }.joined(separator: "\n")
        let tasks = state.activity.prefix(15).map { "\n\($0.title) [\($0.state.rawValue)]\n\($0.detail)\n\($0.log)" }.joined(separator: "\n")
        do { try Panels.exportText(LogRedactor.redact(overview + containers + "\n" + warnings.joined(separator: "\n") + tasks)) }
        catch { errorMessage = error.localizedDescription }
    }
    func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
}
