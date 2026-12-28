@testable import AgentKit
import Foundation
import Testing

struct JSONTextEditTests {
    private func edit(_ text: String, _ change: (inout [String: Any]) -> Void) throws -> String? {
        let old = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        var new = old
        change(&new)
        return JSONTextEdit.rewrite(Data(text.utf8), from: old, to: new).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func anAddedMemberTakesTheIndentationOfTheFile() throws {
        let text = "{\n    \"z\": 0.10,\n    \"a\": 1.0\n}\n"
        #expect(try edit(text) { $0["new"] = ["list": [1]] } == """
        {
            "z": 0.10,
            "a": 1.0,
            "new": {
                "list": [
                    1
                ]
            }
        }

        """)
    }

    @Test func textOnOneLineStaysOnOneLine() throws {
        #expect(try edit(#"{"z": 0.1, "a": []}"#) { $0["new"] = ["b": true] } == #"{"z": 0.1, "a": [], "new": {"b": true}}"#)
    }

    @Test(arguments: [("a", #"{ "b": 2, "c": 3 }"#), ("b", #"{ "a": 1, "c": 3 }"#), ("c", #"{ "a": 1, "b": 2 }"#)])
    func aMemberIsTakenOutWithItsComma(key: String, expected: String) throws {
        #expect(try edit(#"{ "a": 1, "b": 2, "c": 3 }"#) { $0[key] = nil } == expected)
    }

    @Test func bracketsAndQuotesInStringsAreNotStructure() throws {
        let text = #"{"a": "}],\"{", "\u006bey": ["x\\", "]"], "gone": 1}"#
        #expect(try edit(text) { $0["gone"] = nil } == #"{"a": "}],\"{", "\u006bey": ["x\\", "]"]}"#)
        #expect(try edit(text) { $0["key"] = ["]", "y"] } == #"{"a": "}],\"{", "\u006bey": ["]", "y"], "gone": 1}"#)
    }

    @Test func anEmptyObjectIsFilled() throws {
        #expect(try edit("{}\n") { $0["a"] = 1 } == "{\n  \"a\": 1\n}\n")
        #expect(try edit("{\n\t\"o\": {}\n}") { $0["o"] = ["a": 1] } == "{\n\t\"o\": {\n\t\t\"a\": 1\n\t}\n}")
    }

    @Test func textThatIsNotUTF8IsRefused() throws {
        let data = try #require(#"{"a": 1}"#.data(using: .utf16))
        #expect(JSONTextEdit.rewrite(data, from: ["a": 1], to: ["a": 2]) == nil)
    }
}
