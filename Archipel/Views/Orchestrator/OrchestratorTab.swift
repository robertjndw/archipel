import SwiftUI

/// How an orchestrator tab names itself wherever tabs are listed: the tab row, the tab switcher,
/// menus and Settings. One place, so a run is recognizable as the same thing everywhere.
enum OrchestratorTab {
    static let symbolName = "point.3.filled.connected.trianglepath.dotted"
    static let kindName = "Orchestrator"
    /// A run's title until it has a goal.
    static let defaultTitle = "New Run"
}
