@testable import AgentKit
import Foundation
import Testing

/// History lists Claude's conversations from its transcripts when there is no chat adapter to
/// ask, so a folder of them has to read the way Claude's own list does.
struct ClaudeConversationsTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "claude-conversations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ lines: [String], id: String, project: String, in root: URL) throws {
        let directory = root.appending(path: "projects").appending(path: project)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: directory.appending(path: "\(id).jsonl"))
    }

    private func user(_ text: String, meta: Bool = false) -> String {
        let content = String(data: try! JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), encoding: .utf8)!
        return #"{"type":"user","isMeta":\#(meta),"message":{"role":"user","content":\#(content)}}"#
    }

    @Test func aFolderIsNamedAfterItsPathWithEverythingElseAsHyphens() {
        #expect(ClaudeConversations.projectFolderName(for: "/Users/me/My Project/app_v2.1") == "-Users-me-My-Project-app-v2-1")
        #expect(ClaudeConversations.projectFolderName(for: "/Users/me/project/") == "-Users-me-project")
        #expect(ClaudeConversations.projectFolderName(for: "/" + String(repeating: "a", count: 300)) == nil)
    }

    @Test func titlesGoByTheUsersNameThenClaudesThenTheFirstPrompt() {
        let prompt = Data((user("fix the login bug") + "\n").utf8)
        func title(_ lines: [String]) -> String? {
            ClaudeConversations.title(inTail: Data(lines.joined(separator: "\n").utf8), head: prompt)
        }
        #expect(title([]) == "fix the login bug")
        #expect(title([#"{"type":"ai-title","aiTitle":"Old name"}"#, #"{"type":"ai-title","aiTitle":"Login fix"}"#]) == "Login fix")
        #expect(title([#"{"type":"custom-title","customTitle":"Mine"}"#, #"{"type":"ai-title","aiTitle":"Login fix"}"#]) == "Mine")
        // A line cut in half by where the read started, and one that is not JSON at all.
        #expect(title([#"itle","aiTitle":"Half"}"#, "-title\" nonsense", #"{"type":"ai-title","aiTitle":"Login fix"}"#]) == "Login fix")
    }

    @Test func theFirstPromptIsWhatTheUserTyped() {
        func prompt(_ lines: [String]) -> String? {
            ClaudeConversations.title(inTail: Data(), head: Data(lines.joined(separator: "\n").utf8))
        }
        #expect(prompt([user("skill body", meta: true), user("<local-command-stdout>ok</local-command-stdout>"), user("  hello\n\nthere  ")]) == "hello there")
        #expect(prompt([user("<command-name>/clear</command-name>\n<command-message>clear</command-message>")]) == "/clear")
        #expect(prompt([#"{"type":"user","message":{"content":[{"type":"tool_result","content":"x"},{"type":"text","text":"from blocks"}]}}"#]) == "from blocks")
        #expect(prompt([#"{"type":"user","isSidechain":true,"message":{"content":"a subagent's task"}}"#]) == nil)
        #expect(prompt([user(String(repeating: "word ", count: 100))])?.count == ClaudeConversations.longestTitle + 1)
    }

    @Test func aProjectsConversationsAreItsTranscripts() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appending(path: ".claude")
        let first = "4f0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a90"
        let second = "0b0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a91"
        try write([user("first prompt"), #"{"type":"ai-title","aiTitle":"Named by Claude"}"#], id: first, project: "-work-app", in: root)
        try write([#"{"type":"mode","mode":"normal"}"#], id: second, project: "-work-app", in: root)
        // A subagent's transcript and another project's conversation are not this folder's.
        try write([user("side task")], id: "agent-a1b2c3", project: "-work-app", in: root)
        try write([user("elsewhere")], id: "1b0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a92", project: "-work-other", in: root)

        let found = try #require(ClaudeConversations.list(folder: "/work/app", configDirectory: nil, home: home))
        #expect(Set(found.map(\.id)) == [first, second])
        #expect(found.first { $0.id == first }?.title == "Named by Claude")
        #expect(found.first { $0.id == second }?.title == nil)
        #expect(found.allSatisfy { $0.updatedAt != nil })
        #expect(ClaudeConversations.list(folder: "/work/none", configDirectory: nil, home: home) == [])
    }

    @Test func theConfigDirectoryFromTheEnvironmentWins() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appending(path: "elsewhere")
        let id = "4f0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a90"
        try write([user("hi")], id: id, project: "-work-app", in: custom)
        let environment = [ClaudeUserHooks.configDirectoryVariable: custom.path(percentEncoded: false)]
        #expect(ClaudeConversations.reader.list("/work/app", environment, home)?.map(\.id) == [id])
        #expect(ClaudeConversations.reader.list("/work/app", [:], home) == [])
    }

    @Test func aRewrittenTranscriptIsReadAgain() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appending(path: ".claude")
        let id = "4f0c2a8e-9a51-4d3b-8c11-2b3f6f1e7a90"
        try write([user("first prompt")], id: id, project: "-work-app", in: root)
        #expect(ClaudeConversations.list(folder: "/work/app", configDirectory: nil, home: home)?.first?.title == "first prompt")
        try write([user("first prompt"), #"{"type":"ai-title","aiTitle":"Named since"}"#], id: id, project: "-work-app", in: root)
        #expect(ClaudeConversations.list(folder: "/work/app", configDirectory: nil, home: home)?.first?.title == "Named since")
    }
}
