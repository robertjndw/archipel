import Foundation

/// The arguments the user has set for Claude, as far as they can be used here.
///
/// A list of what is allowed and not of what is forbidden: many options open a way around the
/// isolation (`--tools`, `--mcp-config`, `--settings`, `--add-dir`, `--plugin-dir`, `--chrome`), and
/// the next version of Claude can bring another.
struct ClaudeArguments: Equatable {
    private(set) var allowed: [String] = []
    private(set) var ignored: [String] = []
    /// The same without the values, which can be long.
    private(set) var ignoredOptions: [String] = []
    private(set) var setsPermissionMode = false

    private static let withValue: Set<String> = ["--model", "--fallback-model", "--effort", "--permission-mode", "--autocompact", "--name"]
    private static let flags: Set<String> = ["--verbose", "--ax-screen-reader"]
    private static let permissionModes: Set<String> = ["manual", "default", "acceptEdits", "plan", "auto", "dontAsk"]

    init(_ arguments: [String]) {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            // Everything after it would be the prompt.
            if argument == "--" {
                ignored += [argument] + rest
                ignoredOptions.append(argument)
                return
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = parts[0] == "-n" ? "--name" : parts[0]
            if Self.flags.contains(argument) {
                allowed.append(argument)
            } else if Self.withValue.contains(name) {
                guard let value = parts.count == 2 ? parts[1] : rest.first.flatMap({ $0.hasPrefix("-") ? nil : $0 }) else {
                    ignored.append(argument)
                    ignoredOptions.append(name)
                    continue
                }
                if parts.count == 1 { rest.removeFirst() }
                guard name != "--permission-mode" || Self.permissionModes.contains(value) else {
                    ignored.append("\(name)=\(value)")
                    ignoredOptions.append(name)
                    continue
                }
                if name == "--permission-mode" { setsPermissionMode = true }
                // Attached, so that no value can be taken for an option.
                allowed.append("\(name)=\(value)")
            } else {
                ignored.append(argument)
                ignoredOptions.append(argument.hasPrefix("-") ? parts[0] : argument)
                // What follows may be its value or a prompt. Neither may be left standing alone.
                while let value = rest.first, !value.hasPrefix("-") {
                    ignored.append(value)
                    rest.removeFirst()
                }
            }
        }
    }
}
