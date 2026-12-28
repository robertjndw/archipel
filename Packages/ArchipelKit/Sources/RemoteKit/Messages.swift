import Foundation

// The JSON that opens, describes and ends channels, as in RemoteHelper/src/proto.zig. What comes
// from the machine is decoded leniently: a field that is missing or has the wrong type gets a
// default. Only fields the bookkeeping depends on are required.

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ key: Key, as _: T.Type = T.self) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }

    func plainText(_ key: Key) -> String {
        (lenient(key, as: String.self) ?? "").plain
    }
}

enum Wording {
    static let version: UInt32 = 1

    static func encode(_ value: some Encodable) throws(RemoteError) -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw .brokenProtocol("request could not be written")
        }
    }

    static func decode<T: Decodable>(_: T.Type, from data: Data) throws(RemoteError) -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw .brokenProtocol("unreadable \(T.self)")
        }
    }
}

/// What a connected machine says about itself.
public struct RemoteSystem: Sendable, Equatable, Decodable {
    public let os: String
    public let arch: String
    /// The home folder as the machine spells it, not cleaned up: a path has to stay exact.
    public let home: String
    public let shell: String
    public let helperVersion: String
    /// The program agents there run for their hooks, in place of this Mac's `archipel-hook` and with
    /// the same arguments. An absolute path that stays the same when the helper is updated. Nil when
    /// it could not be installed. Chosen by the machine, so quote it.
    public let hookPath: String?
    /// False for a helper from before that, which another Mac with an older Archipel can have put
    /// there. It would not answer.
    let forwardsPorts: Bool
    let proto: UInt32

    private enum CodingKeys: String, CodingKey { case os, arch, home, shell, version, proto, hook, ports }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        os = container.plainText(.os)
        arch = container.plainText(.arch)
        home = container.lenient(.home) ?? ""
        shell = container.lenient(.shell) ?? "/bin/sh"
        helperVersion = container.plainText(.version)
        proto = container.lenient(.proto) ?? 0
        forwardsPorts = container.lenient(.ports) ?? false
        hookPath = container.lenient(.hook, as: String.self).flatMap { path in
            let isPlain = path.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
            return path.hasPrefix("/") && path.utf8.count <= 4096 && isPlain ? path : nil
        }
    }
}

public struct TerminalSize: Sendable, Equatable {
    public var columns: UInt16
    public var rows: UInt16
    public var pixelWidth: UInt16
    public var pixelHeight: UInt16

    public init(columns: UInt16, rows: UInt16, pixelWidth: UInt16 = 0, pixelHeight: UInt16 = 0) {
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

extension TerminalSize: Encodable {
    private enum CodingKeys: String, CodingKey {
        case columns = "cols", rows, pixelWidth = "xpixel", pixelHeight = "ypixel"
    }

    var payload: Data {
        var data = Data()
        for value in [columns, rows, pixelWidth, pixelHeight] { data.append(littleEndian: value) }
        return data
    }
}

/// The colors a program that asks gets told while no window is attached. Each is red, green, blue.
public struct TerminalTheme: Sendable, Equatable, Encodable {
    public var foreground: [UInt8]?
    public var background: [UInt8]?
    public var dark: Bool?

    /// Nil for a color that does not have exactly three parts.
    public init?(foreground: [UInt8]? = nil, background: [UInt8]? = nil, dark: Bool? = nil) {
        guard [foreground, background].allSatisfy({ $0 == nil || $0?.count == 3 }) else { return nil }
        self.foreground = foreground
        self.background = background
        self.dark = dark
    }
}

/// How a program on the machine ended.
public enum RemoteExit: Sendable, Equatable {
    case exited(Int32)
    case signaled(Int32)

    /// One number the way a shell reports it.
    public var status: Int32 {
        switch self {
        case let .exited(code): code
        case let .signaled(signal): 128 + signal
        }
    }
}

struct ExitMessage: Decodable {
    let exit: RemoteExit
    let outEnd: UInt64

    private enum CodingKeys: String, CodingKey { case code, signal, outEnd = "out_end" }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        exit = RemoteExit(code: container.lenient(.code), signal: container.lenient(.signal)) ?? .exited(255)
        outEnd = container.lenient(.outEnd) ?? 0
    }
}

extension RemoteExit {
    init?(code: UInt8?, signal: UInt8?) {
        if let signal { self = .signaled(Int32(signal)) } else if let code { self = .exited(Int32(code)) } else { return nil }
    }
}

struct FailureMessage: Decodable {
    let code: String
    let message: String

