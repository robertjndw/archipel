import Foundation
import Observation
import RemoteKit

/// Asks for the Add Remote Project sheet.
struct RemoteProjectRequest: Identifiable {
    let id = UUID()
    var machineID: Machine.ID?
}

/// Which machines the window shows as disconnected.
///
/// Not the same as their phase: a connection that is back within `grace` should leave no trace in
/// the sidebar, and at launch nothing is connected yet. Kept by the window and not by the rows, or
/// each row that scrolls into view would start with a grace period of its own.
@Observable
final class MachinePresence {
    static let grace = Duration.seconds(2)

    /// Nil until the tracker has said which machines there are.
    private var known: Set<Machine.ID>?
    private var away: Set<Machine.ID> = []
    @ObservationIgnored private var pending: [Machine.ID: Task<Void, Never>] = [:]

    /// False for this Mac, which is what no machine means.
    func isAway(_ id: Machine.ID?) -> Bool {
        guard let id, let known else { return false }
        // A machine that was removed from the list can't come back.
        return away.contains(id) || !known.contains(id)
    }

    func update(_ phases: [Machine.ID: RemoteMachine.Phase], grace: Duration = MachinePresence.grace) {
        let ids = Set(phases.keys)
        if known != ids { known = ids }
        for id in pending.keys where phases[id] == nil { stopWaiting(for: id) }
        away.formIntersection(ids)
        for (id, phase) in phases {
            switch phase {
            case .connected:
                stopWaiting(for: id)
                away.remove(id)
            case .failed:
                // It won't be back by itself, so there is nothing to wait for.
                stopWaiting(for: id)
                away.insert(id)
            case .idle, .connecting, .installing, .waiting:
                // Only the first of these starts the clock. Each try goes through several.
                guard pending[id] == nil, !away.contains(id) else { continue }
                guard grace > .zero else {
                    away.insert(id)
                    continue
                }
                pending[id] = Task { [weak self] in
                    guard (try? await Task.sleep(for: grace)) != nil, let self else { return }
                    pending[id] = nil
                    away.insert(id)
                }
            }
        }
    }

    private func stopWaiting(for id: Machine.ID) {
        pending.removeValue(forKey: id)?.cancel()
    }
}
