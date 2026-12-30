import AppKit
import Testing
@testable import Archipel

/// The suites are extensions of this one. One test at a time, since all preview models keep their
/// settings under the same name.
@Suite(.serialized)
enum AppTests {}

extension AppTests {
    struct HostTests {
        /// A normal launch would load a workspace and run what is in it.
        @Test func theAppDoesNotLaunchForTheTests() {
            // SwiftUI sets one as soon as it runs the app.
            #expect(NSApplication.shared.delegate == nil)
            #expect(NSApplication.shared.windows.isEmpty)
        }
    }
}
