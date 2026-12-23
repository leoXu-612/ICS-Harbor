import Foundation
import HarborCore

enum CatalogProcessProbe {
    /// Supply the full catalog and ALL registered containers, even those with
    /// no catalog rows. Global enumeration failure throws. A missing key means
    /// no observed process; [] means uncertain; only a singleton identifies a
    /// close target. Re-sample and compare PID, executable and start before use.
    static func snapshot(games: [GameRecord], applications: [WindowsApplication],
                         containers: [ContainerRecord]) throws -> [String: [CatalogLiveProcess]] {
        guard !games.isEmpty || !applications.isEmpty else { return [:] }
        let matcher = CatalogProcessMatcher(games: games, applications: applications, containers: containers)
        let began = Date()
        let entries = try ProcessProbe.strictEntries()
        // Include minimized/off-Space windows. Window metadata only annotates candidates.
        let windows = NativeWindowEvidence.ownerPIDs(in: .all)
        return match(matcher, entries: entries, windows: windows, began: began)
    }

    static func snapshot(games: [GameRecord], applications: [WindowsApplication],
                         containers: [ContainerRecord], snapshot: NativeObservationSnapshot) -> [String: [CatalogLiveProcess]] {
        guard !games.isEmpty || !applications.isEmpty else { return [:] }
        let matcher = CatalogProcessMatcher(games: games, applications: applications, containers: containers)
        return match(matcher, entries: snapshot.entries, windows: snapshot.allWindowPIDs, began: snapshot.sampledAt)
    }

    private static func match(_ matcher: CatalogProcessMatcher, entries: [ProcessEntry],
                              windows: Set<Int32>, began: Date) -> [String: [CatalogLiveProcess]] {
        matcher.match(entries, windowPIDs: windows) { pid in
            guard let path = NativeProcessEvidence.executablePath(pid),
                  let birth = NativeProcessEvidence.startTime(pid),
                  birth.seconds > 0, birth.microseconds < 1_000_000 else { return nil }
            let start = Date(timeIntervalSince1970: Double(birth.seconds) + Double(birth.microseconds) / 1_000_000)
            // A replacement PID cannot inherit the comm read by ps. A process
            // born during this sample can safely be identified on the next one.
            guard start < began else { return nil }
            return (path, start)
        }
    }
}
