import Foundation

/// A file pattern as Claude's own Glob and Grep take it: `*`, `?`, `[a-z]`, `{a,b}` and `**`. One
/// without a slash matches the name at any depth.
///
/// Matched here and not on the machine, where every system has other tools with other rules. The
/// names come from the machine, so matching must not blow up on any of them.
struct Glob: Sendable {
    private enum Part: Equatable {
        case any
        case one
        case scalar(Unicode.Scalar)
        case set([ClosedRange<UInt32>], isNegated: Bool)

        func matches(_ scalar: Unicode.Scalar) -> Bool {
            switch self {
            case .any: true
            case .one: true
            case let .scalar(own): own == scalar
            case let .set(ranges, isNegated): ranges.contains { $0.contains(scalar.value) } != isNegated
            }
        }
    }

    private enum Segment: Equatable {
        case folders
        case name([Part])
    }

    private let alternatives: [[Segment]]
    private let isNegated: Bool

    /// Nil when the braces stand for more patterns than anyone would write.
    init?(_ pattern: String) {
        isNegated = pattern.hasPrefix("!")
        var pattern = isNegated ? pattern.dropFirst() : pattern[...]
        while pattern.hasPrefix("./") { pattern = pattern.dropFirst(2) }
        guard let expanded = Self.expand(Array(pattern.unicodeScalars)) else { return nil }
        let slash: Unicode.Scalar = "/"
        alternatives = expanded.map { pattern in
            let isAnchored = pattern.contains(slash)
            var segments: [Segment] = pattern.split(separator: slash).map { name in
                name.elementsEqual("**".unicodeScalars) ? .folders : .name(Self.parts(Array(name)))
            }
            if pattern.last == slash { segments.append(.folders) }
            if !isAnchored, segments != [.folders] { segments.insert(.folders, at: 0) }
            return segments
        }
    }

    /// `path` is relative to the folder that is searched.
    func matches(_ path: String) -> Bool {
        let names = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true).map(Array.init)
        return alternatives.contains { Self.matches($0, names) } != isNegated
    }

    private static func matches(_ segments: [Segment], _ names: [[Unicode.Scalar]]) -> Bool {
        // reachable[n]: the segments so far can match the first n names.
        var reachable = [Bool](repeating: false, count: names.count + 1)
        reachable[0] = true
        for (index, segment) in segments.enumerated() {
            switch segment {
            case .folders:
                // At the end it stands for what is in a folder, and not for the folder.
                let needsOne = index == segments.count - 1
                var isOpen = false
                for n in reachable.indices {
                    let was = reachable[n]
                    reachable[n] = isOpen || (was && !needsOne)
                    isOpen = isOpen || was
                }
            case let .name(parts):
                for n in reachable.indices.reversed() {
                    reachable[n] = n > 0 && reachable[n - 1] && matches(parts, names[n - 1])
                }
            }
        }
        return reachable[names.count]
    }

    /// Goes back to the last `*` only, which is enough, so this is never worse than the product of
    /// the two lengths.
    private static func matches(_ parts: [Part], _ name: [Unicode.Scalar]) -> Bool {
        var part = 0, position = 0
        var star: (part: Int, position: Int)?
        while position < name.count {
            if part < parts.count, parts[part] == .any {
                star = (part, position)
                part += 1
            } else if part < parts.count, parts[part].matches(name[position]) {
                part += 1
                position += 1
            } else if let last = star {
                star = (last.part, last.position + 1)
                part = last.part + 1
                position = last.position + 1
            } else {
                return false
            }
        }
        return parts[part...].allSatisfy { $0 == .any }
    }

    private static func parts(_ text: [Unicode.Scalar]) -> [Part] {
        var result: [Part] = []
        var index = 0
        while index < text.count {
            let scalar = text[index]
            index += 1
            switch scalar {
            case "*":
                if result.last != .any { result.append(.any) }
            case "?": result.append(.one)
            case "\\" where index < text.count:
                result.append(.scalar(text[index]))
                index += 1
            case "[":
                guard let (set, end) = set(text, from: index) else {
                    result.append(.scalar(scalar))
                    break
                }
                result.append(set)
                index = end
            default: result.append(.scalar(scalar))
            }
        }
        return result
    }

    private static func set(_ text: [Unicode.Scalar], from start: Int) -> (Part, end: Int)? {
        var index = start
        let isNegated = index < text.count && (text[index] == "!" || text[index] == "^")
        if isNegated { index += 1 }
        var ranges: [ClosedRange<UInt32>] = []
        let first = index
        while index < text.count {
            // A bracket right at the start is one of the characters.
            if text[index] == "]", index > first { return (.set(ranges, isNegated: isNegated), index + 1) }
            if index + 2 < text.count, text[index + 1] == "-", text[index + 2] != "]" {
                let (low, high) = (text[index].value, text[index + 2].value)
                if low <= high { ranges.append(low...high) }
                index += 3
            } else {
                ranges.append(text[index].value...text[index].value)
                index += 1
            }
        }
        return nil
    }

    private static func expand(_ pattern: [Unicode.Scalar]) -> [[Unicode.Scalar]]? {
        var done: [[Unicode.Scalar]] = []
        var open = [pattern]
        while let next = open.popLast() {
            guard done.count + open.count < 200 else { return nil }
            guard let (range, choices) = braces(in: next) else {
                done.append(next)
                continue
            }
            for choice in choices { open.append(Array(next[..<range.lowerBound] + choice + next[range.upperBound...])) }
        }
        return done
    }

    /// The first `{a,b}`, with what is between its commas. `{a}` without one stands for itself.
    private static func braces(in text: [Unicode.Scalar]) -> (Range<Int>, [ArraySlice<Unicode.Scalar>])? {
        for start in text.indices where text[start] == "{" && (start == 0 || text[start - 1] != "\\") {
            var depth = 0
            var commas: [Int] = []
            for index in start..<text.count {
                switch text[index] {
                case "{": depth += 1
                case "}": depth -= 1
                case "," where depth == 1: commas.append(index)
                default: break
                }
                guard depth == 0 else { continue }
                guard !commas.isEmpty else { break }
                let edges = [start] + commas + [index]
                return (start..<index + 1, zip(edges, edges.dropFirst()).map { text[($0 + 1)..<$1] })
            }
        }
        return nil
    }
}

