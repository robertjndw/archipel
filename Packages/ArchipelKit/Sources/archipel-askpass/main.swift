import Darwin
import Foundation

// ssh runs this with a question as its argument and takes what it prints for the answer. The app
// has the user's attention, so the question goes there, over the socket that RemoteKit's Askpass
// listens on. A failure of any kind exits with 1, which ssh takes for a no.

func fail() -> Never { exit(1) }

/// Loops over short writes and interruptions.
func writeAll(_ data: Data, to fd: Int32) -> Bool {
    var rest = data[...]
    while !rest.isEmpty {
        let count = rest.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return false }
        rest = rest.dropFirst(count)
    }
    return true
}

let environment = ProcessInfo.processInfo.environment
guard let path = environment["ARCHIPEL_ASKPASS_SOCKET"], let token = environment["ARCHIPEL_ASKPASS_TOKEN"],
      CommandLine.arguments.count > 1
else { fail() }

var request = ["token": token, "prompt": CommandLine.arguments[1]]
request["kind"] = environment["SSH_ASKPASS_PROMPT"]
guard var line = try? JSONEncoder().encode(request) else { fail() }
line.append(UInt8(ascii: "\n"))

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { fail() }
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
var on: Int32 = 1
setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard fd >= 0, connected == 0, writeAll(line, to: fd) else { fail() }

var answer = Data()
var buffer = [UInt8](repeating: 0, count: 4096)
while true {
    let count = read(fd, &buffer, buffer.count)
    if count < 0, errno == EINTR { continue }
    guard count > 0 else { break }
    answer.append(contentsOf: buffer[..<count])
}
guard answer.first == UInt8(ascii: "+") else { fail() }
exit(writeAll(answer.dropFirst() + Data("\n".utf8), to: STDOUT_FILENO) ? 0 : 1)
