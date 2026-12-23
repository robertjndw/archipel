import Darwin
import Foundation

/// A web address that means the computer it is opened on, `http://localhost:5173/` above all. From a
/// program on another machine it means that machine, and opening it as it is would show whatever has
/// the same port here.
public struct LoopbackAddress: Hashable, Sendable {
    public let url: URL
    public let port: Int
    private let host: String

    /// Nil for any other address. Recognizes every way to write a loopback one that a browser
    /// understands, because the text can come from a machine that is not trusted. What it can't know
    /// is a name whose owner points it at 127.0.0.1.
    public init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let raw = url.host(percentEncoded: false),
              let host = Self.reachable(raw)
        else { return nil }
        self.url = url
        self.host = host
        port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
    }

    /// The same page on another port of this Mac's loopback.
    public func on(port: Int) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        components?.host = host
        components?.port = port
        return components?.url
    }

    /// Where a page belongs whose server is reached at `new`, after it was at `old`: the same page
    /// there, or `new` for one that has not got anywhere yet. Nil once it has gone to another server
    /// or site, which has nothing to do with this.
    public static func destination(of page: URL?, from old: URL?, to new: URL) -> URL? {
        guard let page, let old else { return new }
        guard let page = LoopbackAddress(page), let old = LoopbackAddress(old), let new = LoopbackAddress(new), page.port == old.port else { return nil }
        return page.on(port: new.port)
    }

    /// The host to use instead of `raw`: the same where that is one the server is reached at. The
    /// spelling counts, because cookies and permissions of a page go by it.
    private static func reachable(_ raw: String) -> String? {
        // Browsers take full-width letters and digits for the plain ones.
        var host = raw.precomposedStringWithCompatibilityMapping.lowercased()
            .replacing("\u{3002}", with: ".")
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return host }

        // Also reads 127.1, 0x7f000001 and 2130706433.
        var v4 = in_addr()
        if inet_aton(host, &v4) != 0 { return reachable(UInt32(bigEndian: v4.s_addr)) }

        var v6 = in6_addr()
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes == Array(repeating: 0, count: 16) { return "localhost" }
        if bytes == Array(repeating: 0, count: 15) + [1] { return "[::1]" }
        // An IPv4 address inside of an IPv6 one.
        guard bytes.prefix(12) == Array(repeating: 0, count: 10) + [0xFF, 0xFF] else { return nil }
        return reachable(bytes.suffix(4).reduce(0) { $0 << 8 | UInt32($1) })
    }

    private static func reachable(_ address: UInt32) -> String? {
        // All addresses is where a server listens, and not somewhere to go.
        if address == 0 { return "localhost" }
        return address >> 24 == 127 ? "127.0.0.1" : nil
    }
}
