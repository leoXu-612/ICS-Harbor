import Foundation
import HarborCore

extension AppModel {
    var applications: [WindowsApplication] { state.applications ?? [] }
    func addApplication() { editingApplication = nil; showAddApplication = true }
    func editApplication(_ app: WindowsApplication) { editingApplication = app; showAddApplication = true }
    @discardableResult func saveApplication(_ app: WindowsApplication) -> Bool {
        guard let container = container(app.containerID) else { return false }
        do {
            try WindowsCommand.validate(app, container: container)
            var values = applications
            if let index = values.firstIndex(where: { $0.id == app.id }) { values[index] = app }
            else {
                guard !values.contains(where: { $0.containerID == app.containerID && $0.executablePath == app.executablePath }) else { throw HarborError.invalid("此环境中已经添加了这个 EXE，请编辑现有入口。") }
                values.append(app)
            }
            guard editIndex({ $0.applications = values }) else { return false }
            navigate(.library, selecting: .local(app.id))
            notice = "已保存应用入口，未复制或移动程序文件。"; return true
        } catch { errorMessage = error.localizedDescription; return false }
    }
    func forgetApplication(_ app: WindowsApplication) {
        guard Panels.confirm(title: "移除 \(app.name) 的入口？", message: "只移除 Harbor 中的启动记录，程序、文档与设置全部保留。这不是卸载。", action: "移除入口") else { return }
        guard editIndex({ $0.removeApplication(app) }) else { return }
        if case .local = selectedCatalogID { selectedCatalogID = nil }
    }
    func applicationProgress(_ app: WindowsApplication) -> LaunchProgress? {
        launchProgress.values.filter { $0.applicationID == app.id }.max { $0.startedAt < $1.startedAt }
    }
    func launchApplication(_ app: WindowsApplication) {
        guard let container = container(app.containerID) else { return }
        beginStandalone(container: container, app: app, installerURL: nil)
    }
    func installApplication(_ url: URL, container: ContainerRecord) {
        beginStandalone(container: container, app: nil, installerURL: url)
    }
    private func beginStandalone(container: ContainerRecord, app: WindowsApplication?, installerURL: URL?) {
        guard !isWorking(in: container.id), self.container(container.id) == container, steamPowerRequests[container.id] == nil else { errorMessage = "请等待组件准备任务完成。"; return }
        if let pending = pendingLaunch(in: container.id) { presentProgress(pending.id); return }
        let installing = installerURL != nil
        let file = installerURL ?? URL(fileURLWithPath: app!.executablePath)
        let record = ActivityRecord(title: (installing ? "安装 · " : "启动 · ") + (app?.name ?? file.lastPathComponent), detail: "正在检查文件与运行环境", state: .requested)
        var progress = LaunchProgress(id: record.id, containerID: container.id, appID: nil, title: app?.name ?? file.lastPathComponent)
        progress.standalone = true; progress.installer = installing; progress.applicationID = app?.id
        registerLaunch(progress, for: record, showProgress: true)
        save()
        let requests = AppPaths.requests, backups = AppPaths.backups
        maintenanceOwners.insert(container.id)
        Task {
            let plan = await Task.detached(priority: .userInitiated) { () -> Result<(URL, URL, String), Error> in
                do {
                    try LaunchPolicy.validateStandaloneRuntime(container, installing: installing)
                    if installing {
                        guard RuntimeControl.hasManagedOwnership(container) else {
                            throw HarborError.protected("安装新软件请使用 Harbor 托管环境，避免改动关联游戏容器。已安装的 EXE 可以只导入启动入口。")
                        }
                        try WindowsCommand.validateFile(file, installer: true)
                    } else if let app { try WindowsCommand.validate(app, container: container) }
                    let executable = try WindowsCommand.windowsPath(file, container: container)
                    guard executable.lowercased() != WrapperLayout.windowsSteamExecutable.lowercased() else { throw HarborError.invalid("Steam 请从「来源 → Steam → 接入设置」启动，以保留游戏库冲突检查和连接状态。") }
                    let working = try WindowsCommand.windowsPath(URL(fileURLWithPath: app?.workingDirectory ?? file.deletingLastPathComponent().path), container: container)
                    try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
                    let script = requests.appendingPathComponent(record.id.uuidString + ".cmd")
                    let result = requests.appendingPathComponent(record.id.uuidString + ".exit")
                    let resultPath = try WindowsCommand.windowsPath(result, container: container)
                    let text = try WindowsCommand.batch(executable: executable, workingDirectory: working, arguments: app?.arguments ?? [], installer: installing, resultPath: resultPath)
                    if installing {
                        try RuntimeMaintenance.requireIdle(container, message: "安装前请先保存并退出这个环境中的 Windows 程序。Harbor 不会为安装而关闭它们。")
                    }
                    try RuntimeMaintenance.applyGraphics(.init(), container: container, backupRoot: backups)
                    let launcher = try WindowsCommand.writeLaunchRequest(text, to: script)
                    return .success((launcher, result, installing && file.pathExtension.lowercased() == "msi" ? "C:\\windows\\system32\\msiexec.exe" : executable))
                } catch { return .failure(error) }
            }.value
            maintenanceOwners.remove(container.id)
            guard self.launchProgress[record.id]?.isPending == true else { return }
            switch plan {
            case .failure(let error): self.failLaunch(record.id, reason: error.localizedDescription)
            case .success(let (script, result, executable)):
                self.launchProgress[record.id]?.checkedFiles(at: Date())
                let probeTarget = LaunchProbeTarget(container: container, game: nil, since: progress.startedAt, executable: executable)
                let observed = await Task.detached { LaunchProbe.sample([record.id: probeTarget]) }.value
                guard let action = self.launchProgress[record.id]?.actionAfterStandaloneProbe(observed[record.id], isWorking: self.isWorking(in: container.id)) else { return }
                if case .refuseDispatch = action {
                    let reason = "请等待当前任务结束。"
                    self.failLaunch(record.id, reason: reason)
                    self.errorMessage = reason
                    return
                }

                var pollingTarget = probeTarget
                pollingTarget.completionPath = result.path
                self.launchTargets[record.id] = pollingTarget
                if case .focusExisting(let evidence) = action {
                    self.launchProgress[record.id]?.observe(evidence, at: Date())
                    self.saveLaunchSnapshot(record.id)
                    self.focusLaunch(record.id)
                    return
                }
                self.saveLaunchSnapshot(record.id)
                self.run(title: record.title, executable: container.launcher, arguments: ["WSS-installer", script.path], success: "请求已发送；等待实际 Windows 进程与窗口。", requested: true, activityID: record.id)
            }
        }
    }
}
