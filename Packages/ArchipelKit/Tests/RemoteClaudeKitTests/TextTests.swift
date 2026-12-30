import Foundation
import TestSupport
import Testing
@testable import RemoteClaudeKit

struct TextTests {
    @Test(arguments: [
        ("*.ts", ["a.ts", "x/y/a.ts"], ["a.tsx", "ts"]),
        ("src/*.ts", ["src/a.ts"], ["src/x/a.ts", "b/src/a.ts"]),
        ("src/**", ["src/a", "src/b/c"], ["src", "x/src/a"]),
        ("src/**/*.{ts,tsx}", ["src/a.ts", "src/b/c.tsx"], ["src/a.js", "a.ts"]),
        ("**/a?[0-9].c", ["ab1.c", "x/aé9.c"], ["a1.c", "abc.c"]),
        ("[!a]*", ["b", "x/b"], ["a", "ab"]),
        ("!*.ts", ["a.js"], ["a.ts"]),
        ("a{b,c{d,e}}f", ["abf", "acdf", "acef"], ["acf", "a"]),
        ("\\*", ["*"], ["a"]),
        ("[]x]", ["]", "x"], ["y"]),
        ("{a}", ["{a}"], ["a"]),
        ("**", ["a", "b/c"], []),
        ("[z", ["[z"], ["z"]),
    ])
    func `file patterns`(pattern: String, yes: [String], no: [String]) throws {
        let glob = try #require(Glob(pattern))
        for path in yes { #expect(glob.matches(path), "\(path)") }
        for path in no { #expect(!glob.matches(path), "\(path)") }
    }

    @Test(arguments: [
        ("*.ts,*.tsx", ["a.ts", "x/b.tsx"], ["a.js"]),
        ("*.ts *.tsx", ["a.ts", "x/b.tsx"], ["a.js"]),
        ("*.{ts,tsx}, *.js", ["a.ts", "b.tsx", "c.js"], ["d.c"]),
        ("*.{ts}", ["a.ts"], ["a.{ts}", "a.js"]),
        ("*.ts,!*.test.ts", ["a.ts"], ["a.test.ts", "a.js"]),
        ("!*.ts", ["a.js"], ["a.ts"]),
        ("odd name.ts", ["odd name.ts"], ["a.ts"]),
        (" , ", ["a"], []),
    ])
    func `several file patterns in one filter`(text: String, yes: [String], no: [String]) throws {
        let list = try #require(GlobList(text))
        for path in yes { #expect(list.matches(path), "\(path)") }
        for path in no { #expect(!list.matches(path), "\(path)") }
    }

    @Test func `no pattern and no name takes long to match`() {
        let name = String(repeating: "a", count: 3000)
        let elapsed = processorTime {
            #expect(Glob(String(repeating: "*a", count: 40) + "b")?.matches(name) == false)
            #expect(Glob(String(repeating: "**/", count: 100) + "b")?.matches(Array(repeating: "a", count: 2000).joined(separator: "/")) == false)
            #expect(Glob(String(repeating: "{a,b}", count: 30)) == nil)
        }
        #expect(elapsed < .seconds(5))
    }

    @Test(arguments: [
        ("\\d+\\s\\w", "[0-9]+[[:space:]][[:alnum:]_]"), ("\\S\\D", "[^[:space:]][^0-9]"), ("a.*?b+?", "a.*b+"), ("(?:a|b)??", "(a|b)?"),
        ("x{2,3}?", "x{2,3}"), ("[\\w.-]", "[[:alnum:]_.-]"), ("[\\]a]", "[]a]"), ("[^\\]\\-]", "[^]-]"), ("[\\^]", "\\^"), ("[a^]", "[a^]"),
        ("[[:alpha:]]", "[[:alpha:]]"), ("\\/\\\"\\-", "/\"-"), ("\\.\\{\\}", "\\.\\{\\}"), ("a\\tb", "a\tb"), ("\\bfoo\\b", "\\bfoo\\b"), ("[+--]", "[+-]"),
        ("[!-\\/]", "[!-/]"), ("[\\[.]", "[.[]"), ("[^\\[:]", "[^:[]"), ("[\\^\\[]", "[[^]"), ("[+-\\]]", "[]+-\\]"), ("[\\]-a]", "[]_-a^]"),
    ])
    func `search patterns are put into grep's words`(pattern: String, expected: String) throws {
        #expect(try SearchPattern(pattern).text == expected)
    }

    @Test func `search patterns grep cannot do are refused`() throws {
        for pattern in ["(?=a)", "(?<n>a)", "a\\nb", "a\nb", "\\p{L}", "[a", "a\\", "[\\n]", "[z-a]", "[a-\\w]", "[[ab]c]", "[a-[]", "[a-z&&b]", "[a-z--b]", "[a-z~~b]"] { #expect(throws: ToolFailure.self) { try SearchPattern(pattern) } }
        #expect(try SearchPattern("(?i)abc") == { var pattern = try SearchPattern("abc"); pattern.ignoresCase = true; return pattern }())
    }

    @Test func `nothing in a result does anything to the terminal`() {
        #expect(ToolText.clean("a\u{1B}[31mb\u{1B}]52;c;eA==\u{07}c\u{1B}]0;t\u{1B}\\d\u{1B}Pq\u{1B}\\e\u{9B}1mf\u{08}g") == "abcde1mfg")
        #expect(ToolText.clean("10%\r20%\r\nx\u{202E}y") == "10%\n20%\nxy")
        #expect(ToolText.clean("\u{1B}]never ends\nrest") == "\nrest")
        #expect(ToolText.clean("\u{1B}[\u{1B}") == "" || !ToolText.clean("\u{1B}[\u{1B}").contains("\u{1B}"))
        #expect(ToolText.visible("a\u{1B}[0m\u{9B}\r\n") == "a␛[0m\u{FFFD}␍\n")
        #expect(ToolText.line(" a\n\u{1B}[1m b ") == "a b")
        #expect(ToolText.name(Data("a\nb".utf8)) == "\"a\\nb\"")
    }

    @Test func `long output keeps its beginning and end`() {
        var excerpt = OutputExcerpt(limit: 300)
        for index in 0..<10_000 { excerpt.append(Data("\(index)\n".utf8)) }
        #expect(excerpt.text.hasPrefix("0\n1\n") && excerpt.text.hasSuffix("9999\n"))
        #expect(excerpt.text.count < 400)
        #expect(excerpt.lastLine == "9999")
        var short = OutputExcerpt(limit: 300)
        short.append(Data(repeating: 0x61, count: 300))
        #expect(short.text.count == 300)
    }
}
