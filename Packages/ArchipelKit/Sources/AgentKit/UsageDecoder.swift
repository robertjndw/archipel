import ArchipelCore
import Foundation

/// Reads subscription rate limits from what the agents already expose: the JSON Claude Code passes to
/// its status line command, and the `token_count` events Codex writes to its session logs.
/// Anything missing or malformed yields nil rather than a guess.
public enum UsageDecoder {
    /// `rate_limits.five_hour` / `seven_day` from Claude's status line input. Claude only sends them for
    /// subscription accounts, after the first reply, and drops a window once it has reset.
    public static func claudeStatusLine(_ payload: [String: Any], at date: Date) -> ProviderUsage? {
        guard let limits = payload["rate_limits"] as? [String: Any] else { return nil }
        let known = [("five_hour", 5 * 60), ("seven_day", 7 * 24 * 60)]
        let windows = known.compactMap { key, minutes in
            (limits[key] as? [String: Any]).flatMap {
                window($0, percentKey: "used_percentage", minutes: minutes)
            }
        }
        guard !windows.isEmpty else { return nil }
        return ProviderUsage(provider: ClaudeAdapter.usageProvider, windows: windows, updatedAt: date)
    }

    /// The `rate_limits` object of a Codex `token_count` event. Codex names its windows primary and
    /// secondary and says how long each one is, which differs by plan.
    public static func codexRateLimits(_ limits: [String: Any], at date: Date) -> ProviderUsage? {
        let windows = ["primary", "secondary"].compactMap { key -> UsageWindow? in
            // Int(exactly:) because the plain conversion traps on NaN, infinity and anything out of
            // range, and this number comes straight out of a log file.
            guard let raw = limits[key] as? [String: Any],
                  let minutes = number(raw["window_minutes"]).flatMap({ Int(exactly: $0.rounded(.towardZero)) })
            else { return nil }
            return window(raw, percentKey: "used_percent", minutes: minutes)
        }
        guard !windows.isEmpty else { return nil }
        return ProviderUsage(provider: CodexAdapter.usageProvider, windows: windows, updatedAt: date)
    }

    /// The newest rate limits in a Codex session log (JSON lines), or nil when it has none. Dated by
    /// the log's own line, else `date`: a log can be written to long after its last reply.
    public static func latestCodexUsage(inLog data: Data, at date: Date) -> ProviderUsage? {
        let marker = Data("\"rate_limits\"".utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: marker) != nil {
            guard
                let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let payload = object["payload"] as? [String: Any],
                let limits = payload["rate_limits"] as? [String: Any],
                let usage = codexRateLimits(limits, at: resetDate(object["timestamp"]) ?? date)
            else { continue }
            return usage
        }
        return nil
    }

    /// `context_window` from Claude's status line input. Nil before the first reply, when Claude sends
    /// no `current_usage` and zero tokens, since a bar of 0 of N would only look like a measurement.
    public static func claudeContext(_ payload: [String: Any]) -> SessionContext? {
        guard let window = payload["context_window"] as? [String: Any],
              let size = integer(window["context_window_size"]), size > 0
        else { return nil }
        let used = integer(window["total_input_tokens"]) ?? 0
        guard used > 0 || !(window["current_usage"] is NSNull || window["current_usage"] == nil) else { return nil }
        let reported = number(window["used_percentage"]).flatMap { $0.isFinite ? $0 : nil }
        let percent = reported ?? Double(used) / Double(size) * 100
        return SessionContext(
            usedTokens: max(used, 0),
            windowSize: size,
            usedPercent: min(max(percent, 0), 100),
            transcriptPath: claudeTranscriptPath(payload),
            model: claudeModel(payload)
        )
    }

    /// The model from Claude's status line input. Unlike the context it is there before the first
    /// reply, so it is read on its own.
    public static func claudeModel(_ payload: [String: Any]) -> String? {
        let model = payload["model"] as? [String: Any]
        return HookDecoder.nonEmptyString(model?["display_name"]) ?? HookDecoder.nonEmptyString(model?["id"])
    }

    /// Where Claude keeps the conversation, from its status line input or any of its hooks. Known
    /// from the first of them, unlike the context, which only exists once there was a reply.
    public static func claudeTranscriptPath(_ payload: [String: Any]) -> String? {
        HookDecoder.nonEmptyString(payload["transcript_path"])
    }

    // Int(exactly:) because the plain conversion traps on NaN, infinity and anything out of range.
    private static func integer(_ value: Any?) -> Int? {
        number(value).flatMap { $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil }
    }

    private static func window(_ raw: [String: Any], percentKey: String, minutes: Int) -> UsageWindow? {
        // The status bar rounds this to an Int, which traps on NaN, infinity and a number like 1e300.
        guard let percent = number(raw[percentKey]), percent.isFinite else { return nil }
        return UsageWindow(usedPercent: min(max(percent, 0), 100), windowMinutes: minutes, resetsAt: resetDate(raw["resets_at"]))
    }

    /// Epoch seconds in both agents today; an ISO 8601 string is accepted too in case that changes.
    private static func resetDate(_ value: Any?) -> Date? {
        if let seconds = number(value) { return Date(timeIntervalSince1970: seconds) }
        if let string = value as? String {
            return (try? Date(string, strategy: .iso8601))
                ?? (try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return nil
    }

    static func number(_ value: Any?) -> Double? {
        // JSONSerialization hands back NSNumber, and Bool also bridges to it.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

/// Finds the newest Codex session logs. Codex keeps them in `$CODEX_HOME/sessions/YYYY/MM/DD/*.jsonl`,
/// in the folder of the day the conversation began, however long it goes on.
enum CodexSessionLogs {
    /// How many day folders are looked through. An older conversation is missed, but not
    /// every log ever written has to be listed after each turn.
    private static let dayLimit = 30

    static func sessionsDirectory(environment: [String: String]) -> URL {
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL.homeDirectory.appending(path: ".codex", directoryHint: .isDirectory)
        return home.appending(path: "sessions", directoryHint: .isDirectory)
    }

    /// The logs written to last, newest first.
    static func newest(in sessions: URL, limit: Int) -> [(log: URL, modified: Date)] {
        let fm = FileManager.default
        func children(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        func folders(_ url: URL) -> [URL] {
            children(url).filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        }
        // Lazy, so no folder past the last day looked through is listed.
        let days = folders(sessions).lazy.flatMap(folders).flatMap(folders).prefix(dayLimit)
        let logs = days.flatMap(children)
            .filter { $0.pathExtension == "jsonl" }
            .map { (log: $0, modified: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        return Array(logs.sorted { $0.modified > $1.modified }.prefix(limit))
    }

    /// The newest rate limits across the last few logs. A log that never got a reply has none, and one
    /// that was only opened again has old ones, so the newest file alone is not enough.
    static func latestUsage(in sessions: URL) -> ProviderUsage? {
        var latest: ProviderUsage?
        for (log, modified) in newest(in: sessions, limit: 5) {
            // Nothing in a log is newer than its last write.
            if let latest, latest.updatedAt >= modified { break }
            guard let tail = FileTail.read(of: log, maxBytes: 1 << 20),
                  let usage = UsageDecoder.latestCodexUsage(inLog: tail, at: modified)
            else { continue }
            if latest.map({ usage.updatedAt > $0.updatedAt }) ?? true { latest = usage }
        }
        return latest
    }
}
