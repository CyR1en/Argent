import Foundation

enum QueuedWork {
    private final class Slot<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T?
        func set(_ newValue: T?) { lock.withLock { value = newValue } }
        func take() -> T? {
            lock.withLock {
                defer { value = nil }
                return value
            }
        }
    }

    static func run<T>(on queue: OperationQueue, priority: Operation.QueuePriority = .normal,
                       prepare: ((Operation) -> Void)? = nil,
                       _ work: @escaping @Sendable () -> T?) async -> T? {
        await runStoppable(on: queue, priority: priority, prepare: prepare) { _ in work() }
    }

    static func runStoppable<T>(on queue: OperationQueue, priority: Operation.QueuePriority = .normal,
                                prepare: ((Operation) -> Void)? = nil,
                                _ work: @escaping @Sendable (_ stopped: () -> Bool) -> T?) async -> T? {
        let slot = Slot<T>()
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation] in slot.set(work { operation?.isCancelled ?? true }) }
        operation.queuePriority = priority
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                // A cancelled operation still finishes, so this runs exactly once either way.
                operation.completionBlock = { continuation.resume(returning: slot.take()) }
                prepare?(operation)
                queue.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }
}
