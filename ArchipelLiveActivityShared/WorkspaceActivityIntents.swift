import AppIntents
import Foundation

/// Allow or Deny on the activity. Compiled into the app and the widget extension alike, which is
/// what lets the system run `perform()` in the app, where the session lives. Whatever it is handed
/// is checked against what the app knows now before a key is pressed, so a press on an outdated
/// activity opens the session instead of answering.
@available(macOS 27.3, *)
struct AnswerWorkspaceActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer Agent"
    /// A button on the activity, not something to build a shortcut from.
    static let isDiscoverable = false

    @Parameter(title: "Session")
    var sessionID: String

    @Parameter(title: "Token")
    var token: String

    @Parameter(title: "Allow")
    var allow: Bool

    init() {}

    init(sessionID: UUID, token: String, allow: Bool) {
        self.sessionID = sessionID.uuidString
        self.token = token
        self.allow = allow
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Nil in the extension's process, so the intent does nothing there. Doing nothing is safe:
        // the request still waits in the app.
        AnswerWorkspaceActivityIntent.answer?(sessionID, token, allow)
        return .result()
    }

    /// Set by the app at launch.
    @MainActor static var answer: ((_ sessionID: String, _ token: String, _ allow: Bool) -> Void)?
}
