import Foundation

/// Two git servers over https on this Mac. `nice.example` is the one a user approves. The other holds
/// what only the owner may read, and this Mac has a login for it.
///
/// The certificate is made on the spot and not checked, and the names lead here through the owner's git
/// config. All else, up to the redirects, is what git does with a server on the internet.
final class WebServers {
    private let process = Process()
    private let base: URL

    init(_ world: RelayWorld) async throws {
        base = world.base
        try Data(Self.script.utf8).write(to: base.appending(path: "web.py"))
        try await world.mac("""
            openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 2 -subj /CN=127.0.0.1 2>/dev/null
            git -C server/o/r.git config http.receivepack true; mkdir private; git clone -q --bare server/o/r.git private/moved.git
            git -C private/moved.git config http.receivepack true; git -C private/moved.git branch secret main
            """)
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [base.appending(path: "web.py").path]
        process.currentDirectoryURL = base
        process.environment = world.environment
        // It ends when this end closes, also when the tests are killed.
        process.standardInput = Pipe()
        process.standardError = FileHandle.nullDevice
        try process.run()
        let ports = base.appending(path: "ports")
        try await waitForRelay { FileManager.default.fileExists(atPath: ports.path) }
        let numbers = try String(contentsOf: ports, encoding: .utf8).split(separator: " ")
        try await world.mac("""
            git config --global http.sslVerify false
            git config --global url.https://127.0.0.1:\(numbers[0])/.insteadOf https://nice.example/
            git config --global credential.https://127.0.0.1:\(numbers[1]).helper '!f() { echo "$1" >> '"'$PWD/helper'"'; echo username=me; echo password=secret; }; f'
            """)
    }

    deinit { process.terminate() }

    /// What the server with the private repository was asked, a line each.
    var askedElsewhere: String { (try? String(contentsOf: base.appending(path: "elsewhere"), encoding: .utf8)) ?? "" }

    var usedLogin: Bool { FileManager.default.fileExists(atPath: base.appending(path: "helper").path) }

    private static let script = #"""
        import os, ssl, subprocess, sys, threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        class Handler(BaseHTTPRequestHandler):
            root = "server"

            def redirect(self, code, to):
                self.send_response(code)
                self.send_header("Location", to)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def answer(self):
                path, _, query = self.path.partition("?")
                for old in ("/o/moved/", "/o/renamed.git/", "/o/renamed/"):
                    if path.startswith(old): return self.redirect(302, "https://127.0.0.1:%d/moved.git/%s" % (other.server_port, self.path[len(old):]))
                if path.startswith("/o/r/"):
                    return self.redirect(301, "/o/r.git/" + self.path[len("/o/r/"):])
                self.backend(path, query)

            def backend(self, path, query):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if self.headers.get("Transfer-Encoding") == "chunked":
                    while (size := int(self.rfile.readline(), 16)):
                        body += self.rfile.read(size)
                        self.rfile.readline()
                    self.rfile.readline()
                env = dict(os.environ, GIT_PROJECT_ROOT=os.path.abspath(self.root), GIT_HTTP_EXPORT_ALL="1", PATH_INFO=path, QUERY_STRING=query,
                    REQUEST_METHOD=self.command, CONTENT_TYPE=self.headers.get("Content-Type", ""), HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", ""),
                    GIT_PROTOCOL=self.headers.get("Git-Protocol", ""), REMOTE_USER="me", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_COUNT="1",
                    GIT_CONFIG_KEY_0="safe.directory", GIT_CONFIG_VALUE_0="*")
                out = subprocess.run(["/usr/bin/git", "http-backend"], input=body, env=env, stdout=subprocess.PIPE).stdout
                head, _, body = out.partition(b"\r\n\r\n")
                fields = [line.split(": ", 1) for line in head.decode().split("\r\n") if line]
                status = [value for name, value in fields if name == "Status"]
                self.send_response(int(status[0].split()[0]) if status else 200)
                for name, value in fields:
                    if name != "Status": self.send_header(name, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            do_GET = do_POST = answer
            def log_message(self, *args): pass

        class Private(Handler):
            root = "private"

            def answer(self):
                login = self.headers.get("Authorization")
                with open("elsewhere", "a") as log: log.write("%s %s\n" % (self.path, login))
                if login: return self.backend(*self.path.partition("?")[::2])
                self.send_response(401)
                self.send_header("WWW-Authenticate", "Basic realm=x")
                self.send_header("Content-Length", "0")
                self.end_headers()

            do_GET = do_POST = answer

        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain("cert.pem", "key.pem")
        servers = [ThreadingHTTPServer(("127.0.0.1", 0), handler) for handler in (Handler, Private)]
        other = servers[1]
        for server in servers:
            server.socket = context.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
        with open("ports.new", "w") as ports: ports.write("%d %d" % (servers[0].server_port, other.server_port))
        os.rename("ports.new", "ports")
        sys.stdin.read()
        """#
}
