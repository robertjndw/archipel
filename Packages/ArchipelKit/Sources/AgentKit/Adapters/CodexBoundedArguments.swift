import Foundation

/// Codex's arguments for a session inside the app's sandbox, where its own sandbox cannot be
/// applied and every command run in it fails.
///
/// Whatever sandbox the arguments chose is replaced by `-s danger-full-access`, given once. The
/// approval policy the user chose is kept and only defaults to `on-request`, so Codex still asks
/// before what it would have asked about. Pure and idempotent: a rewritten command rewrites to
/// itself.
enum CodexBoundedArguments {
    static func rewrite(_ arguments: [String]) -> [String] {
        let subcommand = arguments.first.map(subcommands.contains) == true ? 1 : 0
        var kept: [String] = []
        var approval: String?
        var bypassesSandbox = false
        var configuresApproval = false

        var index = subcommand
        while index < arguments.count {
            let argument = arguments[index]
            // The prompt follows `--` and is never an option, whatever it looks like.
            if argument == "--" {
                kept += arguments[index...]
                break
            }
            // The option with its value, when the value is a separate argument.
            let withValue = arguments[index..<min(index + 2, arguments.count)]
            index += 1

            switch argument {
            case "-s", "--sandbox", "--remote":
                index = withValue.endIndex
            case "-a", "--ask-for-approval":
                approval = withValue.dropFirst().first ?? approval
                index = withValue.endIndex
            case "-c", "--config":
                let key = withValue.dropFirst().first.map(configKey)
                if key == "approval_policy" { configuresApproval = true }
                if key != "sandbox_mode" { kept += withValue }
                index = withValue.endIndex
            case _ where valueOptions.contains(argument):
                kept += withValue
                index = withValue.endIndex
            // Without the daemon Codex runs commands in this process, inside the sandbox. The
            // shared background server, or a `--remote` one, started outside it and would run them
            // out of the sandbox's reach.
            case "--no-daemon":
                break
            // Both pick a sandbox of Codex's own: `--full-auto` the workspace one in older
            // versions, `--approve-for-me` for its automatic review.
            case "--full-auto", "--approve-for-me":
                break
            case "--dangerously-bypass-approvals-and-sandbox":
                bypassesSandbox = true
                kept.append(argument)
            default:
                if attachedValue(argument, long: "--sandbox", short: "-s") != nil || attachedValue(argument, long: "--remote", short: nil) != nil {
                    break
                }
                if let value = attachedValue(argument, long: "--ask-for-approval", short: "-a") {
                    approval = value
                    break
                }
                let key = attachedValue(argument, long: "--config", short: "-c").map(configKey)
                if key == "approval_policy" { configuresApproval = true }
                if key != "sandbox_mode" { kept.append(argument) }
            }
        }

        var bounded = Array(arguments.prefix(subcommand))
        // `--dangerously-bypass-approvals-and-sandbox` already turns the sandbox off, and Codex
        // refuses it together with `-s`.
        if !bypassesSandbox { bounded += ["-s", "danger-full-access"] }
        if let approval {
            bounded += ["-a", approval]
        } else if !bypassesSandbox, !configuresApproval {
            bounded += ["-a", "on-request"]
        }
        bounded.append("--no-daemon")
        return bounded + kept
    }

    /// The subcommands the app starts Codex with, whose options follow them.
    static let subcommands: Set<String> = ["resume", "fork"]

    /// Options whose value is a separate argument, which must not be read as an option itself.
    static let valueOptions: Set<String> = [
        "-m", "--model", "-i", "--image", "-p", "--profile", "-C", "--cd", "--add-dir",
        "--enable", "--disable", "--remote-auth-token-env", "--env", "--local-provider",
    ]

    /// The value of `--long=value`, `-s=value` or `-svalue`, or nil when `argument` is not that
    /// option with its value attached.
    static func attachedValue(_ argument: String, long: String, short: String?) -> String? {
        if argument.hasPrefix(long + "=") { return String(argument.dropFirst(long.count + 1)) }
        guard let short, argument.hasPrefix(short), argument.count > short.count else { return nil }
        let value = argument.dropFirst(short.count)
        return String(value.hasPrefix("=") ? value.dropFirst() : value)
    }

    /// The key of a `key=value` config override, spaces around it ignored.
    static func configKey(_ override: String) -> String {
        String(override.prefix { $0 != "=" }).trimmingCharacters(in: .whitespaces)
    }
}
