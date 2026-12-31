import AppKit
import ArchipelCore

/// Lets one copy of the app run per support folder. A copy that finds the folder taken brings the
/// other one forward and quits.
enum SingleInstance {
    /// Held until the process ends. Nil when the folder can't be locked and no other copy answers there,
    /// which is no reason to keep the user out.
    static let lock: InstanceLock? = claim()

    private static func claim() -> InstanceLock? {
        #if DEBUG
        // Xcode's preview host uses no support folder, see `ArchipelApp.makeModel()`.
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return nil }
        #endif
        let support = AppModel.supportDirectory
        do {
            // Longer than quitting takes when agents on other machines have to be ended first.
            return try InstanceLock(folder: support, socket: support.appending(path: "hook.sock"), patience: .seconds(3))
        } catch InstanceLock.Failure.held(let process) {
            giveWay(to: process)
        } catch {
            return nil
        }
    }

    private static func giveWay(to process: pid_t?) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Archipel is already open.")
        alert.informativeText = String(localized: "Only one copy can use your workspace at a time. To use this one, quit the other first.")
        alert.runModal()
        if let running = process.flatMap(NSRunningApplication.init(processIdentifier:)) {
            app.yieldActivation(to: running)
            running.activate(from: .current)
        }
        // Not `terminate`: the app hasn't finished launching, and there is nothing to save.
        exit(0)
    }
}
