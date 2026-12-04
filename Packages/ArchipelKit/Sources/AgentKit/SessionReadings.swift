import Foundation

/// How full a session's context window is, as its agent last reported it.
public struct SessionContext: Equatable, Sendable {
    public var usedTokens: Int
    public var windowSize: Int
    /// 0...100.
    public var usedPercent: Double
    public var transcriptPath: String?
    public var model: String?

    public init(usedTokens: Int, windowSize: Int, usedPercent: Double, transcriptPath: String?, model: String?) {
        self.usedTokens = usedTokens
        self.windowSize = windowSize
        self.usedPercent = usedPercent
        self.transcriptPath = transcriptPath
        self.model = model
    }
}

/// When the prompt cache of a session goes cold, going by the last request that touched it.
public struct PromptCacheState: Equatable, Sendable {
    public var lastRequestAt: Date
    public var ttl: TimeInterval

    public init(lastRequestAt: Date, ttl: TimeInterval) {
        self.lastRequestAt = lastRequestAt
        self.ttl = ttl
    }

    public var expiresAt: Date { lastRequestAt.addingTimeInterval(ttl) }

    public func isWarm(at date: Date) -> Bool { date < expiresAt }
}
