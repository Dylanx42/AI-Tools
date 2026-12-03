import Foundation

/// One outstanding OS read per gate. A slow call may finish after its caller's
/// deadline; until it returns, subsequent reads cannot pile up behind it.
actor ReadGate<Value> {
    private var active: UUID?
    private var reply: CheckedContinuation<Value, Never>?
    private var timer: Task<Void, Never>?

    func read(timeout: TimeInterval = 1.5, fallback: Value, _ work: @escaping () -> Value) async -> Value {
        guard active == nil else { return fallback }
        let id = UUID()
        active = id
        return await withCheckedContinuation { continuation in
            reply = continuation
            timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, active == id else { return }
                reply?.resume(returning: fallback)
                reply = nil
            }
            Task.detached(priority: .utility) {
                let value = work()
                await self.finish(value)
            }
        }
    }

    private func finish(_ value: Value) {
        timer?.cancel()
        timer = nil
        active = nil
        reply?.resume(returning: value)
        reply = nil
    }
}
