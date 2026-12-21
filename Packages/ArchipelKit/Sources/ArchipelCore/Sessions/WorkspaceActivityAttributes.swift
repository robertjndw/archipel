// CI can still build with an SDK that has no ActivityKit module for macOS.
#if canImport(ActivityKit)
import ActivityKit

@available(macOS 27.3, *)
public struct WorkspaceActivityAttributes: ActivityAttributes {
    public typealias ContentState = WorkspaceActivityState

    public init() {}
}
#endif
