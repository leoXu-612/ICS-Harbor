import Foundation

public struct SteamProcessIdentity: Hashable, Sendable {
    public let pid: Int32
    public let startedAt: Date

    public init(pid: Int32, startedAt: Date) {
        self.pid = pid
        self.startedAt = startedAt
    }
}

public enum SteamClientObservation: Equatable, Sendable {
    case running(SteamProcessIdentity), absent, inconclusive
}

public struct SteamExitWatch {
    public private(set) var latest: Date?
    public private(set) var client: SteamProcessIdentity?
    public private(set) var cleanupCutoff: Date?
    private var lastSeen: Date?

    public init() {}

    /// The last time Steam was observed is a ceiling for residual process birth times.
    /// An unknown sample or a replacement client never counts as an exit.
    @discardableResult
    public mutating func observe(_ observation: SteamClientObservation, at sampledAt: Date) -> Date? {
        guard latest.map({ $0 < sampledAt }) ?? true else { return nil }
        latest = sampledAt
        switch observation {
        case .running(let identity):
            client = identity
            cleanupCutoff = nil
            lastSeen = sampledAt
        case .absent:
            let cutoff = lastSeen
            if let cutoff { cleanupCutoff = cutoff }
            client = nil
            lastSeen = nil
            return cutoff
        case .inconclusive:
            break
        }
        return nil
    }
}

public enum SteamResidualSnapshot: Equatable, Sendable {
    case idle(Set<SteamProcessIdentity>), busy, inconclusive, superseded
}

public enum SteamResidualResult: Equatable, Sendable {
    case none, cleared(Int), skipped, incomplete(Int)
}

public enum SteamResidualSignal: Equatable, Sendable {
    case terminate, kill
}

public enum SteamResidualCleanup {
    public static func run(before cutoff: Date, inspect: () async -> SteamResidualSnapshot,
                           signal: (SteamProcessIdentity, SteamResidualSignal) async -> Bool,
                           verifyGone: (SteamProcessIdentity) -> Bool,
                           wait: (Duration) async -> Void) async -> SteamResidualResult {
        await wait(.seconds(2))
        // The wrapper and Wine can still be shutting down after Steam leaves.
        for retry in 0...5 {
            switch await inspect() {
            case .idle(let candidates):
                guard candidates.allSatisfy({ $0.startedAt < cutoff }) else { return .skipped }
                guard !candidates.isEmpty else { return .none }
                return await clear(candidates, inspect: inspect, signal: signal, verifyGone: verifyGone, wait: wait)
            case .superseded:
                return .skipped
            case .busy, .inconclusive:
                if retry < 5 { await wait(.seconds(1)) }
            }
        }
        return .skipped
    }

    private static func clear(_ candidates: Set<SteamProcessIdentity>,
                              inspect: () async -> SteamResidualSnapshot,
                              signal: (SteamProcessIdentity, SteamResidualSignal) async -> Bool,
                              verifyGone: (SteamProcessIdentity) -> Bool,
                              wait: (Duration) async -> Void) async -> SteamResidualResult {
        // Freeze the first confirmed set. Never adopt a later arrival or escalate
        // a PID whose original identity did not receive TERM.
        var eligible = candidates
        for stage in [SteamResidualSignal.terminate, .kill] {
            var signaled = Set<SteamProcessIdentity>()
            var interrupted = false
            for candidate in eligible.sorted(by: { $0.pid < $1.pid }) where !verifyGone(candidate) {
                guard case .idle(let current) = await inspect(), current.isSubset(of: candidates) else {
                    interrupted = true
                    break
                }
                if current.contains(candidate), await signal(candidate, stage) { signaled.insert(candidate) }
            }
            guard !signaled.isEmpty else { break }
            await wait(.seconds(1))
            if interrupted { break }
            eligible = signaled
        }
        let remaining = candidates.filter { !verifyGone($0) }.count
        return remaining == 0 ? .cleared(candidates.count) : .incomplete(remaining)
    }
}
