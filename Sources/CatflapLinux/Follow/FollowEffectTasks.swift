import Foundation

final class FollowCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func finish() {
        let ready = lock.withLock { ended = true; defer { waiters = [] }; return waiters }
        for waiter in ready { waiter.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if ended { continuation.resume() } else { waiters.append(continuation) }
            }
        }
    }
}

/// Work belongs to a native lifetime, including callbacks whose UI disappeared already.
final class FollowEffectTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: (UUID, Task<Void, Never>)] = [:]
    private var retired: Set<UUID> = []
    func launch(lifetime: UUID, _ body: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard !retired.contains(lifetime) else { return }
            let id = UUID()
            let task = Task { await body(); self.finished(id) }
            tasks[id] = (lifetime, task)
        }
    }
    private func finished(_ id: UUID) { lock.withLock { tasks[id] = nil } }
    func retire(_ lifetime: UUID) async {
        let owned = lock.withLock {
            retired.insert(lifetime)
            return tasks.values.filter { $0.0 == lifetime }.map(\.1)
        }
        for task in owned { task.cancel() }
        for task in owned { await task.value }
    }
}
