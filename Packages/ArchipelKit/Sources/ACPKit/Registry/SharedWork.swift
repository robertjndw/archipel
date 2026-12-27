import Foundation

/// Runs work once for any number of callers that ask for the same thing at the same time. All of them
/// see its progress.
///
/// A caller whose task is cancelled stops waiting at once and gets `CancellationError`; the others
/// still get the result. Only when the last caller is gone is the work itself cancelled, which stops
/// its download or its npm process, and a later caller starts afresh.
actor SharedWork<Value: Sendable> {
    typealias ProgressHandler = @Sendable (Double) async -> Void

    private struct InFlight {
        /// Tells this work apart from later work for the same key, once it was abandoned.
        let id: UUID
        var task: Task<Value, any Error>
        var observers: [UUID: ProgressHandler] = [:]
        var waiters = 0
    }

    private var inFlight: [String: InFlight] = [:]

    func value(
        for key: String, progress: ProgressHandler? = nil, work: @escaping @Sendable (@escaping ProgressHandler) async throws -> Value
    ) async throws -> Value {
        let observerID = UUID()
        var flight = inFlight[key] ?? {
            let id = UUID()
            return InFlight(id: id, task: Task { try await self.perform(key: key, id: id, work: work) })
        }()
        flight.waiters += 1
        if let progress { flight.observers[observerID] = progress }
        inFlight[key] = flight
        defer { leave(key: key, id: flight.id, observer: observerID) }
        return try await waitCancellably(for: flight.task)
    }

    func waiterCount(for key: String) -> Int { inFlight[key]?.waiters ?? 0 }

    private func leave(key: String, id: UUID, observer: UUID) {
        // Gone or replaced: the install finished, and `perform` already let go of it.
        guard var flight = inFlight[key], flight.id == id else { return }
        flight.observers[observer] = nil
        flight.waiters -= 1
        if flight.waiters > 0 {
            inFlight[key] = flight
        } else {
            flight.task.cancel()
            inFlight[key] = nil
        }
    }

    private func perform(
        key: String,
        id: UUID,
        work: @Sendable (@escaping ProgressHandler) async throws -> Value
    ) async throws -> Value {
        defer { if inFlight[key]?.id == id { inFlight[key] = nil } }
        let report: ProgressHandler = { [weak self] fraction in
            await self?.broadcast(key: key, fraction)
        }
        return try await work(report)
    }

    private func broadcast(key: String, _ fraction: Double) async {
        for observer in inFlight[key]?.observers.values ?? [:].values {
            await observer(fraction)
        }
    }
}
