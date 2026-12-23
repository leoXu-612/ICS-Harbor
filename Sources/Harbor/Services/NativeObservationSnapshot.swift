import Foundation
import HarborCore

/// Strict process evidence and best-effort window metadata for one observation tick.
/// Actions need fresh evidence.
struct NativeObservationSnapshot: Sendable {
    let sampledAt: Date
    let entries: [ProcessEntry]
    let largeOnScreenWindowPIDs: Set<Int32>
    let allWindowPIDs: Set<Int32>

    static func capture() throws -> NativeObservationSnapshot {
        try capture(readEntries: ProcessProbe.strictEntries, readWindowRows: NativeWindowEvidence.windowRows(in:))
    }

    static func capture(readEntries: () throws -> [ProcessEntry],
                        readWindowRows: (NativeWindowEvidence.Scope) -> [[String: Any]]?) throws -> NativeObservationSnapshot {
        // Record the start of enumeration so later PID checks can reject replacements.
        let sampledAt = Date()
        let entries = try readEntries()
        let owners = NativeWindowEvidence.ownerPIDsByScope(rows: readWindowRows(.all) ?? [])
        return NativeObservationSnapshot(sampledAt: sampledAt, entries: entries,
                                         largeOnScreenWindowPIDs: owners.largeOnScreen, allWindowPIDs: owners.all)
    }
}
