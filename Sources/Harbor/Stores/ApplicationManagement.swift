import Foundation
import HarborCore

extension AppModel {
    var applications: [WindowsApplication] { state.applications ?? [] }
    func addApplication() { editingApplication = nil; showAddApplication = true }
    func editApplication(_ app: WindowsApplication) { editingApplication = app; showAddApplication = true }
    @discardableResult func saveApplication(_ app: WindowsApplication, replacing expected: WindowsApplication? = nil) async -> Bool {
        guard canPersist, let container = container(app.containerID),
              pendingApplicationSaves.insert(app.id).inserted else { return false }
        defer { pendingApplicationSaves.remove(app.id) }
        do {
            try await Task.detached(priority: .userInitiated) {
                try WindowsCommand.validate(app, container: container)
            }.value
        } catch { errorMessage = error.localizedDescription; return false }
        let saved = await editIndex { candidate in
            var values = candidate.applications ?? []
            let index = values.firstIndex { $0.id == app.id }
            guard candidate.containers.contains(container), index.map({ values[$0] }) == expected else {
                throw HarborError.unavailable("应用入口或运行环境已改变，请重新打开后再保存。")
            }
            if expected?.containerID != app.containerID || expected?.executablePath != app.executablePath {
                guard !values.contains(where: {
                    $0.id != app.id && $0.containerID == app.containerID && $0.executablePath == app.executablePath
                }) else { throw HarborError.invalid("此环境中已经添加了这个 EXE，请编辑现有入口。") }
            }
            if let index { values[index] = app }
            else { values.append(app) }
            candidate.applications = values
        }
        guard saved else { return false }
        navigate(.library, selecting: .local(app.id))
        notice = "已保存应用入口，未复制或移动程序文件。"
        return true
    }
    func forgetApplication(_ app: WindowsApplication) async {
        guard Panels.confirm(title: "移除 \(app.name) 的入口？", message: "只移除 Harbor 中的启动记录，程序、文档与设置全部保留。这不是卸载。", action: "移除入口") else { return }
        guard await editIndex({ candidate in
            guard candidate.applications?.contains(app) == true else {
                throw HarborError.unavailable("应用入口已改变，请重新选择。")
            }
            candidate.removeApplication(app)
        }) else { return }
        if selectedCatalogID == .local(app.id) { selectedCatalogID = nil }
    }
    func applicationProgress(_ app: WindowsApplication) -> LaunchProgress? {
        launchProgress.values.filter { $0.applicationID == app.id }.max { $0.startedAt < $1.startedAt }
    }
    func launchApplication(_ app: WindowsApplication, catalogAdmission: CatalogLaunchAdmission? = nil) {
        guard let container = container(app.containerID) else { return }
        beginStandalone(container: container, app: app, installerURL: nil, catalogAdmission: catalogAdmission)
    }
    func installApplication(_ url: URL, container: ContainerRecord) {
        beginStandalone(container: container, app: nil, installerURL: url)
    }
    private func beginStandalone(container: ContainerRecord, app: WindowsApplication?, installerURL: URL?,
                                 catalogAdmission: CatalogLaunchAdmission? = nil) {
        guard self.container(container.id) == container else { return }
        if let pending = pendingLaunch(in: container.id) { presentProgress(pending.id); return }
        let installing = installerURL != nil
        let catalogRecord = app.map(CatalogRecord.local)
        guard let file = installerURL ?? app.map({ URL(fileURLWithPath: $0.executablePath) }),
              catalogRecord.map(stillRegistered) != false else { return }
        let record = ActivityRecord(title: (installing ? "安装 · " : "启动 · ") + (app?.name ?? file.lastPathComponent), detail: "正在检查文件与运行环境", state: .requested)
        guard let owner = reserveTask(in: container.id, id: record.id, title: record.title) else {
            errorMessage = "请等待组件准备任务完成。"; return
        }
        var progress = LaunchProgress(id: record.id, containerID: container.id, appID: nil, title: app?.name ?? file.lastPathComponent)
        progress.standalone = true; progress.installer = installing; progress.applicationID = app?.id
        registerLaunch(progress, for: record, showProgress: true)
        save()
        let requests = self.paths.requests, backups = self.paths.backups
        let startedAt = progress.startedAt
        let result = requests.appendingPathComponent(record.id.uuidString + ".exit")
        Task {
            defer { taskRegistry.release(owner) }
            @MainActor func checkRequest() throws {
                guard self.launchRequestIsCurrent(owner, container: container, record: catalogRecord, admission: catalogAdmission) else {
                    throw HarborError.unavailable("启动目标或运行环境已改变，请重新选择。")
                }
            }
            do {
                let (executable, working, probeTarget, evidence) = try await Task.detached(priority: .userInitiated) {
                    () -> (String, String, LaunchProbeTarget, LaunchEvidence?) in
                    try LaunchPolicy.validateStandaloneRuntime(container, installing: installing)
                    if installing {
                        guard RuntimeControl.hasManagedOwnership(container) else {
                            throw HarborError.protected("安装新软件请使用 Harbor 托管环境，避免改动关联游戏容器。已安装的 EXE 可以只导入启动入口。")
                        }
                    } else if let app {
                        guard app.containerID == container.id, !app.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw HarborError.invalid("应用名称或所属环境无效。")
                        }
                        var directory: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: app.workingDirectory, isDirectory: &directory), directory.boolValue else {
                            throw HarborError.unavailable("工作目录不存在或磁盘未连接。")
                        }
                    }
                    try WindowsCommand.validateFile(file, installer: installing)
                    let executable = try WindowsCommand.windowsPath(file, container: container)
                    guard executable.lowercased() != WrapperLayout.windowsSteamExecutable.lowercased() else { throw HarborError.invalid("Steam 请从「来源 → Steam → 接入设置」启动，以保留游戏库冲突检查和连接状态。") }
                    let working = try WindowsCommand.windowsPath(URL(fileURLWithPath: app?.workingDirectory ?? file.deletingLastPathComponent().path), container: container)
                    let process = installing && file.pathExtension.lowercased() == "msi" ? #"C:\windows\system32\msiexec.exe"# : executable
                    let target = LaunchProbeTarget(container: container, game: nil, since: startedAt, executable: process)
                    if installing { return (executable, working, target, nil) }
                    let evidence = try Self.observeLaunch(target, id: record.id, admission: catalogAdmission)
                    return (executable, working, target, evidence)
                }.value
                try checkRequest()
                self.launchProgress[record.id]?.checkedFiles(at: Date())
                if let evidence, evidence.gamePID != nil {
                    self.launchTargets[record.id] = probeTarget
                    self.launchProgress[record.id]?.observe(evidence, at: Date())
                    self.saveLaunchSnapshot(record.id)
                    self.focusLaunch(record.id)
                    return
                }
                let launcher = try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
                    let script = requests.appendingPathComponent(record.id.uuidString + ".cmd")
                    let resultPath = try WindowsCommand.windowsPath(result, container: container)
                    let text = try WindowsCommand.batch(executable: executable, workingDirectory: working, arguments: app?.arguments ?? [], installer: installing, resultPath: resultPath)
                    if installing {
                        try RuntimeMaintenance.requireIdle(container, message: "安装前请先保存并退出这个环境中的 Windows 程序。Harbor 不会为安装而关闭它们。")
                    }
                    try RuntimeMaintenance.applyGraphics(.init(), container: container, backupRoot: backups)
                    return try WindowsCommand.writeLaunchRequest(text, to: script)
                }.value
                try checkRequest()
                var pollingTarget = probeTarget
                pollingTarget.completionPath = result.path
                self.saveLaunchSnapshot(record.id)
                await self.run(title: record.title, containerID: container.id, owner: owner, executable: container.launcher,
                               arguments: ["WSS-installer", launcher.path], success: "请求已发送；等待实际 Windows 进程与窗口。",
                               requested: true, activityID: record.id, launchTarget: pollingTarget, authorized: {
                    self.launchRequestIsCurrent(owner, container: container, record: catalogRecord, admission: catalogAdmission)
                })
            } catch {
                guard self.launchProgress[record.id]?.isPending == true else { return }
                self.failLaunch(record.id, reason: error.localizedDescription)
            }
        }
    }
}