    private enum CodingKeys: String, CodingKey { case code, message }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = container.plainText(.code)
        message = container.plainText(.message)
    }

    static func error(from payload: Data) -> RemoteError {
        guard let failure = try? Wording.decode(Self.self, from: payload) else { return .refused(code: "Unknown", message: "") }
        return .refused(code: failure.code, message: failure.message)
    }
}

struct DetachedMessage: Decodable {
    let reason: String
}

struct HelloRequest: Encodable {
    let proto = Wording.version
    let idle_timeout_ms: UInt32
}

struct AttachRequest: Encodable {
    let id: String
    let window: UInt32
    var size: TerminalSize?
    var theme: TerminalTheme?
    var resume_from: UInt64 = 0
}

struct AttachReply: Decodable {
    let kind: RemoteSession.Kind
    let window: UInt32
    let in_next: UInt64
    /// Terminal: how many of the bytes that follow draw the screen anew, zero when the output goes on
    /// where it was asked to. An older helper doesn't say, and always draws it anew.
    let screen: UInt64?
    /// Terminal: the number of the byte after those.
    let out_end: UInt64?
}

struct ExecRequest: Encodable {
    let argv: [String]
    let cwd: String?
    let env: [String: String?]
    let window: UInt32
}

struct ExecReply: Decodable {
    let window: UInt32
}

struct DialRequest: Encodable {
    let port: Int
    let host: String
    let window: UInt32
}

struct DialReply: Decodable {
    let window: UInt32
}

struct PortsRequest: Encodable {
    let ports: [Int]
    let owners: Bool
}

struct PortsReply: Decodable {
    let ports: [Item]

    struct Item: Decodable {
        let port: Int
        let owners: [String]

        private enum CodingKeys: String, CodingKey { case port, owners }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            port = container.lenient(.port) ?? 0
            owners = container.lenient(.owners) ?? []
        }
    }
}

struct KillRequest: Encodable {
    let id: String
    /// Without the time an agent gets to end by itself. An older helper never gives it any.
    var now: Bool?
}

/// A session to start on a machine.
public struct RemoteSessionRequest: Sendable {
    /// Lowercase letters, digits and dashes, at most 40. Chosen here, so that after a connection
    /// that broke before the answer came, `sessions()` tells whether it was started.
    public var id: String
    public var kind: RemoteSession.Kind
    /// Nil starts the user's login shell there.
    public var argv: [String]?
    /// Nil starts in the home folder.
    public var folder: String?
    /// Set on top of the machine's own environment; nil removes a variable. Nothing of this Mac's
    /// environment is ever added.
    public var environment: [String: String?]
    public var size: TerminalSize
    public var theme: TerminalTheme?
    /// Lines of scrollback a terminal keeps.
    public var scrollback: UInt32
    /// Comes back in `sessions()`, so the app can recognize the session.
    public var note: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        kind: RemoteSession.Kind,
        argv: [String]? = nil,
        folder: String? = nil,
        environment: [String: String?] = [:],
        size: TerminalSize = TerminalSize(columns: 80, rows: 24),
        theme: TerminalTheme? = nil,
        scrollback: UInt32 = 10_000,
        note: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.argv = argv
        self.folder = folder
        self.environment = environment
        self.size = size
        self.theme = theme
        self.scrollback = scrollback
        self.note = note
    }
}

