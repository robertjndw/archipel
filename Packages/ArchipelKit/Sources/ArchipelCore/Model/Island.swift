import Foundation

public struct Island: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// SF Symbol name.
    public var symbol: String
    public var tint: Tint
    public var projects: [Project]
    /// The parent folder the user last cloned a repository into for this island.
    public var cloneDirectory: URL?
    public var boundary: Boundary

    public init(
        id: UUID = UUID(),
        name: String,
        symbol: String = "square.stack.3d.up",
        tint: Tint = .blue,
        projects: [Project] = [],
        cloneDirectory: URL? = nil,
        boundary: Boundary = .fullAccess
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.tint = tint
        self.projects = projects
        self.cloneDirectory = cloneDirectory
        self.boundary = boundary
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        symbol = try c.decode(String.self, forKey: .symbol)
        tint = try c.decode(Tint.self, forKey: .tint)
        projects = try c.decode([Project].self, forKey: .projects)
        cloneDirectory = try c.decodeIfPresent(URL.self, forKey: .cloneDirectory)
        boundary = try c.decodeIfPresent(Boundary.self, forKey: .boundary) ?? .fullAccess
    }
}
