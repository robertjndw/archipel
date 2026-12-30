import Foundation

/// The machines whose sessions report here, going by how well each can be reached.
///
/// A connection that is lost and right back changes nothing: `MachineReach` says connecting until it has
/// been gone for a while, and that leaves a machine as it was. So does another try after that, which
/// is no news until it works.
public struct HeardMachines: Equatable, Sendable {
    private var ids: Set<Machine.ID> = []

    public init() {}

    public func contains(_ id: Machine.ID) -> Bool { ids.contains(id) }

    /// `reaches` has every machine that may be connected to. One that is missing is not heard.
    public mutating func follow(_ reaches: [Machine.ID: MachineReach]) {
        ids = Set(reaches.compactMap { id, reach in
            switch reach {
            case .connected: id
            case .connecting: ids.contains(id) ? id : nil
            case .retrying, .disconnected: nil
            }
        })
    }
}