struct CreateRequest: Encodable {
    let id: String
    let kind: RemoteSession.Kind
    let argv: [String]?
    let cwd: String?
    let env: [String: String?]
    let size: TerminalSize
    let theme: TerminalTheme?
    let scrollback: UInt32
    let meta: String

    init(_ request: RemoteSessionRequest, owner: String) throws(RemoteError) {
        id = request.id
        kind = request.kind
        argv = request.argv
        cwd = request.folder
        env = request.environment
        size = request.size
        theme = request.theme
        scrollback = request.scrollback
        meta = String(decoding: try Wording.encode(Tag(owner: owner, note: request.note)), as: UTF8.self)
    }

    /// Several Macs can use one account on a machine, and each must be able to tell its own
    /// sessions from the others'.
    struct Tag: Codable {
        let owner: String
        let note: String
    }
}

/// A session as the machine describes it. Titles and folders are set by programs running there, so
/// they are something to show and never something to act on.
public struct RemoteSession: Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable { case terminal, stdio }

    public let id: String
    public let kind: Kind
    public let isRunning: Bool
    /// Some window has it open, possibly on another Mac.
    public let isAttached: Bool
    public let created: Date
    /// How its program ended, once it has.
    public let exit: RemoteExit?
    public let title: String
    /// Where the program says it is. Exact, unlike `title`, because it is a path.
    public let folder: String
    /// The program is waiting because its output isn't being read.
    public let isBlocked: Bool
    public let note: String
    /// Started through this `Machine` entry, not from another Mac.
    public let isOurs: Bool
    /// Number of the oldest output byte the session still has.
    let oldestOutput: UInt64
    /// Number of the byte after its newest one.
    let outputEnd: UInt64

    /// What a session holds before its program has to wait, as in the helper.
    static let outputLimit = 16 << 20
}

struct SessionList: Decodable {
    let items: [Item]
    /// Sessions that are there and didn't answer, so nothing more is known about them.
    let silent: Set<String>

    private enum CodingKeys: String, CodingKey { case sessions, silent }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([Skippable].self, forKey: .sessions).compactMap(\.item)
        silent = try container.decodeIfPresent(Set<String>.self, forKey: .silent) ?? []
    }

    /// One unreadable session must not hide the others.
    private struct Skippable: Decodable {
        let item: Item?
        init(from decoder: any Decoder) throws { item = try? Item(from: decoder) }
    }

    struct Item: Decodable {
        let id: String
        let kind: RemoteSession.Kind
        private let container: KeyedDecodingContainer<CodingKeys>

        private enum CodingKeys: String, CodingKey {
            case id, kind, running, attached, created, code, signal, title, pwd, blocked, meta, outEnd = "out_end", outHeld = "out_held"
        }

        init(from decoder: any Decoder) throws {
            container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            kind = try container.decode(RemoteSession.Kind.self, forKey: .kind)
            guard RemoteSession.isValidID(id) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not a session id")
            }
        }

        func session(owner: String) -> RemoteSession {
            let meta = container.lenient(.meta, as: String.self) ?? ""
            let tag = try? JSONDecoder().decode(CreateRequest.Tag.self, from: Data(meta.utf8))
            let end: UInt64 = container.lenient(.outEnd) ?? 0
            let held: UInt64 = container.lenient(.outHeld) ?? 0
            return RemoteSession(
                id: id,
                kind: kind,
                isRunning: container.lenient(.running) ?? true,
                isAttached: container.lenient(.attached) ?? false,
                created: Date(timeIntervalSince1970: TimeInterval(container.lenient(.created, as: Int64.self) ?? 0)),
                exit: RemoteExit(code: container.lenient(.code), signal: container.lenient(.signal)),
                title: container.plainText(.title),
                folder: container.lenient(.pwd) ?? "",
                isBlocked: container.lenient(.blocked) ?? false,
                note: tag?.note ?? "",
                isOurs: tag?.owner == owner,
                oldestOutput: end - min(held, end),
                outputEnd: end
            )
        }
    }
}

extension RemoteSession {
    static func isValidID(_ id: String) -> Bool {
        (1...40).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
        }
    }
}
