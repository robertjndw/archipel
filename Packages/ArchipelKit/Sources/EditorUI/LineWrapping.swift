import Foundation

/// Whether long lines wrap. One setting for files and diffs, off by default.
public enum LineWrapping {
    /// In the user defaults.
    public static let key = "EditorUI.wrapsLines"

    /// For code that isn't a view. Views read the key through `AppStorage` and follow it.
    public static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Prose often has a paragraph on one line, so it always wraps. Code doesn't by default, because a
    /// wrapped line would read like two.
    public static func isAlwaysOn(for url: URL) -> Bool {
        SourceLanguage.grammar(forFileName: url.lastPathComponent) == "markdown" || ["txt", "text"].contains(url.pathExtension.lowercased())
    }
}
