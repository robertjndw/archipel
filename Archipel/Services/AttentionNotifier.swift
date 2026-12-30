import AppKit
import ArchipelCore
import UserNotifications

/// System notifications and the Dock badge: the two signals that still reach
/// the user when Archipel is in the background.
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// The buttons a notification offers. Every action runs in the background: answering an
    /// agent from a banner should not pull the user away from what they are doing.
    enum Category: String, CaseIterable {
        case permission = "archipel.permission"
        case reply = "archipel.reply"
    }

    /// What the user chose on a notification, with what is needed to check it still applies.
    struct Response {
        enum Choice {
            case allow
            case deny
            case reply(String)
        }

        var sessionID: Session.ID
        var choice: Choice
        /// The state the notification was about, as `AttentionNotifier.statusKey(_:)` encodes it.
        var status: String
        var token: String
    }

    var onOpenSession: ((Session.ID) -> Void)?
    var onResponse: ((Response) -> Void)?
    /// Sessions whose banners were held back while the user was sharing their screen.
    var held = HeldNotifications()
    var holdWatch: Task<Void, Never>?

    /// Nil in previews and unit tests, which must not reach the user's Notification Center.
    private let center: UNUserNotificationCenter?
    private nonisolated static let sessionKey = "sessionID"
    private nonisolated static let statusKey = "status"
    private nonisolated static let tokenKey = "token"
    private nonisolated static let summaryIdentifier = "archipel.summary"
    private var dockBadgeCount = 0
    /// The token of each session's newest notification, with the request that notification
    /// described. Anything else, or anything posted before the session's state or request last
    /// changed, is stale and must not be answered on the agent's behalf.
    private(set) var tokens: [Session.ID: (token: String, request: SessionActivity.PendingRequest?)] = [:]
    /// Moves on with every post, clear and invalidation of a session. A banner that waited for its
    /// text checks it to know that nothing has spoken for the session since; `tokens` cannot tell,
    /// as a session that never had a banner has no token either way.
    private var revisions: [Session.ID: Int] = [:]
    /// Sessions that may still have a banner in Notification Center. `clear` runs on every selection
    /// change, and without this each of those would be a round trip to the notification daemon.
    private var delivered: Set<Session.ID> = []
    private var hasRequestedAuthorization = false
    /// The sessions the summary notification speaks for, while it may still be around.
    private var summaryCoverage = SummaryCoverage()

    init(center: UNUserNotificationCenter?) {
        self.center = center
    }

    func start() {
        guard let center else { return }
        center.delegate = self
        center.setNotificationCategories(Self.categories)
        // Banners of the previous run are still there, and looking at their session has to clear them too.
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.compactMap { UUID(uuidString: $0.request.identifier) }
            Task { @MainActor in self?.delivered.formUnion(ids) }
        }
    }

    /// Asked when the first agent starts rather than at launch: by then the user has done something
    /// that explains why Archipel wants to notify them. The system only ever shows the dialog once.
    func requestAuthorizationIfNeeded() {
        guard !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        // The system's permission dialog would come up on the machine running the UI tests, and
        // its answer would stick to the test build.
        #if !UITESTS
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    /// For the button in Settings, where the user asked for the dialog themselves. Before the
    /// first notification the app is not listed in System Settings, so that pane cannot grant it.
    func requestAuthorization() async {
        hasRequestedAuthorization = true
        #if !UITESTS
        _ = try? await center?.requestAuthorization(options: [.alert, .sound])
        #endif
    }

    private static var categories: Set<UNNotificationCategory> {
        let allow = UNNotificationAction(identifier: Action.allow, title: String(localized: "Allow"), options: [])
        let deny = UNNotificationAction(identifier: Action.deny, title: String(localized: "Deny"), options: [])
        let reply = UNTextInputNotificationAction(
            identifier: Action.reply,
            title: String(localized: "Reply"),
            options: [],
            textInputButtonTitle: String(localized: "Send"),
            textInputPlaceholder: String(localized: "Message to the agent")
        )
        return [
            UNNotificationCategory(identifier: Category.permission.rawValue, actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.reply.rawValue, actions: [reply], intentIdentifiers: []),
        ]
    }

    private enum Action {
        static let allow = "archipel.allow"
        static let deny = "archipel.deny"
        static let reply = "archipel.reply"
    }

    static func statusKey(_ status: SessionStatus) -> String {
        switch status {
        case .notStarted: "notStarted"
        case .starting: "starting"
        case .working: "working"
        case .needsAttention(let reason): "needsAttention.\(reason.rawValue)"
        case .finished: "finished"
        case .exited(let code): "exited.\(code)"
        }
    }

    func post(
        sessionID: Session.ID,
        title: String,
        subtitle: String,
        body: String?,
        playsSound: Bool,
        status: SessionStatus,
        request: SessionActivity.PendingRequest?,
        category: Category?
    ) {
        // Not every session that notifies is an agent's: a setup script or dev server that exits
        // gets here without the question ever having been asked.
        requestAuthorizationIfNeeded()
        let token = UUID().uuidString
        tokens[sessionID] = (token, request)
        revisions[sessionID, default: 0] += 1
        delivered.insert(sessionID)
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        if let body { content.body = body }
        if playsSound { content.sound = .default }
        if let category { content.categoryIdentifier = category.rawValue }
        content.userInfo = [
            Self.sessionKey: sessionID.uuidString,
            Self.statusKey: Self.statusKey(status),
            Self.tokenKey: token,
        ]
        // One notification per session: a newer state replaces the older one
        // instead of stacking up in Notification Center.
        let request = UNNotificationRequest(identifier: sessionID.uuidString, content: content, trigger: nil)
        center?.add(request)
    }

    /// The one notification that stands in for everything held back while the user was busy.
    /// Tapping it opens `sessionID`. It stays until every session in `covering` has been cleared.
    func postSummary(title: String, body: String, sessionID: Session.ID, covering: Set<Session.ID>, playsSound: Bool) {
        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if playsSound { content.sound = .default }
        content.userInfo = [Self.sessionKey: sessionID.uuidString]
        summaryCoverage = SummaryCoverage(covering.union([sessionID]))
        center?.add(UNNotificationRequest(identifier: Self.summaryIdentifier, content: content, trigger: nil))
    }

    func clear(sessionID: Session.ID) {
        tokens[sessionID] = nil
        revisions[sessionID, default: 0] += 1
        // The summary counts several sessions, so it is only out of date once the user has dealt
        // with the last of them.
        if summaryCoverage.clear(sessionID) {
            center?.removeDeliveredNotifications(withIdentifiers: [Self.summaryIdentifier])
        }
        guard delivered.remove(sessionID) != nil else { return }
        center?.removeDeliveredNotifications(withIdentifiers: [sessionID.uuidString])
    }

    /// Keeps the notification on screen but stops its buttons from acting: what it asked about is over.
    func invalidate(sessionID: Session.ID) {
        tokens[sessionID] = nil
        revisions[sessionID, default: 0] += 1
    }

    func revision(of sessionID: Session.ID) -> Int {
        revisions[sessionID, default: 0]
    }

    /// For a session that is gone for good.
    func forgetRevision(of sessionID: Session.ID) {
        revisions[sessionID] = nil
    }

    func isCurrent(_ response: Response) -> Bool {
        tokens[response.sessionID]?.token == response.token
    }

    /// The request the notification behind `response` described, or nil when it described none
    /// or is no longer the session's current one.
    func request(answeredBy response: Response) -> SessionActivity.PendingRequest? {
        guard let entry = tokens[response.sessionID], entry.token == response.token else { return nil }
        return entry.request
    }

    /// Called on every hook event, and each badge update is a round trip to the Dock.
    func setDockBadge(_ count: Int) {
        guard count != dockBadgeCount else { return }
        dockBadgeCount = count
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let raw = info[Self.sessionKey] as? String, let id = UUID(uuidString: raw) else { return }

        let choice: Response.Choice?
        switch response.actionIdentifier {
        case Action.allow: choice = .allow
        case Action.deny: choice = .deny
        case Action.reply: choice = (response as? UNTextInputNotificationResponse).map { .reply($0.userText) }
        case UNNotificationDefaultActionIdentifier: choice = nil
        default: return
        }
        let status = info[Self.statusKey] as? String ?? ""
        let token = info[Self.tokenKey] as? String ?? ""
        await MainActor.run {
            if let choice {
                onResponse?(Response(sessionID: id, choice: choice, status: status, token: token))
            } else {
                // The receiver brings the app and its window forward; see AppModel.jump(to:).
                onOpenSession?(id)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // In the list too, so the buttons of a banner that showed while Archipel was in front can
        // still be found in Notification Center afterwards.
        [.banner, .list, .sound]
    }
}
