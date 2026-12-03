@testable import ACPKit
import Foundation
import Testing

struct JSONKeyOrderTests {
    private func keys(_ json: String, _ path: [String]) -> [String]? {
        JSONKeyOrder.keys(in: Data(json.utf8), at: path)
    }

    @Test func keysComeInDocumentOrder() {
        #expect(keys(#"{"z":1,"a":2,"m":3}"#, []) == ["z", "a", "m"])
        #expect(keys(#" { "b" : true , "a" : null } "#, []) == ["b", "a"])
        #expect(keys("{}", []) == [])
    }

    @Test func followsThePathThroughNestedObjects() {
        let json = #"{"params":{"x":[1,{"properties":{"no":1}}],"requestedSchema":{"type":"object","properties":{"zeta":{"type":"string"},"alpha":{"type":"number","properties":{"inner":1}}}}}}"#
        #expect(keys(json, ["params", "requestedSchema", "properties"]) == ["zeta", "alpha"])
        #expect(keys(json, ["params"]) == ["x", "requestedSchema"])
    }

    @Test func stringsWithEscapesAndBracketsDoNotConfuseIt() {
        let json = #"{"a\"}":"{[\"","b\\":"\\","\u00e9t\u00e9":{"c":"]}"},"d":"\n\t"}"#
        #expect(keys(json, []) == ["a\"}", "b\\", "été", "d"])
        #expect(keys(json, ["été"]) == ["c"])
    }

    @Test func arraysAndNumbersAreSkipped() {
        let json = #"{"list":[[1,2],{"k":[]},"]",-1.5e3,true,false,null],"n":-0.25,"o":{"p":1}}"#
        #expect(keys(json, []) == ["list", "n", "o"])
        #expect(keys(json, ["o"]) == ["p"])
    }

    @Test func aDuplicatedKeyIsFollowedAtItsLastOccurrenceAndListedOnce() {
        #expect(keys(#"{"a":{"x":1},"b":2,"a":{"y":1,"z":2}}"#, ["a"]) == ["y", "z"])
        #expect(keys(#"{"a":1,"b":2,"a":3}"#, []) == ["a", "b"])
    }

    @Test func nestedKeysThatLookAlikeStayInTheirOwnObject() {
        // "properties" also appears deeper inside a field, which must not be mistaken for the
        // level the path names.
        let json = #"{"properties":{"one":{"properties":{"two":{}}},"three":{}}}"#
        #expect(keys(json, ["properties"]) == ["one", "three"])
        #expect(keys(json, ["properties", "one", "properties"]) == ["two"])
    }

    @Test func givesUpOnAnythingUnexpected() {
        #expect(keys(#"{"a":1"#, []) == nil)
        #expect(keys(#"{"a":[1,2}"#, []) == nil)
        #expect(keys(#"{"a" 1}"#, []) == nil)
        #expect(keys(#"{"a":"unterminated}"#, []) == nil)
        #expect(keys(#"[1,2]"#, []) == nil)
        #expect(keys(#"{"a":1}"#, ["missing"]) == nil)
        #expect(keys(#"{"a":[1]}"#, ["a"]) == nil)
        #expect(keys(#"{"a":{"b":1,}}"#, ["a"]) == nil)
        #expect(keys("", []) == nil)
        #expect(keys(String(repeating: "[", count: 10_000), []) == nil)
        #expect(keys(#"{"a":"# + String(repeating: "[", count: 10_000) + "}", []) == nil)
    }
}
