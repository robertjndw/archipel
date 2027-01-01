import AppKit
import SwiftUI
import Testing
import TestSupport
@testable import InspectorUI

@MainActor
struct SelectedRowClickTests {
    private final class PretendWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 5 }
    }

    private let window = PretendWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
    private let table = NSTableView()
    private let rows = Rows()
    private let view = RowClickView()

    init() throws {
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        table.addTableColumn(NSTableColumn(identifier: .init("a")))
        table.rowHeight = 20
        table.intercellSpacing = .zero
        table.style = .plain
        table.dataSource = rows
        table.frame = content.bounds
        view.frame = content.bounds
        content.addSubview(view)
        content.addSubview(table)
        table.reloadData()
    }

    private func click(row: Int, modifiers: NSEvent.ModifierFlags = [], count: Int = 1) throws -> RowClickView.Press? {
        let rect = table.convert(table.rect(ofRow: row), to: nil)
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: rect.midX, y: rect.midY), modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
        ))
        return view.press(for: event)
    }

    @Test func onlyAPlainClickOnTheOneSelectedRowCounts() throws {
        #expect(try click(row: 1) == nil)
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(try click(row: 1)?.row == 1)
        // The list deals with these: another row, a double click, and a click that changes the selection.
        #expect(try click(row: 2) == nil)
        #expect(try click(row: 1, count: 2) == nil)
        #expect(try click(row: 1, modifiers: .command) == nil)
        table.selectRowIndexes([1, 2], byExtendingSelection: false)
        #expect(try click(row: 1) == nil)
    }

    @Test func aDragIsNoClick() throws {
        table.selectRowIndexes([1], byExtendingSelection: false)
        let press = try #require(try click(row: 1))
        #expect(view.isClick(press, endingAt: NSPoint(x: press.location.x + 2, y: press.location.y)))
        #expect(!view.isClick(press, endingAt: NSPoint(x: press.location.x, y: press.location.y + 30)))
        table.deselectAll(nil)
        #expect(!view.isClick(press, endingAt: press.location))
    }

    @Test func theButtonsOfARowKeepTheirClicks() throws {
        let controls = RowControls()
        view.controls = controls
        table.selectRowIndexes([1], byExtendingSelection: false)
        controls.hover(true, in: "a")
        #expect(try click(row: 1) == nil)
        // The row went away under the pointer and another came in its place.
        controls.leave("a")
        #expect(try click(row: 1) != nil)
        controls.hover(true, in: "b")
        controls.hover(false, in: "a")
        #expect(controls.isHovered)
    }

    /// The code relies on a SwiftUI list being a table view with the rows inside it.
    @Test func aSwiftUIListIsFoundUnderTheClick() async throws {
        window.contentView = NSHostingView(rootView: List(0..<5, id: \.self, selection: .constant(Set([2]))) { row in
            HStack { Text(verbatim: "Row \(row)") }
        }.listStyle(.sidebar).onSelectedRowClick {})
        func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
            view as? View ?? view?.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        window.contentView?.layoutSubtreeIfNeeded()
        try await waitUntil("the list has its selection") { find(NSTableView.self, in: self.window.contentView)?.selectedRowIndexes.count == 1 }
        let list = try #require(find(NSTableView.self, in: window.contentView))
        let reader = try #require(find(RowClickView.self, in: window.contentView))
        let row = try #require(list.selectedRowIndexes.first)
        for (row, counts) in [(row, true), (row + 1, false)] {
            let rect = list.convert(list.rect(ofRow: row), to: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: rect.midX, y: rect.midY), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            #expect((reader.press(for: event) != nil) == counts)
        }
    }
}
