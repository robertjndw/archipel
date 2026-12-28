import XCTest

/// The Add Remote Project sheet. The UI test build never starts ssh: every machine refuses the
/// connection, so these stop where the folders would come.
final class RemoteProjectTests: ArchipelUITestCase {
    private static let isOn = ["-settings.remoteMachines.enabled", "YES"]

    private func control(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private var host: XCUIElement { control("settings.remoteMachines.sheet.host") }

    /// One machine as Settings stores it. The arguments domain takes data in the old property list
    /// notation, as hex.
    private var withStudio: [String] {
        let json = #"[{"id":"6F1C7A52-6E0B-4B0E-9C55-0C7B3E1D2A10","name":"Studio","destination":"alex@studio.invalid","claudeRunsOn":"machine"}]"#
        let hex = Data(json.utf8).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        return Self.isOn + ["-settings.remoteMachines", "<\(hex)>"]
    }

    private func openFileMenu(file: StaticString = #filePath, line: UInt = #line) {
        app.menuBars.menuBarItems["File"].click()
        assertExists(app.menuBars.menuItems["Add Project…"], "The File menu should open.", file: file, line: line)
    }

    func testTheMenuItemFollowsTheSwitch() throws {
        try launch()
        openFileMenu()
        XCTAssertFalse(app.menuBars.menuItems["Add Remote Project…"].exists, "Without the feature there should be no trace of it.")
        app.typeKey(.escape, modifierFlags: [])

        try launch(arguments: Self.isOn)
        openFileMenu()
        XCTAssertTrue(app.menuBars.menuItems["Add Remote Project…"].exists, "The feature should add its menu item.")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testWithoutMachinesTheSheetAsksForAHostAndCancelLeavesNothing() throws {
        try launch(arguments: Self.isOn)
        chooseMenu("File", "Add Remote Project…")
        assertExists(host, "Without machines the sheet should start with a new one.")
        XCTAssertFalse(control("remoteProject.back").exists, "There is no list to go back to.")
        host.click()
        app.typeText("studio")
        control("remoteProject.cancel").click()
        assertGone(host, "Cancel should close the sheet.")

        chooseMenu("File", "Add Remote Project…")
        assertExists(host, "Still without machines, the sheet should start with a new one again.")
        XCTAssertEqual(host.value as? String ?? "", "", "The sheet should start over.")
    }

    func testARefusedConnectionIsExplainedAndNothingIsAdded() throws {
        try launch(arguments: Self.isOn)
        chooseMenu("File", "Add Remote Project…")
        assertExists(host, "The sheet did not come up.")
        host.click()
        app.typeText("studio")
        app.typeKey(.return, modifierFlags: [])
        assertExists(control("settings.remoteMachines.sheet.failure"), "A refused connection should be explained in the sheet.")
        XCTAssertEqual(host.value as? String, "studio", "The host should still be there to correct.")
        app.typeKey(.escape, modifierFlags: [])
        assertGone(host, "Escape should close the sheet.")

        chooseMenu("File", "Add Remote Project…")
        assertExists(host, "A machine that never connected should not be in the list.")
    }

    func testAMachineFromTheListThatRefusesLeadsBackToTheList() throws {
        try launch(arguments: withStudio)
        chooseMenu("File", "Add Remote Project…")
        assertExists(control("remoteProject.machine.Studio"), "The sheet should list the machine.")
        control("remoteProject.continue").click()
        assertExists(control("remoteProject.tryAgain"), "A refused connection should be explained in the sheet.")
        control("remoteProject.back").click()
        assertExists(control("remoteProject.machine.Studio"), "Back should show the machines again.")

        control("remoteProject.newMachine").doubleClick()
        assertExists(host, "New Machine should ask for a host in the same sheet.")
        control("remoteProject.back").click()
        assertExists(control("remoteProject.machine.Studio"), "Back should show the machines again.")
    }
}
