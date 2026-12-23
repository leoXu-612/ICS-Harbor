import AppKit
import Foundation
import HarborCore
import Observation

enum PollingPolicy {
    static let highFrequencyKey = "alwaysSyncFrequently"

    static func interval(foreground: Bool, pending: Bool, running: Bool, highFrequency: Bool) -> Int? {
        if highFrequency || pending { return 2 }
        if !foreground { return running ? 30 : nil }
        return running ? 6 : 18
    }
}

@MainActor final class ObservationPolling {
    var enabled = false
    var foreground = false
    var scheduledInterval: Int?
    var timer: Task<Void, Never>?
    var sampling: Task<Void, Never>?
    var directoryRefresh: Task<Void, Never>?
    var refreshAgain = false
    var lastDirectoryScan: Date?
    var latestSnapshot: NativeObservationSnapshot?
    var steamSamples: [UUID: (date: Date, observation: SteamClientObservation)] = [:]
    var directoryDates: [String: Date] = [:]
    var observers: [NSObjectProtocol] = []

    deinit {
        timer?.cancel()
        sampling?.cancel()
        directoryRefresh?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

extension AppModel {
    func startObservationPolling() {
        polling.enabled = true
        polling.foreground = isVisibleAndActive
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didChangeOcclusionStateNotification] {
            polling.observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateForegroundState() }
            })
        }
        polling.observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedulePoll() }
        })
        trackPollingInputs()
    }

    private var isVisibleAndActive: Bool {
        guard let app = NSApp else { return false }
        return app.isActive && !app.isHidden && app.occlusionState.contains(.visible)
    }

    private func updateForegroundState() {
        let active = isVisibleAndActive
        guard polling.foreground != active else { return }
        polling.foreground = active
        schedulePoll()
        if active {
            Task {
                if polling.lastDirectoryScan.map({ Date().timeIntervalSince($0) > 60 }) == true {
                    await refresh(silent: true)
                } else {
                    await syncObservations()
                }
            }
        }
    }

    private var pollInterval: Int? {
        let pending = pendingLaunchCount > 0 || steamLibraryPrewarm.isPreparing || !steamPowerRequests.isEmpty || !catalogRequests.isEmpty
        let running = steamLibraryPrewarm.isActive || !busy.isEmpty || !liveCatalogProcesses.isEmpty || containerSignals.values.contains { $0.steamPID != nil }
            || launchProgress.values.contains { $0.isObservedRunning && launchTargets[$0.id] != nil }
        return PollingPolicy.interval(foreground: polling.foreground, pending: pending, running: running,
                                      highFrequency: UserDefaults.standard.bool(forKey: PollingPolicy.highFrequencyKey))
    }

    private func trackPollingInputs() {
        withObservationTracking {
            _ = pollInterval
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.trackPollingInputs()
            }
        }
        schedulePoll()
    }

    private func schedulePoll() {
        guard polling.enabled else { return }
        let interval = pollInterval
        if polling.scheduledInterval == interval, polling.timer != nil { return }
        polling.timer?.cancel()
        polling.scheduledInterval = interval
        guard let interval else { polling.timer = nil; return }
        polling.timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard let self else { return }
            await self.periodicObservation()
            guard !Task.isCancelled else { return }
            self.polling.timer = nil
            self.schedulePoll()
        }
    }

    private func periodicObservation() async {
        if polling.foreground, polling.lastDirectoryScan != nil, polling.directoryRefresh == nil {
            let containers = state.containers, libraries = libraries
            let dates = await Task.detached(priority: .utility) {
                Self.catalogFileDates(containers: containers, libraries: libraries)
            }.value
            if polling.foreground, dates != polling.directoryDates {
                await refresh(silent: true)
                return
            }
        }
        await syncObservations()
    }

    nonisolated static func catalogFileDates(containers: [ContainerRecord], libraries: [LibraryRecord]) -> [String: Date] {
        var paths = Set(containers.map { $0.steamRoot + "/steamapps/libraryfolders.vdf" })
        paths.insert(NSHomeDirectory() + "/Library/Application Support/Steam/steamapps/libraryfolders.vdf")
        for library in libraries where library.isOnline {
            if let path = library.unixPath { paths.insert(path + "/steamapps") }
        }
        var dates: [String: Date] = [:]
        for path in paths {
            dates[path] = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        return dates
    }

    func syncObservations() async {
        if let ongoing = polling.sampling { await ongoing.value; return }
        let task = Task { await sampleObservations() }
        polling.sampling = task
        await task.value
        polling.sampling = nil
    }

    private func sampleObservations() async {
        let containers = state.containers, games = games, apps = applications
        var targets = launchTargets
        for container in containers {
            targets[container.id] = LaunchProbeTarget(container: container, game: nil, since: Date())
        }
        let captured = targets
        let exitTargets = containers.filter {
            runtime[$0.id]?.hasSteam == true || containerSignals[$0.id]?.steamPID != nil || steamExitWatches[$0.id]?.client != nil || steamPowerRequests[$0.id] != nil
        }
        catalogScanID &+= 1
        let generation = catalogScanID
        do {
            let (snapshot, signals, clients, processes, occupied) = try await Task.detached(priority: .utility) {
                let snapshot = try NativeObservationSnapshot.capture()
                let signals = LaunchProbe.sample(captured, snapshot: snapshot)
                let clients = SteamExitProbe.clients(in: exitTargets, containers: containers, snapshot: snapshot)
                let processes = CatalogProcessProbe.snapshot(games: games, applications: apps, containers: containers, snapshot: snapshot)
                let occupied = Set(containers.filter { ProcessProbe.isBusy($0, entries: snapshot.entries) }.map(\.id))
                return (snapshot, signals, clients, processes, occupied)
            }.value
            guard state.containers == containers else { return }
            let date = snapshot.sampledAt
            polling.latestSnapshot = snapshot
            polling.steamSamples = clients.mapValues { (date, $0) }
            if busy != occupied { busy = occupied }
            publishLaunchObservations(signals, targets: captured, sampledAt: date)
            publishSteamObservations(clients, targets: exitTargets, sampledAt: date)
            if generation == catalogScanID, self.games == games, applications == apps {
                if liveCatalogProcesses != processes { liveCatalogProcesses = processes }
                if !catalogSnapshotReady { catalogSnapshotReady = true }
            }
        } catch {
            polling.latestSnapshot = nil
            polling.steamSamples = [:]
            if generation == catalogScanID, catalogSnapshotReady { catalogSnapshotReady = false }
        }
    }
}
