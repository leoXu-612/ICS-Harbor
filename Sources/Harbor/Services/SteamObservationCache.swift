import Darwin
import Foundation
import HarborCore
import os

/// Retains parsed signals only. Steam log text can contain credentials.
final class SteamObservationCache: Sendable {
    private enum Signal: Hashable, Sendable {
        case connection(since: Date)
        case diskFailure(appID: String, since: Date)
        case transfer
    }

    private struct Key: Hashable, Sendable {
        let path: String
        let signal: Signal
    }

    private struct Stamp: Equatable, Sendable {
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
        let device: dev_t
        let inode: ino_t

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            device = info.st_dev
            inode = info.st_ino
        }

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
        }
    }

    private enum Value: Sendable {
        case connection(SteamConnection)
        case diskFailure(Bool)
        case transfer(TransferProgress?)
    }

    private struct Entry: Sendable {
        let stamp: Stamp
        let value: Value
        var accessedAt: ContinuousClock.Instant
    }

    private static let tailLimit = 128 * 1024
    private let capacity: Int
    private let entries = OSAllocatedUnfairLock(initialState: [Key: Entry]())

    init(capacity: Int = 128) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func connection(at path: String, since: Date) -> SteamConnection {
        guard case .connection(let state)? = value(at: path, for: .connection(since: since)) else { return .unknown }
        return state
    }

    func hasDiskFailure(at path: String, appID: String, since: Date) -> Bool {
        // Match the parser's second-resolution cutoff.
        let second = Date(timeIntervalSince1970: floor(since.timeIntervalSince1970))
        guard case .diskFailure(let failed)? = value(at: path, for: .diskFailure(appID: appID, since: second)) else { return false }
        return failed
    }

    func transfer(at path: String) -> TransferProgress? {
        guard case .transfer(let progress)? = value(at: path, for: .transfer) else { return nil }
        return progress
    }

    private func value(at path: String, for signal: Signal) -> Value? {
        guard let stamp = Stamp(path) else { return nil }
        let key = Key(path: path, signal: signal)
        if let cached = entries.withLock({ entries -> Value? in
            guard let entry = entries[key], entry.stamp == stamp else { return nil }
            entries[key]?.accessedAt = .now
            return entry.value
        }) { return cached }

        // Keep file I/O outside the lock. A slow external library must not block hits elsewhere.
        guard let value = try? Self.read(path, signal: signal, stamp: stamp) else { return nil }
        if Stamp(path) == stamp {
            entries.withLock { entries in
                if entries[key] == nil, entries.count == capacity,
                   let oldest = entries.min(by: { $0.value.accessedAt < $1.value.accessedAt })?.key {
                    entries.removeValue(forKey: oldest)
                }
                entries[key] = Entry(stamp: stamp, value: value, accessedAt: .now)
            }
        }
        return value
    }

    private static func read(_ path: String, signal: Signal, stamp: Stamp) throws -> Value {
        switch signal {
        case .connection(let since):
            return .connection(SteamSignals.connection(in: try tail(path), since: since))
        case .diskFailure(let appID, let since):
            return .diskFailure(SteamSignals.hasDiskFailure(in: try tail(path), appID: appID, since: since))
        case .transfer:
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return .transfer(SteamSignals.transfer(in: text, recordedAt: stamp.modifiedAt))
        }
    }

    private static func tail(_ path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let limit = UInt64(tailLimit)
        try handle.seek(toOffset: size > limit ? size - limit : 0)
        let data = try handle.read(upToCount: tailLimit) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
