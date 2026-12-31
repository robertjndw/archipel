import Foundation
import Testing
@testable import RemoteKit

struct StraySessionsTests {
    private let tab = UUID()

    private func session(_ note: String, _ kind: RemoteSession.Kind = .terminal, isOurs: Bool = true) -> RemoteSession {
        RemoteSession(
            id: "s", kind: kind, isRunning: true, isAttached: false, created: .now, exit: nil, title: "", folder: "", isBlocked: false, note: note,
            isOurs: isOurs, oldestOutput: 0, outputEnd: 0
        )
    }

    @Test func aTerminalIsStrayOnceItsTabIsGone() {
        #expect(!session(tab.uuidString).isStrayTerminal(tabs: [tab, UUID()], signIns: []))
        #expect(session(tab.uuidString).isStrayTerminal(tabs: [UUID()], signIns: []))
        // Some tabs may be missing from what was read.
        #expect(!session(tab.uuidString).isStrayTerminal(tabs: nil, signIns: []))
    }

    @Test func aSignInIsStrayUnlessItGoesOnHere() {
        #expect(session("sign-in").isStrayTerminal(tabs: nil, signIns: ["other"]))
        #expect(!session("sign-in").isStrayTerminal(tabs: [], signIns: ["s"]))
    }

    @Test func everythingElseIsLeftAlone() {
        // From another Mac, with a note we don't know, or of a chat, which is handled elsewhere.
        for other in [session(tab.uuidString, isOurs: false), session("sign-in", isOurs: false), session(""), session("mine"), session("chat \(tab)", .stdio), session("sign-in", .stdio)] {
            #expect(!other.isStrayTerminal(tabs: [], signIns: []), "\(other.note)")
        }
    }
}
