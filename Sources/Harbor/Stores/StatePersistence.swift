import Foundation
import HarborCore

@MainActor final class StatePersistence {
    typealias Writer = @Sendable (AppState, URL) throws -> Void

    private static let disk = DispatchQueue(label: "local.harbor.state-persistence", qos: .utility)
    private let writer: Writer
    private var tail: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(writer: @escaping Writer = { state, root in try StateStore(root: root).save(state) }) {
        self.writer = writer
    }

    @discardableResult
    func enqueue<Value: Sendable>(_ operation: @escaping @MainActor () async -> Value) -> Task<Value, Never> {
        let previous = tail
        let task = Task {
            await previous?.value
            return await operation()
        }
        generation &+= 1
        tail = Task { _ = await task.value }
        return task
    }

    func write(_ state: AppState, root: URL) async throws {
        let writer = writer
        try await withCheckedThrowingContinuation { continuation in
            Self.disk.async { continuation.resume(with: Result { try writer(state, root) }) }
        }
    }

    func flush() async {
        while let tail {
            let waitingFor = generation
            await tail.value
            // Writers can enqueue another history snapshot while a write is suspended.
            if generation == waitingFor {
                self.tail = nil
                return
            }
        }
    }
}
