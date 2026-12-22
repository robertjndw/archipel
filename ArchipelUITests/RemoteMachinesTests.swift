import XCTest

/// The Remote Machines feature in Settings. The UI test build never starts ssh, which would read
/// the real ~/.ssh whatever HOME says: there every machine refuses the connection.
final class RemoteMachinesTests: ArchipelUITestCase {
    private var settingsWindow: XCUIElement { app.windows.matching(identifier: "com_apple_SwiftUI_Settings_window").element(boundBy: 0) }

    private func control(_ identifier: String) -> XCUIElement {
        settingsControl("settings.remoteMachines.\(identifier)", in: settingsWindow)
    }

    private var featureSwitch: XCUIElement {
        settingsWindow.switches.matching(identifier: "settings.remoteMachines.enabled").element(boundBy: 0)
    }

    private func openFeatures(file: StaticString = #filePath, line: UInt = #line) {
        app.typeKey(",", modifierFlags: .command)
        assertExists(settingsWindow, "⌘, should open Settings.", file: file, line: line)
        settingsWindow.toolbars.buttons["Features"].click()
        waitUntil("Settings shows Features", file: file, line: line) { self.settingsWindow.title == "Features" }
        assertExists(featureSwitch, "Features should list Remote Machines.", file: file, line: line)
        scrollIntoView(featureSwitch)
    }

    private func openOptions(file: StaticString = #filePath, line: UInt = #line) {
        let options = settingsControl("settings.remoteMachines.options", in: settingsWindow)
        assertExists(options, "The feature should have options while it is on.", file: file, line: line)
        scrollIntoView(options)
        options.click()
        assertExists(control("add"), "The options should offer to add a machine.", file: file, line: line)
    }

    /// The card is the last one and starts out of view on small screens.
    private func scrollIntoView(_ element: XCUIElement) {
        for _ in 0..<10 where !element.isHittable {
            settingsWindow.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -200)
        }
    }

    /// One machine as Settings stores it. The arguments domain takes data in the old property list
    /// notation, as hex.
    private func storing(_ json: String) -> [String] {
        let hex = Data(json.utf8).map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
        return ["-settings.remoteMachines.enabled", "YES", "-settings.remoteMachines", "<\(hex)>"]
    }

    private static let studio = #"{"id":"6F1C7A52-6E0B-4B0E-9C55-0C7B3E1D2A10","name":"Studio","destination":"alex@studio.invalid","claudeRunsOn":"machine"}"#

    func testTheFeatureIsOffUntilTurnedOnAndStaysOn() throws {
        try launch()
        openFeatures()
        XCTAssertEqual(featureSwitch.value as? Int, 0, "An experimental feature is opt-in.")
        featureSwitch.click()
        waitUntil("the switch is on") { self.featureSwitch.value as? Int == 1 }
        openOptions()
        assertExists(control("empty"), "Without machines the list should say so.")

        try launch(keepingState: true)
        openFeatures()
        XCTAssertEqual(featureSwitch.value as? Int, 1, "The choice should survive a relaunch.")
    }

    func testAMachineThatRefusesTheConnectionIsNotAddedAndTheHostStays() throws {
        try launch(arguments: ["-settings.remoteMachines.enabled", "YES"])
        openFeatures()
        openOptions()
        control("add").click()
        let host = control("sheet.host")
        assertExists(host, "Add Machine should ask for a host.")
        XCTAssertFalse(control("sheet.connect").isEnabled, "There is nothing to connect to yet.")
        host.click()
        app.typeText("studio")
        waitUntil("the name follows the host") { self.control("sheet.name").value as? String == "studio" }
        app.typeKey(.return, modifierFlags: [])

        assertExists(control("sheet.failure"), "A refused connection should be explained in the sheet.")
        XCTAssertEqual(host.value as? String, "studio", "The host should still be there to correct.")
        XCTAssertEqual(control("sheet.connect").label, "Try Again")

        app.typeKey(.escape, modifierFlags: [])
        assertGone(host, "Escape should close the sheet.")
        assertExists(control("empty"), "A machine that never connected should not be in the list.")
    }

    func testEscapeLeavesNothingBehind() throws {
        try launch(arguments: ["-settings.remoteMachines.enabled", "YES"])
        openFeatures()
        openOptions()
        control("add").click()
        let host = control("sheet.host")
        assertExists(host, "Add Machine should ask for a host.")
        host.click()
        app.typeText("studio")
        app.typeKey(.escape, modifierFlags: [])
        assertGone(host, "Escape should close the sheet.")
        assertExists(control("empty"), "Nothing should have been added.")

        control("add").click()
        assertExists(host, "Add Machine should open again.")
        XCTAssertEqual(host.value as? String ?? "", "", "The sheet should start over.")
    }

    func testAStoredMachineIsListedAndCanLeaveTheListWithoutAConnection() throws {
        // The damaged entry must not take the good one along.
        try launch(arguments: storing("[{\"name\":1},\(Self.studio)]"))
        openFeatures()
        openOptions()
        assertExists(control("machine.Studio"), "A stored machine should be listed.")
        XCTAssertEqual(control("machine.Studio.status").value as? String, "Not connected", "Opening Settings should not connect.")

        control("machine.Studio.more").click()
        app.menuItems["Remove…"].firstMatch.click()
        let confirm = control("remove.confirm")
        assertExists(confirm, "Removing should ask first.")
        confirm.click()
        let listOnly = control("remove.listOnly")
        assertExists(listOnly, "A machine that can't be reached should be removable from the list.")
        listOnly.click()
        assertGone(control("machine.Studio"), "The machine should be gone from the list.")
    }

    func testAMachineIsStillListedAfterARelaunch() throws {
        try launch(arguments: storing("[\(Self.studio)]"))
        openFeatures()
        openOptions()
        control("machine.Studio.more").click()
        app.menuItems["Edit…"].firstMatch.click()
        let name = control("edit.name")
        assertExists(name, "Edit should show the machine's name.")
        name.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Lab")
        control("edit.save").click()
        assertExists(control("machine.Lab"), "The new name should show in the list.")

        // Without the arguments, so what is listed is what the app itself has stored.
        try launch(keepingState: true, arguments: ["-settings.remoteMachines.enabled", "YES"])
        openFeatures()
        openOptions()
        assertExists(control("machine.Lab"), "The machine should still be listed after a relaunch.")
    }
}
