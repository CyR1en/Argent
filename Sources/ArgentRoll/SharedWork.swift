import Foundation

final class SharedWork<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let task: Task<Value?, Never>
        var waiters = 1
        init(task: Task<Value?, Never>) { self.task = task }
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    func value(for key: Key, priority: TaskPriority? = nil, _ make: @escaping @Sendable () async -> Value?) async -> Value? {
        let entry: Entry = lock.withLock {
            if let entry = entries[key] {
                entry.waiters += 1
                return entry
            }
            let entry = Entry(task: Task.detached(priority: priority) { await make() })
            entries[key] = entry
            return entry
        }
        let made = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            let wasLast = lock.withLock { () -> Bool in
                entry.waiters -= 1
                guard entry.waiters == 0 else { return false }
                if entries[key] === entry { entries[key] = nil }
                return true
            }
            if wasLast { entry.task.cancel() }
        }
        lock.withLock { if entries[key] === entry { entries[key] = nil } }
        return made
    }

    func askers(of key: Key) -> Int { lock.withLock { entries[key]?.waiters ?? 0 } }
}
