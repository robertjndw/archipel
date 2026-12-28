import Foundation

/// The address of a repository on a server, read from what a machine says its remote is.
///
/// The owner's credentials go there, so only the plainest forms pass, and one spelling is left of
/// each. What the user is asked about is, character for character, what git gets.
public struct GitRelayAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    /// Only printable ASCII, so it can be shown as it is.
    public let description: String
    /// Lowercased. For making it stand out where the user is asked: `github.com.example.net` is a
    /// proper name, and only a person can tell that it isn't meant.
    public let host: String
    /// The repository's path without `.git`: owner and name on GitHub.
    public let path: [String]

    public enum Refusal: Error, Equatable, Sendable, LocalizedError {
        /// Not https and not ssh.
        case unsupported
        case containsPassword
        /// Characters or a host that could make it look like something else.
        case unclear

        public var errorDescription: String? {
            switch self {
            case .unsupported: String(localized: "Archipel only connects to https and ssh addresses for a repository on another machine.")
            case .containsPassword: String(localized: "The address contains a password or token. Archipel signs in with your own account and doesn't use it. Remove it from the address on the machine.")
            case .unclear: String(localized: "The address contains something that could make it look like another one.")
            }
        }
    }

    public init(_ text: String) throws(Refusal) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 1024, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { throw .unclear }
        // `ext::sh -c ...` and every other `helper::address`.
        guard !text.contains("::"), !text.hasPrefix("-") else { throw .unsupported }

        let isWeb: Bool
        let isShort: Bool
        var authority: Substring
        var rest: Substring
        if let separator = text.range(of: "://") {
            switch text[..<separator.lowerBound].lowercased() {
            case "https": isWeb = true
            case "ssh": isWeb = false
            default: throw .unsupported
            }
            isShort = false
            let afterScheme = text[separator.upperBound...]
            let slash = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
            authority = afterScheme[..<slash]
            rest = afterScheme[slash...]
        } else {
            // As git has it: a slash before the colon makes it a path on this Mac.
            guard let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") else { throw .unsupported }
            isWeb = false
            isShort = true
            authority = text[..<colon]
            rest = text[text.index(after: colon)...]
        }

        var user = ""
        if let at = authority.lastIndex(of: "@") {
            let name = authority[..<at]
            guard !name.contains(":"), !Self.looksLikeToken(name) else { throw .containsPassword }
            guard name.utf8.count <= 64, Self.isPlain(name, also: "._-"), !name.isEmpty, name.first != "-" else { throw .unclear }
            user = name + "@"
            authority = authority[authority.index(after: at)...]
        }
        var port = ""
        if !isShort, let colon = authority.lastIndex(of: ":") {
            let digits = authority[authority.index(after: colon)...]
            guard let number = UInt16(digits), number > 0, String(number) == digits else { throw .unclear }
            if number != (isWeb ? 443 : 22) { port = ":\(number)" }
            authority = authority[..<colon]
        }
        host = authority.lowercased()
        guard Self.isAcceptable(host: host, isWeb: isWeb) else { throw .unclear }

        while rest.last == "/" { rest = rest.dropLast() }
        let isAbsolute = rest.first == "/"
        var names = (isAbsolute ? rest.dropFirst() : rest).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard isShort || isAbsolute, names.first?.first != "-", names.allSatisfy(Self.isAcceptable(name:)) else { throw .unclear }
        description = (isShort ? "\(user)\(host):" : "\(isWeb ? "https" : "ssh")://\(user)\(host)\(port)") + rest

        if let last = names.last, last.hasSuffix(".git"), last != ".git" { names[names.count - 1] = String(last.dropLast(4)) }
        path = names
    }

    /// What was stored is checked like what a machine says.
    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    /// The same place with `.git` at the end, nil when it has that or is reached over ssh.
    var withSuffix: String? {
        description.hasPrefix("https://") && !description.hasSuffix(".git") ? description + ".git" : nil
    }

    private static func isPlain(_ text: some StringProtocol, also others: String) -> Bool {
        text.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || others.unicodeScalars.contains($0) }
    }

    /// A user name is fine, it picks one of the owner's accounts. Tokens are often put in its place.
    private static func looksLikeToken(_ user: Substring) -> Bool {
        let user = user.lowercased()
        return ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "x-access-token", "x-oauth-basic", "oauth2"].contains { user.hasPrefix($0) }
    }

    private static func isAcceptable(host: String, isWeb: Bool) -> Bool {
        // Underscores only occur in names from ~/.ssh/config, and so do names without a dot.
        guard host.utf8.count <= 253, isPlain(host, also: isWeb ? ".-" : ".-_") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // `xn--` is how a name in another alphabet is written, which can be drawn just like a known one.
        guard labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" && !$0.hasPrefix("xn--") }),
              labels.count > 1 || !isWeb
        else { return false }
        // Here it would be this Mac, and the machine cannot have meant that.
        if labels.last == "localhost" { return false }
        // Numbers in any other form than four plain ones are read as an address in ways nobody expects.
        guard let last = labels.last, last.first?.isNumber == true, last.allSatisfy(\.isHexDigit) || last.hasPrefix("0x") else { return true }
        let numbers = labels.compactMap { label in UInt8(label).flatMap { String($0) == label ? $0 : nil } }
        return labels.count == 4 && numbers.count == 4 && numbers[0] != 127 && numbers[0] != 0
    }

    private static func isAcceptable(name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", isPlain(name, also: "._-~+@,=%") else { return false }
        // Escapes are left to the server, except for those that hide something.
        let parts = name.split(separator: "%", omittingEmptySubsequences: false).dropFirst()
        return parts.allSatisfy { part in
            let digits = part.prefix(2)
            guard digits.count == 2, let byte = UInt8(digits, radix: 16) else { return false }
            return byte >= 0x20 && byte != 0x7F && !"./\\%".utf8.contains(byte)
        }
    }
}

/// That the owner lets this Mac sign in to `address` for a remote of a repository on a machine. The app
/// stores these.
///
/// It is about one remote, which has one address at a time. That is what tells an address that changed
/// from the one of another remote, and the machine can't go back to an old one unasked.
public struct GitRelayApproval: Hashable, Codable, Sendable {
    public var machine: UUID
    /// The folder of the main checkout, or of the bare repository, as the machine spells it. All
    /// worktrees share it.
    public var repository: String
    public var remote: String
    /// Set for a remote that is pushed to somewhere else than it is fetched from. Those are two addresses
    /// at the same time.
    public var isForPushOnly: Bool
    public var address: GitRelayAddress

    public init(machine: UUID, repository: String, remote: String, isForPushOnly: Bool = false, address: GitRelayAddress) {
        self.machine = machine
        self.repository = repository
        self.remote = remote
        self.isForPushOnly = isForPushOnly
        self.address = address
    }

    /// Whether the two can't both hold.
    func replaces(_ other: GitRelayApproval) -> Bool {
        machine == other.machine && repository == other.repository && isForPushOnly == other.isForPushOnly
            && remote.utf8.elementsEqual(other.remote.utf8) && address != other.address
    }
}
