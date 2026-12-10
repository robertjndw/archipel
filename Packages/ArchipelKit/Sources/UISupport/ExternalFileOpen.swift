import AppKit
import UniformTypeIdentifiers

/// Handing a file to its default app. For most files that shows them; for some it runs them.
/// Shared by the editor and the inspector so every "Open in Default App" follows one rule.
public enum ExternalFileOpen {
    /// The rule the terminal applies to links in its output: no packages and no executables.
    /// Added to it are the types whose default app runs them or acts on what they say, such as
    /// scripts, installers and location files.
    public static func runsCodeWhenOpened(_ file: URL) -> Bool {
        let path = file.resolvingSymlinksInPath().path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        // Nothing to open either way; erring on this side keeps a file that appears later closed.
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return true }
        if NSWorkspace.shared.isFilePackage(atPath: path) { return true }
        if !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: path) { return true }
        let name = (path as NSString).pathExtension.lowercased()
        if launchingExtensions.contains(name) { return true }
        guard let type = UTType(filenameExtension: name) else { return false }
        return launchingTypes.contains { type.conforms(to: $0) }
    }

    private static let launchingTypes: [UTType] = [
        .executable, .application, .script, .bundle, .package, .diskImage, .internetLocation, .aliasFile,
    ]

    /// Types the system may not declare, or declares without one of the parents above.
    private static let launchingExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "wflow", "shortcut", "scpt", "scptd",
        "applescript", "jar", "jnlp", "pkg", "mpkg", "dmg", "inetloc", "webloc", "fileloc", "url",
        "prefpane", "saver", "service", "kext", "osax", "plugin", "xpc", "appex",
    ]

    @MainActor
    public static func openOrReveal(_ file: URL) {
        openOrReveal([file])
    }

    /// The files that would run are shown in Finder together, in one window, and the rest open.
    @MainActor
    public static func openOrReveal(_ files: [URL]) {
        var revealed: [URL] = []
        for file in files {
            if runsCodeWhenOpened(file) {
                revealed.append(file)
            } else {
                NSWorkspace.shared.open(file)
            }
        }
        if !revealed.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(revealed) }
    }
}
