// The 27.2 SDK has an ActivityKit module but marks ActivityAttributes unavailable on macOS,
// so canImport doesn't keep this out there. It needs Xcode 27.3.
#if canImport(ActivityKit)
import ActivityKit

@available(macOS 27.3, *)
public struct WorkspaceActivityAttributes: ActivityAttributes {
    public typealias ContentState = WorkspaceActivityState

    public init() {}
}
#endif
