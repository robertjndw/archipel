import Foundation

public enum TabContent: Codable, Hashable, Sendable {
    case session(Session.ID)
    case file(URL)
    /// `path` is relative to the worktree root.
    case diff(path: String, staged: Bool)
    /// The page first opened. Navigating inside the tab doesn't change it, so opening that URL
    /// again finds this tab.
    case web(URL)
    /// An orchestrator run. The run's state lives in its own file keyed by this id, not in the
    /// workspace. The id shares the keyspace of session ids for status tracking, so it must never
    /// collide with one.
    case orchestrator(runID: UUID)
}

public struct Tab: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var content: TabContent
    /// A preview tab is reused by the next preview open, like a single-clicked file in VS Code. Session tabs are never previews.
    public var isPreview: Bool

    public init(id: UUID = UUID(), content: TabContent, isPreview: Bool = false) {
        self.id = id
        self.content = content
        self.isPreview = isPreview
    }
}

public struct Pane: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var tabs: [Tab]
    public var selectedTabID: Tab.ID?
    /// The pane's part of the worktree's width, as a fraction of 1. Nil until a divider is dragged,
    /// and again whenever a pane is added or closed, which gives every pane the same width. Either
    /// all panes of a worktree have one or none does; read them through `Worktree.paneWidthShares`.
    public var widthShare: Double?

    public init(id: UUID = UUID(), tabs: [Tab] = [], selectedTabID: Tab.ID? = nil, widthShare: Double? = nil) {
        self.id = id
        self.tabs = tabs
        self.selectedTabID = selectedTabID
        self.widthShare = widthShare
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        // A tab of a kind this build does not know is dropped rather than failing the file: the
        // store quarantines the whole workspace on any decoding error, so without this every new
        // tab kind would make older builds unable to read it. The dangling selection and a pane left
        // empty are repaired by `Worktree.normalize`.
        tabs = try c.decode([FailableTab].self, forKey: .tabs).compactMap(\.tab)
        selectedTabID = try c.decodeIfPresent(Tab.ID.self, forKey: .selectedTabID)
        widthShare = try c.decodeIfPresent(Double.self, forKey: .widthShare)
    }

    /// Never throws, so the array decoder moves on to the next element after a bad one.
    private struct FailableTab: Decodable {
        var tab: Tab?
        init(from decoder: any Decoder) throws {
            tab = try? Tab(from: decoder)
        }
    }

    /// The stored selection if it exists, otherwise the first tab.
    public var selectedTab: Tab? {
        tabs.first { $0.id == selectedTabID } ?? tabs.first
    }
}
