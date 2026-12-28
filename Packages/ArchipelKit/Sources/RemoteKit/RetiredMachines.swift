import Foundation

/// The ids of machines that were taken out of the list while projects were still on them.
///
/// Everything about a project on a machine names the machine by its id. A machine that is added
/// again at the same address therefore gets the old id, and its projects come back. Whether it still
/// is the same machine is for ssh to decide, by its key.
public struct RetiredMachines: Codable, Equatable, Sendable {
    private var ids: [String: UUID] = [:]

    public init() {}

    /// `isInUse` tells whether there are projects on a machine. Those without are forgotten.
    public mutating func retire(_ machine: Machine, isInUse: (UUID) -> Bool) {
        ids[machine.destination.text] = machine.id
        ids = ids.filter { isInUse($0.value) }
    }

    public mutating func returned(_ id: UUID) {
        ids = ids.filter { $0.value != id }
    }

    /// The id the machine at `destination` had, if projects still go by it.
    public func id(at destination: SSHDestination, isInUse: (UUID) -> Bool) -> UUID? {
        ids[destination.text].flatMap { isInUse($0) ? $0 : nil }
    }
}
