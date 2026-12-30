import ArchipelCore
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    /// The width the panes' content keeps while the sidebar or the inspector slides.
    @MainActor
    struct PaneHoldTests {
        private let model = AppModel(preview: Workspace())
        private let left = Pane.ID(), right = Pane.ID()

        private var window: WindowModel {
            let window = model.activeWindow
            if window.paneFrames.isEmpty {
                window.paneFrames = [left: CGRect(x: 0, y: 0, width: 600, height: 500), right: CGRect(x: 600, y: 0, width: 200, height: 500)]
            }
            return window
        }

        @Test func contentKeepsItsWidthWhenThePanesGrow() {
            let slide = window.holdPanes(for: .sidebar, changingBy: 200)
            #expect(window.heldPaneWidths == [left: 600, right: 200])
            window.releasePanes(for: .sidebar, slide: slide)
            #expect(window.heldPaneWidths.isEmpty)
        }

        @Test func contentTakesItsShareOfTheLossAtOnceWhenThePanesShrink() {
            _ = window.holdPanes(for: .sidebar, changingBy: -200)
            #expect(window.heldPaneWidths == [left: 450, right: 150])
        }

        @Test func aSlideTurnedAroundKeepsTheWidthUntilItsLastEnd() {
            let there = window.holdPanes(for: .sidebar, changingBy: -200)
            let back = window.holdPanes(for: .sidebar, changingBy: 200)
            #expect(window.heldPaneWidths == [left: 450, right: 150])
            window.releasePanes(for: .sidebar, slide: there)
            #expect(!window.heldPaneWidths.isEmpty)
            window.releasePanes(for: .sidebar, slide: back)
            #expect(window.heldPaneWidths.isEmpty)
        }

        @Test func twoColumnsAtOnceHoldUntilBothHaveArrived() {
            let sidebar = window.holdPanes(for: .sidebar, changingBy: -200)
            let inspector = window.holdPanes(for: .inspector, changingBy: -80)
            #expect(window.heldPaneWidths == [left: 390, right: 130])
            window.releasePanes(for: .sidebar, slide: sidebar)
            #expect(!window.heldPaneWidths.isEmpty)
            window.releasePanes(for: .inspector, slide: inspector)
            #expect(window.heldPaneWidths.isEmpty)
        }
    }
}
