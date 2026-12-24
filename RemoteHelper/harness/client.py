"""Speaks the archipel-remote protocol, standing in for Archipel."""
import json, os, queue, random, shlex, signal, struct, subprocess, sys, threading, time

# Not in the checkout: a unix socket path has to stay under 104 bytes on macOS.
ROOT = os.environ.get("RIG_DIR", f"/private/tmp/archipel-rig-{os.getuid()}")
HELPER = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PREAMBLE = b"\x00ARCHIPEL-REMOTE\x01\n"
T = dict(hello=1, hello_ok=2, ping=3, pong=4, err=5, list=6, list_ok=7, ports=8, ports_ok=9,
         create=0x10, create_ok=0x11, attach=0x12, attach_ok=0x13, exec=0x14, exec_ok=0x15, kill=0x16, dial=0x17, dial_ok=0x18,
         data=0x20, data_at=0x21, ack=0x22, window=0x23, eof=0x24, resize=0x25, signal=0x26, exit=0x27, stderr_tail=0x28, report=0x29, report_ack=0x2a,
         detach=0x30, detached=0x31, close=0x32)
NAME = {v: k for k, v in T.items()}


class Failure(Exception):
    pass


class Target:
    """linux, amd64 or mac: how to reach it and what is where."""
    def __init__(self, name):
        self.name = name
        self.mac = name == "mac"
        self.base = f"{ROOT}/m" if self.mac else "/home/dev/.archipel-remote"
        self.bin = f"{self.base}/archipel-remote"
        self.hook = f"{self.base}/archipel-hook"
        self.dir = f"{ROOT}/r" if self.mac else None
        self.t = f"{self.base}/t"
        self.python = "/usr/bin/python3" if not self.mac else sys.executable

    def ssh(self, *cmd):
        return ["ssh", "-F", f"{ROOT}/state/{self.name}.ssh", self.name, *cmd]

    def bridge(self):
        return self.ssh(self.bin, "bridge", *(["--dir", self.dir] if self.dir else []))

    def run(self, cmd, check=True):
        # The far shell greets first, so our own output starts at a marker. It
        # may be fish, so the command itself goes to sh.
        r = subprocess.run(self.ssh("sh -c " + shlex.quote("echo '@@'; " + cmd)), capture_output=True, text=True, timeout=60)
        if check and r.returncode: raise Failure(f"{cmd}: {r.returncode} {r.stderr}")
        return r.stdout.split("@@\n", 1)[1]