/// What Grep takes as a filter: several patterns with commas or spaces between them, as Claude writes them
/// for its own Grep. One with `!` in front leaves files out.
struct GlobList: Sendable {
    private var wanted: [Glob] = []
    private var unwanted: [Glob] = []

    /// Nil when it stands for more patterns than anyone would write.
    init?(_ text: String) {
        var patterns = Self.split(text)
        // A name can have a space or a comma in it, too.
        if patterns.count > 1, !text.contains("!") { patterns.append(text) }
        guard patterns.count <= 200 else { return nil }
        for pattern in patterns {
            guard let glob = Glob(Self.withoutLoneBraces(pattern)) else { return nil }
            if pattern.hasPrefix("!") { unwanted.append(glob) } else { wanted.append(glob) }
        }
    }

    func matches(_ path: String) -> Bool {
        (wanted.isEmpty || wanted.contains { $0.matches(path) }) && unwanted.allSatisfy { $0.matches(path) }
    }

    private static func split(_ text: String) -> [String] {
        var parts = [""]
        var depth = 0
        for character in text {
            switch character {
            case "{": depth += 1
            case "}": depth = max(depth - 1, 0)
            case ",", " ":
                if depth == 0 {
                    parts.append("")
                    continue
                }
            default: break
            }
            parts[parts.count - 1].append(character)
        }
        return parts.filter { !$0.isEmpty }
    }

    /// `*.{ts}` is meant as `*.ts`, while `Glob` takes such braces for a part of the name.
    private static func withoutLoneBraces(_ pattern: String) -> String {
        pattern.replacing(/\{([^{},]*)\}/) { $0.output.1 }
    }
}

/// The languages Claude names in Grep's `type`, as ripgrep defines them.
enum FileType {
    static let globs: [String: String] = [
        "c": "*.{c,h}", "cpp": "*.{cpp,cc,cxx,hpp,hh,hxx,h,inl}", "cs": "*.cs", "css": "*.{css,scss}", "dart": "*.dart",
        "docker": "*Dockerfile*", "elixir": "*.{ex,exs,eex,heex}", "go": "*.go", "graphql": "*.{graphql,graphqls}",
        "haskell": "*.{hs,lhs}", "html": "*.{html,htm,ejs}", "java": "*.{java,jsp}", "js": "*.{js,jsx,mjs,cjs,vue}",
        "json": "*.json", "kotlin": "*.{kt,kts}", "lua": "*.lua", "make": "{[Mm]akefile,GNUmakefile,*.mk}",
        "markdown": "*.{md,markdown,mdx}", "md": "*.{md,markdown,mdx}", "objc": "*.{h,m}", "perl": "*.{pl,pm,t}",
        "php": "*.php", "protobuf": "*.proto", "py": "*.{py,pyi}", "python": "*.{py,pyi}", "r": "*.{R,r,Rmd}", "ruby": "*.{rb,gemspec}",
        "rust": "*.rs", "scala": "*.{scala,sbt}", "sh": "*.{sh,bash,zsh,ksh}", "sql": "*.sql", "svelte": "*.svelte",
        "swift": "*.swift", "tf": "*.{tf,tfvars}", "toml": "*.toml", "ts": "*.{ts,tsx,mts,cts}", "txt": "*.txt",
        "typescript": "*.{ts,tsx,mts,cts}", "vue": "*.vue", "xml": "*.xml", "yaml": "*.{yaml,yml}", "zig": "*.zig",
    ]
}
