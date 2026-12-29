import ArchipelCore
import EditorUI
import RemoteFolderKit
import SwiftUI
import TipKit

@main
private enum Launch {
    static func main() {
        #if DEBUG
        if isHostingUnitTests {
            // ArchipelTests makes the models it needs. The app itself would load a workspace, take the
            // hook socket and start sessions.
            NSApplication.shared.setActivationPolicy(.prohibited)
            return NSApplication.shared.run()
        }
        #endif
        ArchipelApp.main()
    }

    #if DEBUG
    /// XCTest sets this in the app it puts a test bundle into, and not in one a UI test launches.
    private static var isHostingUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
    #endif
}

struct ArchipelApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    // Before the model, which loads the workspace and starts sessions as soon as it is made.
    private let instanceLock = SingleInstance.lock
    @State private var model = ArchipelApp.makeModel()
    @State private var updater = Updater()

    init() {
        SidebarTips.configure()
        // Before any window exists. Tabs would put two places in one window, and a window has room
        // for one worktree's panes.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    /// Xcode's preview host launches the whole app before it shows a preview. The real model would
    /// load the Debug workspace, start Ghostty and take over the Debug build's hook socket from a
    /// running instance, so the host gets an inert one.
    private static func makeModel() -> AppModel {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return AppModel(preview: Workspace())
        }
        #endif
        return AppModel()
    }

    var body: some Scene {
        // Here and not when a window appears: the app can be launched without one, and quitting
        // must still ask about unsaved work and save the workspace.
        let _ = delegate.model = model
        // One window per place of the workspace, keyed by its id. Archipel brings them back itself
        // (see `AppModel.restoreWindows()`), with their frames, so the system's restoration is off.
        WindowGroup(id: AppModel.mainWindowID, for: WindowPlace.ID.self) { $id in
            PlaceWindow(id: id)
                .environment(model)
                .frame(minWidth: RootView.minimumWindowWidth, minHeight: 420)
                .onAppear {
                    model.applyAppearance()
                    // Reading the system's symbol list takes a few dozen milliseconds, which would
                    // otherwise land on the main thread the first time an island editor opens.
                    Task.detached(priority: .utility) { _ = SymbolCatalog.shared }
                }
        } defaultValue: { [model] in
            // Asked at launch, on reopening from the Dock and on every openWindow, with the answer
            // thrown away except when a window is made from it. So it may only read.
            model.activeWindowID
        }
        .restorationBehavior(.disabled)
        .defaultSize(width: 1280, height: 800)
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Nothing of the model is read here; see AppCommands.
            AppCommands(model: model, updater: updater)
        }
        MenuBarExtra(isInserted: Bindable(model.settings).showsMenuBarExtra) {
            MenuBarExtraContent()
                .environment(model)
        } label: {
            MenuBarExtraLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView()
                .environment(model)
                .environment(updater)
        }
    }
}

/// One window of the scene, tied to the place it was opened for however the active place changes.
private struct PlaceWindow: View {
    @Environment(AppModel.self) private var model
    @State private var id: WindowPlace.ID?

    init(id: WindowPlace.ID?) {
        _id = State(initialValue: id)
    }

    var body: some View {
        if let window = id.flatMap(model.window(id:)) {
            RootView(window: window)
        } else {
            // A place that was closed meanwhile, or never existed. Showing another place's content
            // would put one worktree in two windows.
            Color.clear
                .background { StrayWindowCloser() }
        }
    }
}

/// Closes a window opened for a place the workspace no longer has, and brings the active place
/// back in its stead when no other window is left.
private struct StrayWindowCloser: NSViewRepresentable {
    @Environment(AppModel.self) private var model

    func makeNSView(context: Context) -> CloserView {
        CloserView(model: model)
    }

    func updateNSView(_ view: CloserView, context: Context) {}

    final class CloserView: NSView {
        private weak var model: AppModel?

        init(model: AppModel) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // Not from inside the view update that put this into the window.
            DispatchQueue.main.async { [weak model, weak window] in
                window?.close()
                if let model, !model.windowModels.contains(where: { $0.nsWindow != nil }) {
                    model.activeWindow.bringForward()
                }
            }
        }
    }
}