class Link:
    """One ssh connection and everything multiplexed over it."""
    def __init__(self, target, idle_ms=20000, ping=True):
        self.p = subprocess.Popen(target.bridge(), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        self.lock = threading.Lock()
        self.channels, self.next, self.alive = {}, 1, True
        self.garbage = b""
        self.hello = queue.Queue(); self.pongs = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.send("hello", 0, json.dumps({"proto": 1, "idle_timeout_ms": idle_ms}).encode())
        self.info = self.hello.get(timeout=30)
        if isinstance(self.info, Exception): raise self.info
        if ping: threading.Thread(target=self._ping, args=(idle_ms / 3000,), daemon=True).start()

    def _ping(self, every):
        while self.alive:
            time.sleep(every)
            try: self.send("ping", 0, b"")
            except (OSError, ValueError): return

    def send(self, t, channel, payload=b"", flags=0):
        data = memoryview(struct.pack("<BBHII", T[t], flags, 0, channel, len(payload)) + payload)
        with self.lock:
            while data:
                n = self.p.stdin.write(data)
                data = data[n:]

    def _read(self):
        f = self.p.stdout.fileno()
        buf = bytearray()
        try:
            while PREAMBLE not in buf:
                d = os.read(f, 65536)
                if not d: raise Failure("no preamble: %r %r" % (bytes(buf), self.p.stderr.read()))
                buf += d
            i = buf.index(PREAMBLE)
            self.garbage = bytes(buf[:i]); del buf[:i + len(PREAMBLE)]
            while True:
                pos = 0
                while len(buf) - pos >= 12:
                    t, flags, _, ch, n = struct.unpack_from("<BBHII", buf, pos)
                    if len(buf) - pos < 12 + n: break
                    payload = bytes(buf[pos + 12:pos + 12 + n]); pos += 12 + n
                    self._frame(NAME.get(t, t), flags, ch, payload)
                del buf[:pos]
                d = os.read(f, 262144)
                if not d: break
                buf += d
        except Exception as e:
            self.hello.put(e)
        self.alive = False
        self.hello.put(Failure("closed"))
        for c in list(self.channels.values()): c.on_gone()

    def _frame(self, t, flags, ch, payload):
        if t == "hello_ok": return self.hello.put(json.loads(payload))
        if t == "pong": return self.pongs.put((time.perf_counter(), payload))
        if ch == 0 and t == "err": return self.hello.put(Failure(payload.decode()))
        c = self.channels.get(ch)
        if c: c.on_frame(t, flags, payload)

    def open(self, channel):
        with self.lock:
            n = self.next; self.next += 1
            self.channels[n] = channel
        return n

    def ask(self, t, body=None, timeout=30):
        c = Reply(); n = self.open(c)
        self.send(t, n, json.dumps(body).encode() if body is not None else b"")
        t, payload = c.q.get(timeout=timeout)
        del self.channels[n]
        if t == "err": raise Failure(json.loads(payload))
        if t == "gone": raise Failure("gone")
        return json.loads(payload)

    def create(self, **spec): return self.ask("create", spec)
    def list(self): return {s["id"]: s for s in self.ask("list")["sessions"]}
    def end(self, id): return self.ask("kill", {"id": id})

    def rtt(self):
        t = time.perf_counter(); self.send("ping", 0, b"x")
        while True:  # The regular pings are answered into the same queue.
            at, payload = self.pongs.get(timeout=30)
            if payload == b"x": return at - t

    def kill(self):
        self.p.send_signal(signal.SIGKILL); self.p.wait()
        while self.alive: time.sleep(0.001)

    def state(self, id):
        """For a timeout: did the connection die, or does someone wait for the wrong thing?"""
        if self.p.poll() is not None or not self.alive: return f"ssh gone, exit {self.p.poll()}, {self.p.stderr.read()!r}"
        try: return f"rtt {self.rtt():.3f}s, session {self.list().get(id)}"
        except Exception as e: return f"connected but silent: {e!r}"

    def close(self):
        self.p.stdin.close()
        try: self.p.wait(10)
        except subprocess.TimeoutExpired: self.p.kill()


class Reply:
    def __init__(self): self.q = queue.Queue()
    def on_frame(self, t, flags, payload): self.q.put((t, payload))
    def on_gone(self): self.q.put(("gone", b""))


class Emulator:
    """The window: Ghostty's VT core in a process of its own."""
    def __init__(self, cols=80, rows=24):
        self.cols, self.rows = cols, rows
        self.p = subprocess.Popen([f"{HELPER}/zig-out/bin/vt-dump", str(cols), str(rows)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lock = threading.Lock()

    def _ask(self, op, payload=b""):
        with self.lock:
            self.p.stdin.write(op + struct.pack("<I", len(payload)) + payload); self.p.stdin.flush()
            n, = struct.unpack("<I", self.p.stdout.read(4))
            return self.p.stdout.read(n)

    def feed(self, data): return self._ask(b"D", data)
    def resize(self, cols, rows): self.cols, self.rows = cols, rows; self._ask(b"R", struct.pack("<HH", cols, rows))
    def dump(self): return self._ask(b"S").decode("utf8", "replace")
    def screen(self): return self._ask(b"P").decode("utf8", "replace")
    def close(self): self.p.stdin.close(); self.p.stdout.close(); self.p.wait()


class Input:
    """What was typed or said. Kept until the session has it, and sent again after a reconnect.
    Also what the session's hooks reported, which works the same way round."""
    def __init__(self):
        self.sent = b""; self.sent_base = None; self.lock = threading.Lock()
        self.reports = []; self.last_report = self.repeated = 0; self.piece = b""; self.report_acks = lambda: True

    def reported(self, flags, payload):
        number, = struct.unpack_from("<Q", payload); self.piece += payload[8:]
        if flags & 1: return
        blob, self.piece = self.piece, b""
        assert self.exit is None, "a report after the exit"
        if number > self.last_report:
            self.last_report = number
            self.reports.append((blob[1:1 + blob[0]].decode(), json.loads(blob[1 + blob[0]:])))
        else: self.repeated += 1
        if self.report_acks(): self.link.send("report_ack", self.ch, struct.pack("<Q", self.last_report))

    def push(self, data):
        with self.lock:
            at = (self.sent_base or 0) + len(self.sent); self.sent += data
            if self.ok and not self.gone:
                try: self._send(at, data)
                except OSError: pass

    def attached(self, ok):
        with self.lock:
            if self.sent_base is None: self.sent_base = ok["in_next"]  # Someone may have typed here before us.
            self._drop(ok["in_next"])
            if self.sent: self._send(self.sent_base, self.sent)
            self.ok = ok; self.piece = b""

    def acked(self, payload):
        with self.lock: self._drop(struct.unpack("<Q", payload)[0])

    def _drop(self, upto):
        n = upto - self.sent_base
        if n > 0: self.sent = self.sent[n:]; self.sent_base = upto

    def _send(self, at, data): self.link.send("data_at", self.ch, struct.pack("<Q", at) + data)


class Terminal(Input):
    """A tab. Outlives its connections, like Archipel's."""
    def __init__(self, id, cols=80, rows=24, window=128 * 1024, emulate=True, hold=False):
        super().__init__(); self.id, self.window = id, window
        self.emu = Emulator(cols, rows) if emulate else None
        self.size = (cols, rows)
        self.exit = self.link = None; self.received = 0; self.first = b""
        self.hold = hold  # Take data but never allow more: a client that stalled.
        self.cond = threading.Condition(); self.tail = b""; self.err = None

    def attach(self, link, wait=True):
        self.link, self.ok, self.err, self.exit, self.reason = link, None, None, None, None
        self.count = self.owed = 0; self.gone = False; self.tail = b""
        self.ch = link.open(self)
        c, r = self.size
        link.send("attach", self.ch, json.dumps({"id": self.id, "window": self.window, "size": {"cols": c, "rows": r, "xpixel": c * 8, "ypixel": r * 16}}).encode())
        if wait:
            self.until(lambda: self.ok or self.err or self.gone)
            if self.err: raise Failure(self.err)
        return self

    def on_frame(self, t, flags, payload):
        try: self._on(t, flags, payload)
        except OSError: pass
        with self.cond: self.cond.notify_all()

    def _on(self, t, flags, payload):
        if t == "data":
            self.count += len(payload); self.received += len(payload)
            self.at = time.perf_counter()
            self.tail = (self.tail + payload)[-4096:]
            reply = self.emu.feed(payload) if self.emu else b""
            if flags & 1: self.link.send("data", self.ch, struct.pack("<Q", self.count) + reply, flags=1)
            elif reply: self.push(reply)
            self.owed += len(payload)
            if self.owed >= self.window // 2 and not self.hold:
                self.link.send("window", self.ch, struct.pack("<I", self.owed)); self.owed = 0
        elif t == "attach_ok": self.attached(json.loads(payload))
        elif t == "ack": self.acked(payload)
        elif t == "report": self.reported(flags, payload)
        elif t == "exit": self.exit = json.loads(payload)
        elif t == "detached": self.reason = json.loads(payload)["reason"]
        elif t == "err": self.err = json.loads(payload)

    def on_gone(self):
        self.gone = True
        with self.cond: self.cond.notify_all()

    def until(self, test, timeout=60):
        end = time.monotonic() + timeout
        with self.cond:
            while not test():
                left = end - time.monotonic()
                if left <= 0: raise Failure(f"{self.id}: timed out; err={self.err} {self.link.state(self.id)} tail={self.tail[-200:]!r}")
                self.cond.wait(min(left, 0.2))
        return self

    def type(self, text): self.push(text if isinstance(text, bytes) else text.encode())
    def resize(self, cols, rows):
        self.size = (cols, rows)
        if self.emu: self.emu.resize(cols, rows)
        self.link.send("resize", self.ch, struct.pack("<HHHH", cols, rows, cols * 8, rows * 16))
    def shows(self, text, timeout=60): return self.until(lambda: text in self.emu.screen(), timeout)
    def detach(self): self.link.send("detach", self.ch); self.until(lambda: self.reason)
    def forget(self): self.link.send("close", self.ch); self.until(lambda: self.reason)


class Agent(Input):
    """A chat. Keeps its place in both directions across connections."""
    def __init__(self, id, window=128 * 1024, ack_every=1):
        super().__init__(); self.id, self.window, self.ack_every = id, window, ack_every
        self.next = 0; self.partial = b""; self.lines = []
        self.cond = threading.Condition()

    def attach(self, link, wait=True):
        self.link, self.ok, self.err, self.exit, self.reason, self.gone = link, None, None, None, None, False
        self.owed = self.frames = 0; self.stderr = None
        self.ch = link.open(self)
        link.send("attach", self.ch, json.dumps({"id": self.id, "window": self.window, "resume_from": self.next}).encode())
        if wait:
            self.until(lambda: self.ok or self.err or self.gone)
            if self.err: raise Failure(self.err)
        return self

    def on_frame(self, t, flags, payload):
        try: self._on(t, flags, payload)
        except OSError: pass
        with self.cond: self.cond.notify_all()

    def _on(self, t, flags, payload):
        if t == "data_at":
            at, = struct.unpack_from("<Q", payload); data = payload[8:]
            assert at == self.next, f"gap or repeat: {at} != {self.next}"
            self.next += len(data)
            *lines, self.partial = (self.partial + data).split(b"\n")
            self.lines += lines
            self.frames += 1; self.owed += len(data)
            if self.frames % self.ack_every == 0: self.link.send("ack", self.ch, struct.pack("<Q", self.next))
            if self.owed >= self.window // 2: self.link.send("window", self.ch, struct.pack("<I", self.owed)); self.owed = 0
        elif t == "attach_ok": self.attached(json.loads(payload))
        elif t == "ack": self.acked(payload)
        elif t == "report": self.reported(flags, payload)
        elif t == "exit": self.exit = json.loads(payload)
        elif t == "stderr_tail": self.stderr = payload
        elif t == "detached": self.reason = json.loads(payload)["reason"]
        elif t == "err": self.err = json.loads(payload)

    def say(self, obj):
        """Queues a line. It reaches the agent once, now or after a reconnect."""
        self.push(json.dumps(obj).encode() + b"\n")

    on_gone = Terminal.on_gone
    until = Terminal.until
    tail = b""
    forget = Terminal.forget
    detach = Terminal.detach
    def tail_of_stderr(self): self.link.send("stderr_tail", self.ch); self.until(lambda: self.stderr is not None); return self.stderr


class Command:
    """A one-shot exec."""
    def __init__(self, link, argv, window=256 * 1024, stdin=b"", eof=True, **more):
        self.link = link; self.out = {0: bytearray(), 1: bytearray()}; self.exit = self.err = self.ok = None
        self.gone = False; self.cond = threading.Condition(); self.owed = 0; self.window = window
        self.ch = link.open(self); self.id = argv[0]
        link.send("exec", self.ch, json.dumps({"argv": argv, "window": window, **more}).encode())
        for i in range(0, len(stdin), 16384): link.send("data", self.ch, stdin[i:i + 16384])
        if eof: link.send("eof", self.ch)

    def on_frame(self, t, flags, payload):
        if t == "data":
            self.out[flags] += payload; self.owed += len(payload)
            if self.owed >= self.window // 2: self.link.send("window", self.ch, struct.pack("<I", self.owed)); self.owed = 0
        elif t == "exit": self.exit = json.loads(payload)
        elif t == "exec_ok": self.ok = json.loads(payload)
        elif t == "err": self.err = json.loads(payload)
        with self.cond: self.cond.notify_all()

    on_gone = Terminal.on_gone
    until = Terminal.until
    tail = b""
    def wait(self, timeout=60): return self.until(lambda: self.exit or self.err or self.gone, timeout)
    def cancel(self): self.link.send("signal", self.ch)
