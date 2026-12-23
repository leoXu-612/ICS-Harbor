import Foundation
import HarborCore

extension AppModel {
    func refresh(silent: Bool = false) async {
        if !silent, !isRefreshing { isRefreshing = true }
        if let ongoing = polling.directoryRefresh {
            polling.refreshAgain = true
            await ongoing.value
            return
        }
        let task = Task {
            repeat {
                polling.refreshAgain = false
                await scanDirectory(silent: !isRefreshing)
            } while polling.refreshAgain
            polling.directoryRefresh = nil
            if isRefreshing { isRefreshing = false }
        }
        polling.directoryRefresh = task
        await task.value
    }

    private func scanDirectory(silent: Bool) async {
        let containers = state.containers, bindings = state.bindings, backups = self.paths.backups
        let (info, authorized, renderers) = await Task.detached(priority: .utility) {
            let info = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, RuntimeInfo.read($0)) })
            let authorized = Set(containers.filter { RuntimeControl.isAuthorized($0, root: backups) }.map(\.id))
            var renderers: [UUID: String] = [:]
            for container in containers where authorized.contains(container.id) {
                if let baseline = try? RuntimeControl.baseline(container, root: backups) {
                    renderers[container.id] = RuntimeControl.rendererName(baseline)
                }
            }
            return (info, authorized, renderers)
        }.value
        guard state.containers == containers else { polling.refreshAgain = true; return }
        let runtimeChanged = runtime != info || runtimeAuthorized != authorized
        if baselineRenderers != renderers { baselineRenderers = renderers }
        if runtime != info { runtime = info }
        if runtimeAuthorized != authorized { runtimeAuthorized = authorized }
        await syncObservations()
        let steam = containers.filter { $0.preparesSteam || info[$0.id]?.hasSteam == true }
        let volumes = await Task.detached(priority: .utility) { VolumeScanner.mounted() }.value
        let driveWarnings = await restoreDriveBindings(bindings, containers: containers, volumes: volumes)
        let result = await Task.detached(priority: .utility) {
            let snapshots = steam.map { SteamScanner.scan($0, bindings: bindings, volumes: volumes) }
            let libraries = snapshots.flatMap(\.libraries)
            let conflicts = SteamScanner.nativeLibraryConflicts(libraries)
            var warnings = snapshots.flatMap(\.warnings) + driveWarnings
            if !conflicts.isEmpty { warnings.append("检测到原生 Mac Steam 与 Wine 登记了同一游戏库。相关启动已阻止，请先分开库目录；不会自动删除或移动文件。") }
            return (games: snapshots.flatMap(\.games), libraries: libraries, warnings: warnings, conflicts: conflicts,
                    volumes: volumes, dates: Self.catalogFileDates(containers: containers, libraries: libraries))
        }.value
        guard state.containers == containers, state.bindings == bindings else { polling.refreshAgain = true; return }
        let changed = runtimeChanged || games != result.games || libraries != result.libraries || warnings != result.warnings
            || conflictingLibraries != result.conflicts || self.volumes != result.volumes
        let catalogChanged = games != result.games
        if catalogChanged {
            games = result.games
            if catalogSnapshotReady { catalogSnapshotReady = false }
        }
        if libraries != result.libraries { libraries = result.libraries }
        if warnings != result.warnings { warnings = result.warnings }
        if conflictingLibraries != result.conflicts { conflictingLibraries = result.conflicts }
        if self.volumes != result.volumes { self.volumes = result.volumes }
        polling.directoryDates = result.dates
        polling.lastDirectoryScan = Date()
        if changed || !silent { lastRefreshedAt = polling.lastDirectoryScan }
        if catalogChanged, let snapshot = polling.latestSnapshot {
            catalogScanID &+= 1
            let generation = catalogScanID, apps = applications
            let processes = await Task.detached(priority: .utility) {
                CatalogProcessProbe.snapshot(games: result.games, applications: apps, containers: containers, snapshot: snapshot)
            }.value
            guard generation == catalogScanID, containers == state.containers, apps == applications else { return }
            if liveCatalogProcesses != processes { liveCatalogProcesses = processes }
            if !catalogSnapshotReady { catalogSnapshotReady = true }
        }
    }
}
