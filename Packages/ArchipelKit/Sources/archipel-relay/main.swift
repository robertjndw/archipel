import Darwin

// Ghostty only shows what a program writes to its pty. For a session on another machine this is
// that program: it writes what the app sends and sends what comes in, unchanged, over the socket of
// RemoteKit's RemoteTerminalRelay. Everything that takes thought happens over there.
//
// A message is a type, the length of the rest (4 bytes, little endian) and the rest. To the app:
//   H token   S columns, rows, width, height (2 bytes each)   I input   W the last output is written
// From the app:
//   O output   G how many more bytes of input it takes (4 bytes)   X status to exit with

/// Not a status the session or the app gives us: the app is gone or was never there.
let noApp: Int32 = 255
var original = termios()
var isRaw = false

@MainActor func leave(_ status: Int32) -> Never {
    if isRaw {
        // Waits for the output to be read and throws away input nobody will read any more. If
        // neither happens, the alarm ends us.
        alarm(2)
        tcsetattr(tty, TCSAFLUSH, &original)
    }
    exit(status)
}

nonisolated(unsafe) var signalPipe: Int32 = -1

nonisolated func passSignal(_ number: Int32) {
    let saved = errno
    var byte = UInt8(number)
    _ = write(signalPipe, &byte, 1)
    errno = saved
}

/// Bytes on their way out.
struct Buffer {
    private var bytes: [UInt8] = []
    private var start = 0
    var count: Int { bytes.count - start }

    mutating func append(_ more: some Collection<UInt8>) { bytes.append(contentsOf: more) }

    /// Writes what `fd` takes right now. False when it is closed.
    mutating func write(to fd: Int32) -> Bool {
        while count > 0 {
            let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + start, count) }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN { break }
            guard written > 0 else { return false }
            start += written
        }
        if count == 0 {
            bytes.removeAll(keepingCapacity: true)
            start = 0
        }
        return true
    }
}

func little(_ value: Int, bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }

@MainActor func send(_ type: Character, _ payload: some Collection<UInt8>) {
    toApp.append([type.asciiValue!] + little(payload.count, bytes: 4))
    toApp.append(payload)
}

@MainActor func sendSize() {
    var size = winsize()
    guard ioctl(tty, TIOCGWINSZ, &size) == 0 else { return }
    send("S", [size.ws_col, size.ws_row, size.ws_xpixel, size.ws_ypixel].flatMap { little(Int($0), bytes: 2) })
}

guard let path = getenv("ARCHIPEL_RELAY_SOCKET").map({ String(cString: $0) }),
      let token = getenv("ARCHIPEL_RELAY_TOKEN").map({ String(cString: $0) }),
      let name = ttyname(STDIN_FILENO)
else { exit(noApp) }

// Opened again, because not blocking is a property the shell around us would share.
let tty = open(name, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
guard tty >= 0, tcgetattr(tty, &original) == 0 else { exit(noApp) }

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { exit(noApp) }
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
let app = socket(AF_UNIX, SOCK_STREAM, 0)
var on: Int32 = 1
setsockopt(app, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(app, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard app >= 0, connected == 0 else { exit(noApp) }
_ = fcntl(app, F_SETFL, O_NONBLOCK)

// Signals as bytes in a pipe, so that they are seen by `poll`.
var signals: [Int32] = [0, 0]
guard pipe(&signals) == 0 else { exit(noApp) }
signals.forEach { _ = fcntl($0, F_SETFL, O_NONBLOCK) }
signalPipe = signals[1]
[SIGWINCH, SIGTERM, SIGINT].forEach { signal($0, passSignal) }
// Whoever started us may have blocked or ignored signals, and a program inherits that.
signal(SIGHUP, SIG_DFL)
var none = sigset_t()
sigemptyset(&none)
sigprocmask(SIG_SETMASK, &none, nil)

var raw = original
cfmakeraw(&raw)
guard tcsetattr(tty, TCSANOW, &raw) == 0 else { exit(noApp) }
isRaw = true

var toApp = Buffer()
var toTerminal = Buffer()
var fromApp: [UInt8] = []
/// Output that the app has not been told is written.
var isOwed = false
var allowed = 0
var status: Int32?
var scratch = [UInt8](repeating: 0, count: 64 * 1024)

/// Takes the complete messages out of `fromApp`.
@MainActor func handle() {
    var at = 0
    while fromApp.count - at >= 5 {
        let count = (0..<4).reduce(0) { $0 | Int(fromApp[at + 1 + $1]) << ($1 * 8) }
        guard fromApp.count - at - 5 >= count else { break }
        let payload = fromApp[(at + 5)..<(at + 5 + count)]
        switch fromApp[at] {
        case UInt8(ascii: "O"):
            toTerminal.append(payload)
            isOwed = true
        case UInt8(ascii: "G"): allowed += payload.reversed().reduce(0) { $0 << 8 | Int($1) }
        case UInt8(ascii: "X"): status = Int32(payload.first ?? 0)
        default: break
        }
        at += 5 + count
    }
    fromApp.removeFirst(at)
}

send("H", Array(token.utf8))
sendSize()

while true {
    guard toApp.write(to: app) else { leave(noApp) }
    guard toTerminal.write(to: tty) else { leave(noApp) }
    if toTerminal.count == 0 {
        if isOwed {
            isOwed = false
            send("W", [])
            continue
        }
        if let status { leave(status) }
    }

    // Input that the app has no room for stays in the pty, where it stops Ghostty.
    let reads = allowed > 0 && toApp.count < scratch.count
    var waiting = [
        pollfd(fd: app, events: Int16(POLLIN | (toApp.count > 0 ? POLLOUT : 0)), revents: 0),
        pollfd(fd: tty, events: Int16((reads ? POLLIN : 0) | (toTerminal.count > 0 ? POLLOUT : 0)), revents: 0),
        pollfd(fd: signals[0], events: Int16(POLLIN), revents: 0),
    ]
    // Asked for nothing, macOS does not report that a pty hung up either. SIGHUP should end us then,
    // but looking now and then is safer.
    let isBlind = waiting[1].events == 0
    let found = poll(&waiting, 3, isBlind ? 1000 : -1)
    guard found >= 0 || errno == EINTR else { leave(noApp) }
    if isBlind, found == 0 {
        waiting[1].events = Int16(POLLIN)
        poll(&waiting[1], 1, 0)
    }

    if waiting[2].revents != 0 {
        let count = max(read(signals[0], &scratch, scratch.count), 0)
        let received = Set(scratch[..<count])
        if received.contains(UInt8(SIGTERM)) || received.contains(UInt8(SIGINT)) { leave(noApp) }
        if !received.isEmpty { sendSize() }
    }
    if waiting[0].revents != 0 {
        let count = read(app, &scratch, scratch.count)
        guard count > 0 || (count < 0 && [EAGAIN, EINTR].contains(errno)) else { leave(noApp) }
        if count > 0 {
            fromApp.append(contentsOf: scratch[..<count])
            handle()
        }
    }
    if waiting[1].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { leave(noApp) }
    if reads, waiting[1].revents & Int16(POLLIN) != 0 {
        let count = read(tty, &scratch, min(scratch.count, allowed))
        // Without a terminal nothing is left to do. The session on the machine stays.
        guard count > 0 || (count < 0 && [EAGAIN, EINTR].contains(errno)) else { leave(noApp) }
        if count > 0 {
            allowed -= count
            send("I", scratch[..<count])
        }
    }
}
