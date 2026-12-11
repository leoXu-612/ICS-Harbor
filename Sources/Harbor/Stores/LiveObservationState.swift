import Foundation
import Observation
import HarborCore

@MainActor @Observable final class LiveObservationState {
    var busy: Set<UUID> = []
    var isRefreshing = false
    var liveCatalogProcesses: [String: [CatalogLiveProcess]] = [:]
    var catalogSnapshotReady = false
    var catalogRequests: [String: CatalogQuickAction] = [:]
    var launchProgress: [UUID: LaunchProgress] = [:]
    var steamPowerRequests: [UUID: Bool] = [:]
    var containerSignals: [UUID: LaunchEvidence] = [:]
}
