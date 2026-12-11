import Foundation
import os

/// Cancellation and spawn admission share a short critical section. The lock
/// never guards I/O or waits for the worker.
final class SpawnPermit: Sendable {
    private enum State: Sendable { case pending, revoked, committed }
    private let state = OSAllocatedUnfairLock(initialState: State.pending)
    @MainActor private var submissionPublished = false
    @MainActor private var submissionWaiters: [CheckedContinuation<Void, Never>] = []

    var isPending: Bool { state.withLock { $0 == .pending } }
    var hasCommitted: Bool { state.withLock { $0 == .committed } }

    @discardableResult
    func revoke() -> Bool {
        state.withLock {
            guard $0 != .committed else { return false }
            $0 = .revoked
            return true
        }
    }

    func commit() -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = .committed
            return true
        }
    }

    @MainActor
    func waitForSubmission() async {
        guard !submissionPublished else { return }
        await withCheckedContinuation { submissionWaiters.append($0) }
    }

    @MainActor
    func publishSubmission() {
        guard !submissionPublished else { return }
        submissionPublished = true
        let waiters = submissionWaiters
        submissionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

enum CommandTransport {
    struct Spawned: Sendable {
        let process: Process
        let exits: AsyncStream<Int32>
        let submittedAt: Date
    }

    // Call from a detached task. Exit events are buffered until AppModel
    // publishes the submission and begins consuming the stream.
    static func spawn(executable: String, arguments: [String], environment: [String: String]?,
                      log: URL?, storage: StorageMaintenance, permit: SpawnPermit,
                      authorized: @MainActor @Sendable () -> Bool,
                      beforeSpawn: (@Sendable () throws -> Void)?,
                      output: @escaping @Sendable (TaskLogUpdate) -> Void) async throws -> Spawned {
        guard permit.isPending else { throw CancellationError() }
        let cacheUse = environment?["HARBOR_CACHE_DIR"] == nil ? nil : try storage.acquireCacheUse()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let pipe: Pipe?
        let requestOutput: FileHandle?
        if let log {
            let fm = FileManager.default
            try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: log.path, contents: nil)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
            let handle = try FileHandle(forWritingTo: log)
            requestOutput = handle
            pipe = nil
            process.standardOutput = handle
            process.standardError = handle
        } else {
            requestOutput = nil
            let channel = Pipe()
            pipe = channel
            process.standardOutput = channel
            process.standardError = channel
            channel.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                output(TaskLogUpdate(data))
            }
        }
        defer { try? requestOutput?.close() }

        let (exits, continuation) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { [cacheUse] stopped in
            withExtendedLifetime(cacheUse) {}
            continuation.yield(stopped.terminationStatus)
            continuation.finish()
        }
        do {
            guard permit.isPending, await authorized() else { throw CancellationError() }
            try beforeSpawn?()
            guard permit.commit() else { throw CancellationError() }
            try process.run()
            return Spawned(process: process, exits: exits, submittedAt: Date())
        } catch {
            pipe?.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            continuation.finish()
            throw error
        }
    }
}
