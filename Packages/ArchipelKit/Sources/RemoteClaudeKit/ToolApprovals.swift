import ACPKit
import Foundation

/// Which calls need no question. Claude Code asks this server before each of them, through a hook.
///
/// Without an answer Claude goes by its own rules, and those let nothing through that is not in
/// `--allowedTools` or was allowed for the session.
struct ToolApprovals: Sendable {
    let tools: RemoteTools
    /// Where Claude notes for which tools the user chose not to be asked again. Claude itself does not
    /// read it with the options it is started with. Nil when there is no such place.
    let file: URL?

    func answer(_ request: Data) -> Data {
        guard let call = try? JSONDecoder().decode(JSONValue.self, from: request), let decision = decision(on: call) else { return Data("{}".utf8) }
        return Data(#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"\#(decision)"}}"#.utf8)
    }

    private func decision(on call: JSONValue) -> String? {
        guard let tool = RemoteTool.allCases.first(where: { .string($0.fullName) == call["tool_name"] }) else { return nil }
        let mode = call["permission_mode"]?.stringValue
        let staysInProject = tools.staysInProject(tool, call["tool_input"])
        // Said outright, since Claude would not ask once the user allowed the tool for the session.
        if [.edit, .write].contains(tool), tools.touchesProtectedPlace(tool, call["tool_input"]) { return "ask" }
        let isAllowed = switch tool {
        case .read, .glob, .grep, .list, .taskOutput: staysInProject
        case .edit, .write:
            // Claude only applies this mode to the tools it brings along, which ours stand in for.
            staysInProject && (mode == "acceptEdits" || mode != "plan" && isRemembered(tool))
        case .bash, .taskStop: mode != "plan" && isRemembered(tool)
        }
        return isAllowed ? "allow" : nil
    }

    /// Read every time, since Claude writes it while it runs. The note covers the whole tool, so it only
    /// counts for edits in the project and not at all for reading elsewhere.
    private func isRemembered(_ tool: RemoteTool) -> Bool {
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1 << 20), let rules = try? JSONDecoder().decode(JSONValue.self, from: data)["permissions"] else { return false }
        func has(_ list: String) -> Bool { rules[list]?.arrayValue?.contains(.string(tool.fullName)) == true }
        return has("allow") && !has("ask") && !has("deny")
    }
}
