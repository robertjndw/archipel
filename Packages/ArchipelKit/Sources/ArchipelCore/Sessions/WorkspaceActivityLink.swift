import Foundation

/// Where a click on the activity leads. Both the app and the widget extension link this, so the
/// two cannot disagree about the format.
public enum WorkspaceActivityLink {
    public static let scheme = "archipel"
    private static let sessionHost = "session"

    /// WidgetKit's `NSUserActivityTypeLiveActivity`, which arrives when the clicked view set no URL.
    /// Spelled out because the constant carries no availability, and binding the symbol could keep
    /// the app from launching on a system whose WidgetKit lacks it.
    public static let userActivityType = "NSUserActivityTypeLiveActivity"

    public static func url(for sessionID: UUID) -> URL {
        URL(string: "\(scheme)://\(sessionHost)/\(sessionID.uuidString)")!
    }

    public static func sessionID(from url: URL) -> UUID? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == sessionHost else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1 else { return nil }
        return UUID(uuidString: parts[0])
    }

    /// Any URL of ours, including ones this version cannot read, so the caller can tell a URL it
    /// should swallow from one meant for someone else.
    public static func isOurs(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }
}
