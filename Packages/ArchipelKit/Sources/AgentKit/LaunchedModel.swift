import Foundation

/// The model a launch picks by its arguments, so a tab can name it before the agent reports one.
enum LaunchedModel {
    /// The value of the last `--model X`, `--model=X` or `-m X`, as typed. `configOptions` are the
    /// options that take a `key=value` override, for an agent that also accepts `model=X` there.
    /// The last one wins because that is the one the agent ends up using. Reading stops at `--`.
    static func name(in arguments: [String], configOptions: Set<String> = []) -> String? {
        var found: String?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            // Whatever follows `--` is the initial prompt, which may itself say `--model x`.
            if argument == "--" { break }
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            index += 1
            if argument == "--model" || argument == "-m" {
                if let next { found = next; index += 1 }
            } else if argument.hasPrefix("--model=") {
                found = String(argument.dropFirst("--model=".count))
            } else if configOptions.contains(argument) {
                if let next, next.hasPrefix("model=") {
                    found = String(next.dropFirst("model=".count))
                    index += 1
                }
            }
        }
        // Config values can be TOML, so a string may arrive quoted.
        guard let value = found?.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")), !value.isEmpty else { return nil }
        return value
    }
}