extension AppModel {
    func applyAppearance() {
        NSApp.appearance = switch settings.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    // Before any window is built. Set later, it reaches most views but not all: the sidebar's
    // empty state kept dark text on a light sidebar.
    func applicationWillFinishLaunching(_ notification: Notification) {
        model?.applyAppearance()
        // Taken over from SwiftUI before launch delivers any: SwiftUI answers a URL by opening a
        // window, and a window made for no place flashes up before StrayWindowCloser closes it.
        // Not limited to 27.3 like the Live Activity, since other apps can open our URLs too.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string), WorkspaceActivityLink.isOurs(url)
        else { return }
        model?.openFromLiveActivity(url)
    }

    /// A click on the Live Activity where its views set no URL. Claimed here so SwiftUI does not
    /// open a window for it.
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        userActivityType == WorkspaceActivityLink.userActivityType
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == WorkspaceActivityLink.userActivityType else { return false }
        model?.openFromLiveActivity(nil)
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let model { AppIconChanger.apply(model.settings.appIcon, atLaunch: true) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        let documents = model.documents
        if !documents.dirtyURLs.isEmpty {
            // Nothing to ask about files that only wait for their machine to say that it has them.
            if documents.savingURLs == documents.dirtyURLs { return quitOnceSaved(model, sender) }
            // Named, because a file with edits can outlive its tab and would otherwise be a count
            // with nothing in the window to match it to.
            let names = model.documents.dirtyURLs.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let alert = NSAlert()
            if names.count == 1 {
                alert.messageText = String(localized: "Do you want to save the changes you made to “\(names[0])”?")
                alert.informativeText = String(localized: "Your changes will be lost if you don't save them.")
            } else {
                alert.messageText = String(localized: "You have \(names.count) files with unsaved changes.")
                alert.informativeText = String(localized: "\(Self.listing(names)). Your changes will be lost if you don't save them.")
            }
            alert.addButton(withTitle: names.count == 1 ? String(localized: "Save") : String(localized: "Save All"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "Don't Save")).hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if documents.dirtyURLs.contains(where: \.isRemote) { return quitOnceSaved(model, sender) }
                guard model.saveAllDocuments() else { return .terminateCancel }
            case .alertSecondButtonReturn:
                return .terminateCancel
            default:
                break
            }
        }
        return confirmsQuit(model) ? .terminateNow : .terminateCancel
    }

    /// Saving on another machine takes a moment, and until it has confirmed, the text here is the only
    /// copy.
    private func quitOnceSaved(_ model: AppModel, _ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            let isSaved = await model.saveAllDocumentsAndWait()
            sender.reply(toApplicationShouldTerminate: isSaved && confirmsQuit(model))
        }
        return .terminateLater
    }

    private func confirmsQuit(_ model: AppModel) -> Bool {
        // The same sessions closing a tab asks about: an agent waiting for an answer or a dev server
        // in a shell is lost to a quit just like an agent in the middle of a turn.
        let busy = model.settings.confirmsQuitWhileWorking ? model.sessionsWithWorkInFlight : 0
        guard busy > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = busy == 1 ? String(localized: "Quit Archipel while a session is busy?") : String(localized: "Quit Archipel while \(busy) sessions are busy?")
        alert.informativeText = String(localized: "Agents that are working or waiting for you will be stopped, and so will commands running in a terminal. Agent conversations are kept and resume the next time you open the session.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The first few names, then how many more there are, so the alert stays a readable size.
    static func listing(_ names: [String], limit: Int = 3) -> String {
        let shown = names.prefix(limit)
        let rest = names.count - shown.count
        if rest > 0 { return shown.joined(separator: ", ") + String(localized: " and \(rest) more") }
        guard let last = shown.last, shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + String(localized: " and ", comment: "Joins the last file name to the list before it") + last
    }

    func applicationWillTerminate(_ notification: Notification) {
        // AppKit closes every window after this. Those closes must not forget the places, which
        // the next launch opens again.
        model?.saveWindowFrames()
        model?.shutDown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
