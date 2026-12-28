import Foundation

/// What ssh says about a key that differs from the one this Mac knows: whose it is and where the
/// known one is stored. With a jump host this can be another machine than the one the user picked.
public struct ChangedHostKey: Sendable, Equatable {
    /// The name the key is stored under. With a port it is `[host]:port`.
    public let host: String
    public let file: String
    public let line: Int

    public init(host: String, file: String, line: Int) {
        self.host = host
        self.file = file
        self.line = line
    }

    /// Nil unless ssh's two lines are there, word for word. The name and the file end up in a command
    /// the user is asked to run, so anything unusual in them gives no command instead of an odd one.
    init?(stderr: String) {
        var host: String?
        var entry: (file: String, line: Int)?
        for text in stderr.split(whereSeparator: \.isNewline) {
            if let match = text.wholeMatch(of: /Host key for ([A-Za-z0-9_.:%\[\]][A-Za-z0-9_.:%\[\]\-]{0,198}) has changed and you have requested strict checking\./) {
                host = String(match.1)
            } else if let match = text.wholeMatch(of: /Offending \S+ key in (\/.+):([0-9]+)/), let line = Int(match.2) {
                let file = String(match.1)
                entry = file == file.plain ? (file, line) : nil
            }
        }
        guard let host, let entry else { return nil }
        self.init(host: host, file: entry.file, line: entry.line)
    }

    /// Forgets the old key. Quoted, because of the brackets around a host with a port.
    var command: String {
        let isDefault = file == FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false) + ".ssh/known_hosts"
        return "ssh-keygen " + (isDefault ? "" : "-f \(Shell.quoted(file)) ") + "-R \(Shell.quoted(host))"
    }

    /// The command comes last, where it is easy to select. Not on a line of its own: selectable text
    /// cuts off what follows a line break.
    var message: String {
        let place = (file as NSString).abbreviatingWithTildeInPath
        return String(localized: "The key of \(host) has changed. If that machine wasn't reinstalled, someone may be intercepting the connection. Its old key is in \(place), line \(String(line)). Only if you know why it changed, remove it in Terminal with: \(command)")
    }
}
