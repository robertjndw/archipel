import Foundation

/// The end of a file an agent keeps appending to. Session logs and transcripts run to many
/// megabytes, and what the app wants from them is near the end.
enum FileTail {
    static func read(of url: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        // The read can start mid-line. That first line won't parse and gets skipped.
        return try? handle.readToEnd()
    }
}
