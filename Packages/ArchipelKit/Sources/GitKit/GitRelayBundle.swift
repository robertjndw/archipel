import Foundation

/// The start of a bundle, which says what is in it. Read before git is, so that git only ever sees
/// one with a single ref of a known name.
enum GitRelayBundle {
    /// Every commit the bundle builds on has a line. There are more of those than branches.
    private static let headerLimit = 32 << 20

    static func check(_ file: URL, holds commit: String, as ref: String) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var header = Data()
        while header.range(of: Data("\n\n".utf8)) == nil {
            guard header.count < headerLimit, let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty else { throw unusable }
            header += piece
        }
        let lines = header[..<header.range(of: Data("\n\n".utf8))!.lowerBound].split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        let isSHA256 = commit.utf8.count == 64
        // Version 3 has capabilities. One of them says that objects are left out.
        guard lines.first?.elementsEqual((isSHA256 ? "# v3 git bundle" : "# v2 git bundle").utf8) == true else { throw unusable }
        var refs = 0
        for line in lines.dropFirst() {
            switch line.first {
            case UInt8(ascii: "@") where isSHA256 && line.elementsEqual("@object-format=sha256".utf8): continue
            case UInt8(ascii: "-") where isGitObjectID(String(decoding: line.dropFirst().prefix(commit.utf8.count), as: UTF8.self)): continue
            default:
                guard line.elementsEqual("\(commit) \(ref)".utf8) else { throw unusable }
                refs += 1
            }
        }
        guard refs == 1 else { throw unusable }
    }

    private static var unusable: GitRelayError {
        .unusableCommits(String(localized: "It sent something other than what was asked for."))
    }
}

/// How far `git push --progress` is.
struct GitRelayPushProgress {
    private var pending = Data()
    private var last = -1.0

    mutating func feed(_ chunk: Data) -> Double? {
        pending.append(chunk)
        var lines = pending.split(omittingEmptySubsequences: false) { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }
        pending = Data(lines.removeLast())
        let newest = lines.compactMap { Self.fraction(in: String(decoding: $0, as: UTF8.self)) }.last
        guard let newest, newest > last else { return nil }
        last = newest
        return newest
    }

    private static func fraction(in line: String) -> Double? {
        guard line.hasPrefix("Writing objects:") else { return nil }
        return line.dropFirst("Writing objects:".count).split(separator: "%").first.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { $0 / 100 }
    }

    /// Git's own steps, which say nothing about why it failed. What the server says stays.
    static func withoutProgress(_ output: GitProcess.Output) -> GitProcess.Output {
        let steps = ["Enumerating objects:", "Counting objects:", "Compressing objects:", "Writing objects:", "Delta compression using", "Total "]
        var output = output
        output.stderr = output.stderr.split(separator: "\n")
            .filter { line in !CloneProgressParser.isNoise(line) && !steps.contains { line.hasPrefix($0) } }
            .joined(separator: "\n")
        return output
    }
}
