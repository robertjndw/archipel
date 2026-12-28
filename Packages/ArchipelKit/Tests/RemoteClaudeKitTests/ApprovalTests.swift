import ACPKit
import Foundation
import RemoteFolderKit
import Testing
@testable import RemoteClaudeKit

struct ApprovalTests {
    let folder: Folder
    let approvals: ToolApprovals

    init() throws {
        folder = try Folder()
        approvals = ToolApprovals(tools: RemoteTools(commands: LocalCommands(), folder: "/srv/app"), file: folder.url.appending(path: "rules.json"))
    }

    func isApproved(_ tool: RemoteTool, _ input: JSONValue, mode: String = "default") throws -> Bool {
        let call: JSONValue = ["hook_event_name": "PreToolUse", "tool_name": .string(tool.fullName), "tool_input": input, "permission_mode": .string(mode)]
        return try decision(on: call) == "allow"
    }

    private func decision(on call: JSONValue) throws -> String? {
        let answer = try JSONDecoder().decode(JSONValue.self, from: approvals.answer(JSONEncoder().encode(call)))
        return answer["hookSpecificOutput"]?["permissionDecision"]?.stringValue
    }

    private func remember(_ tools: RemoteTool...) throws {
        try folder.write(String(decoding: JSONEncoder().encode(["permissions": ["allow": tools.map(\.fullName)]]), as: UTF8.self), to: "rules.json")
    }

    private func search(_ tool: RemoteTool, in path: String) -> JSONValue {
        tool == .list ? ["path": .string(path)] : ["path": .string(path), "pattern": "x"]
    }

    @Test func `reading in the project needs no question, and anywhere else it does`() throws {
        for path in ["a", "./a/../b", "/srv/app/a", "/srv//app/./a", "/srv/other/../app/a", "."] {
            #expect(try isApproved(.read, ["file_path": .string(path)]), "\(path)")
            for tool in [RemoteTool.list, .grep, .glob] { #expect(try isApproved(tool, search(tool, in: path)), "\(tool) \(path)") }
        }
        for path in ["/etc/passwd", "~/.ssh/id", "~", "../x", "a/../../x", "/srv/app/../x", "/srv/app2/x", "/srv", ""] {
            #expect(try !isApproved(.read, ["file_path": .string(path)]), "\(path)")
            for tool in [RemoteTool.list, .grep, .glob] { #expect(try !isApproved(tool, search(tool, in: path)), "\(tool) \(path)") }
        }
        // The pattern can name another folder than the path.
        for pattern in ["/etc/*", "~/.ssh/*", "/srv/app/../*"] { #expect(try !isApproved(.glob, ["pattern": .string(pattern), "path": "src"])) }
        #expect(try isApproved(.glob, ["pattern": "/srv/app/src/*"]) && isApproved(.list, [:]) && isApproved(.taskOutput, ["task_id": "x"]))
        #expect(try !isApproved(.read, ["file_path": 3]) && !isApproved(.read, [:]) && !isApproved(.read, ["file_path": "a", "other": "/etc/passwd"]))
    }

    @Test func `changes need one, except for edits in the mode that accepts them`() throws {
        for tool in [RemoteTool.edit, .write] {
            var input: [String: JSONValue] = ["file_path": "a", "content": "x"]
            if tool == .edit { input = ["file_path": "a", "old_string": "x", "new_string": "y"] }
            for mode in ["default", "plan", "dontAsk", "auto"] { #expect(try !isApproved(tool, .object(input), mode: mode)) }
            #expect(try isApproved(tool, .object(input), mode: "acceptEdits"))
            input["file_path"] = "/etc/hosts"
            #expect(try !isApproved(tool, .object(input), mode: "acceptEdits"))
        }
        #expect(try !isApproved(.bash, ["command": "ls"], mode: "acceptEdits") && !isApproved(.taskStop, ["task_id": "x"], mode: "acceptEdits"))
    }

    @Test func `edits of settings and hooks always ask`() throws {
        try remember(.edit, .write)
        #expect(try isApproved(.write, ["file_path": "src/a", "content": "x"]))
        for path in [
            ".git/config", "sub/.git/hooks/pre-commit", ".GIT/config", "src/../.git/config", ".git", ".claude/settings.json", ".mcp.json", ".husky/pre-commit",
            ".vscode/tasks.json", ".hu\u{17F}ky/pre-commit", "/srv/app/.gitmodules", "~/.zshrc", "/home/me/.ssh/authorized_keys",
        ] {
            for mode in ["default", "acceptEdits"] {
                let call: JSONValue = ["tool_name": .string(RemoteTool.write.fullName), "tool_input": ["file_path": .string(path), "content": "x"], "permission_mode": .string(mode)]
                #expect(try decision(on: call) == "ask", "\(path) \(mode)")
            }
        }
        for path in [".gitignore", ".github/workflows/ci.yml", "git/config"] { #expect(try isApproved(.write, ["file_path": .string(path), "content": "x"]), "\(path)") }
        let worktree = ToolApprovals(tools: RemoteTools(commands: LocalCommands(), folder: "/srv/app/.claude/worktrees/one"), file: nil)
        let call: JSONValue = ["tool_name": .string(RemoteTool.write.fullName), "tool_input": ["file_path": "a", "content": "x"], "permission_mode": "acceptEdits"]
        #expect(try String(decoding: worktree.answer(JSONEncoder().encode(call)), as: UTF8.self).contains(#""allow""#))
    }

    @Test func `what was allowed for good stays in the project`() throws {
        try remember(.read, .list, .grep, .glob, .edit, .write)
        for path in ["/var/log/app.log", "~/.aws/credentials", "../x"] {
            #expect(try !isApproved(.read, ["file_path": .string(path)]) && !isApproved(.write, ["file_path": .string(path), "content": "x"]), "\(path)")
            for tool in [RemoteTool.list, .grep, .glob] { #expect(try !isApproved(tool, search(tool, in: path)), "\(tool) \(path)") }
        }
    }

    @Test func `what the user allowed for good is allowed, by its exact name`() throws {
        let bash = RemoteTool.bash.fullName
        for (rules, isAllowed) in [
            ([bash], true), (["Bash", bash + "(ls)", bash + "2", "mcp__remote__*", "*"], false),
        ] as [([String], Bool)] {
            try folder.write(String(decoding: JSONEncoder().encode(["permissions": ["allow": rules]]), as: UTF8.self), to: "rules.json")
            #expect(try isApproved(.bash, ["command": "ls"]) == isAllowed)
            #expect(try !isApproved(.write, ["file_path": "a", "content": "x"]))
            #expect(try !isApproved(.bash, ["command": "ls"], mode: "plan"))
        }
        for text in ["", "[]", #"{"permissions":{"allow":"\#(bash)"}}"#, #"{"permissions":{"allow":["\#(bash)"],"deny":["\#(bash)"]}}"#] {
            try folder.write(text, to: "rules.json")
            #expect(try !isApproved(.bash, ["command": "ls"]), "\(text)")
        }
    }

    @Test func `anything that is not such a question gets no approval`() {
        for text in ["", "x", "[]", "{}", #"{"tool_name":"Read","tool_input":{"file_path":"a"}}"#, #"{"tool_name":"mcp__other__Read","tool_input":{"file_path":"a"}}"#] {
            #expect(approvals.answer(Data(text.utf8)) == Data("{}".utf8))
        }
    }
}
