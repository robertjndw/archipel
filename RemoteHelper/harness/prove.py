"""usage: prove.py <linux|amd64|mac> [test ...]"""
import json, os, random, re, statistics, subprocess, sys, time, traceback, difflib
from client import *

target = Target(sys.argv[1])
rnd = random.Random(int(os.environ.get("SEED", "1")))
OUT = f"{ROOT}/out"; os.makedirs(OUT, exist_ok=True)
stamp = f"{int(time.time()) % 1000000:x}"
tests = {}
def test(f): tests[f.__name__] = f; return f
def sid(name): return f"{name}-{stamp}"
def py(script, *args): return [target.python, f"{target.t}/{script}", *map(str, args)]

def same(name, got, want):
    if got == want: return True
    open(f"{OUT}/{target.name}-{name}.diff", "w").write("\n".join(difflib.unified_diff(want.split("\n"), got.split("\n"), "uninterrupted", "interrupted", lineterm="")))
    raise Failure(f"{name}: state differs, see {OUT}/{target.name}-{name}.diff")

def interrupted(id, terminal, kills, over, done, gap=1.0):
    """Runs the terminal to `done` while killing ssh at random moments."""
    link = Link(target); terminal.attach(link)
    for _ in range(kills):
        time.sleep(rnd.uniform(0.05, over / kills))
        link.kill()
        time.sleep(rnd.uniform(0, gap))
        link = Link(target); terminal.attach(link)
    terminal.shows(done, 120)
    time.sleep(0.5)
    return link

@test
def a_scrollback():
    """Kill ssh while output streams. Screen and scrollback must match."""
    n, rate, kills = 4000, 500, 8
    link = Link(target); plain, cut = sid("a-plain"), sid("a-cut")
    for id in (plain, cut): link.create(id=id, kind="terminal", argv=py("lines.py", n, rate), size={"cols": 80, "rows": 24})
    ref = Terminal(plain).attach(link)
    t = Terminal(cut); l2 = interrupted(cut, t, kills, n / rate, "done$")
    ref.shows("done$", 60); time.sleep(0.5)
    want, got = ref.emu.dump(), t.emu.dump()
    same("a", got, want)
    rows = want.count("\n|")
    # A fresh window that never saw any of it gets the same.
    fresh = Terminal(cut).attach(l2); fresh.shows("done$"); time.sleep(0.3)
    same("a-fresh", fresh.emu.dump(), want)
    for id in (plain, cut): link.end(id)
    return f"{kills} kills, {rows} rows of screen and scrollback with styles identical, also in a fresh window"

@test
def a_resized():
    """The same with every reconnect at another width."""
    n, rate = 2000, 500
    link = Link(target); plain, cut = sid("ar-plain"), sid("ar-cut")
    for id in (plain, cut): link.create(id=id, kind="terminal", argv=py("lines.py", n, rate))
    ref = Terminal(plain).attach(link); ref.shows("done$")
    t = Terminal(cut); l = Link(target); t.attach(l)
    for size in ((100, 30), (61, 20), (80, 24)):
        time.sleep(0.4); l.kill(); t.size = size; t.emu.resize(*size); l = Link(target); t.attach(l)
    t.shows("done$"); time.sleep(0.5)
    for id in (plain, cut): link.end(id)
    nums = lambda x: re.findall(r"\|(?:<[^>]*>)?(\d{6})", x)
    da, db = nums(ref.emu.dump()), nums(t.emu.dump())
    if da != db or len(da) != n: raise Failure(f"lines differ: {len(da)} {len(db)}")
    return f"3 reconnects at other sizes, all {n} lines present once and in order"

@test
def b_fullscreen():
    """A full-screen program on the alternate screen, then back to the shell."""
    n, rate, kills = 600, 100, 6
    link = Link(target); plain, cut = sid("b-plain"), sid("b-cut")
    for id in (plain, cut): link.create(id=id, kind="terminal", argv=py("full.py", n, rate))
    ref = Terminal(plain).attach(link)
    t = Terminal(cut); l2 = interrupted(cut, t, kills, n / rate, "ready")
    ref.shows("ready"); time.sleep(0.5)
    same("b-alt", t.emu.dump(), ref.emu.dump())
    for x in (ref, t): x.type("q")
    time.sleep(1)
    want = ref.emu.dump(); same("b-back", t.emu.dump(), want)
    assert "active=primary" in want and "before 59" in want
    for id in (plain, cut): link.end(id)
    return f"{kills} kills: alternate screen, modes, region, mouse and keyboard state identical, and the shell with its scrollback under it after leaving"

@test
def b_editors():
    """The same with real programs, driven by the same keys."""
    done = []
    page = f"{target.t}/client_copy.txt"
    target.run(f"cd {target.t} && for i in 1 2 3 4 5 6 7 8; do cat *.py; done > {page}")
    for name, argv, steps in (
        ("less", ["less", "-R", page], ["  ", "/import\n", "n", "G", "\x02"]),
        ("vim", ["vim", "-u", "NONE", "-n", "-c", "set number ruler", page], ["\x06\x06", "ihello \x1b", ":split\r", "\x17j10j", "/def\r"])):
        link = Link(target); plain, cut = sid(f"b-{name}-p"), sid(f"b-{name}-c")
        for id in (plain, cut): link.create(id=id, kind="terminal", argv=argv, env={"TERM": "xterm-256color"})
        ref = Terminal(plain).attach(link); t = Terminal(cut); l2 = Link(target); t.attach(l2)
        time.sleep(1)
        for i, keys in enumerate(steps):
            ref.type(keys); t.type(keys)
            time.sleep(rnd.uniform(0, 0.05)); l2.kill(); time.sleep(0.5)
            l2 = Link(target); t.attach(l2); time.sleep(0.6)
            same(f"b-{name}-{i}", t.emu.dump(), ref.emu.dump())
        open(f"{OUT}/{target.name}-{name}.txt", "w").write(t.emu.screen())
        for id in (plain, cut): link.end(id)
        done.append(f"{name} after each of {len(steps)} kills")
    return "identical: " + ", ".join(done)

@test
def c_inline():
    """STAND-IN for Claude Code: an inline-repainting interface, back at other sizes."""
    link = Link(target); id = sid("c"); link.create(id=id, kind="terminal", argv=py("inline.py"), size={"cols": 100, "rows": 32})
    t = Terminal(id, 100, 32).attach(link); t.shows("terminal answered"); time.sleep(0.5)
    before = t.emu.dump(); l = Link(target)
    # Resized in the same way without ever being detached.
    ref_id = sid("c-ref"); lr = Link(target); lr.create(id=ref_id, kind="terminal", argv=py("inline.py"), size={"cols": 100, "rows": 32})
    ref = Terminal(ref_id, 100, 32).attach(lr); ref.shows("terminal answered")
    link.kill(); time.sleep(0.5); t.attach(l); time.sleep(0.7); same("c-same-size", t.emu.dump(), before)
    seen = []
    for size in ((70, 40), (120, 20), (45, 30)):
        l.kill(); time.sleep(0.3); t.size = size; t.emu.resize(*size); l = Link(target); t.attach(l); time.sleep(1)
        ref.resize(*size); time.sleep(1); same(f"c-{size[0]}x{size[1]}", t.emu.dump(), ref.emu.dump())
        lines = t.emu.screen().rstrip().split("\n"); open(f"{OUT}/{target.name}-inline-{size[0]}x{size[1]}.txt", "w").write(t.emu.screen())
        frame = lines[max(i for i, x in enumerate(lines) if x.startswith("╭")):]
        assert len(frame[0]) == size[0] and frame[-1].startswith("╰") and sum("choice" in x for x in frame) == 4, frame
        seen.append(f"{size[0]}x{size[1]}")
    t.type("\x1b[B"); t.shows("> choice 1"); l.end(id); lr.end(ref_id)
    return "same size identical; reattached at " + ", ".join(seen) + ": screen and scrollback equal to one resized live without a break; keys work"

@test
def d_rpc():
    """STAND-IN for claude-acp: `initialize` before, across and after a reconnect."""
    id = sid("d"); link = Link(target); link.create(id=id, kind="stdio", argv=py("rpc.py")); a = Agent(id).attach(link)
    hello = lambda n: a.say({"jsonrpc": "2.0", "id": n, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
    got = lambda: [json.loads(x) for x in a.lines]
    hello(1); a.until(lambda: len(got()) == 1); hello(2); link.kill(); hello(3); time.sleep(0.5)
    link = Link(target); a.attach(link); a.until(lambda: len(got()) == 3); hello(4); a.until(lambda: len(got()) == 4)
    assert [(m["id"], m["result"]["count"]) for m in got()] == [(i, i) for i in (1, 2, 3, 4)], got()
    link.end(id); return "4 requests, one cut off by the kill and one sent offline: each answered once, in order, by one process"

@test
def q_questions():
    """Every question gets one answer: ours while detached, else the terminal's."""
    n = 1500; id = sid("q"); log = f"{target.base}/ask-{stamp}.log"
    link = Link(target); link.create(id=id, kind="terminal", argv=py("ask.py", n, log, 0.005))
    t = Terminal(id); l = Link(target); t.attach(l); kills = 0
    end = time.time() + 60
    while time.time() < end and link.list()[id]["running"]:
        time.sleep(rnd.uniform(0.02, 0.3)); l.kill(); kills += 1
        time.sleep(rnd.uniform(0, 0.2)); l = Link(target); t.attach(l)
    count, missing, twice, slow = map(int, target.run(f"cat {log}").split())
    link.end(id)
    text = f"{count} questions, {kills} kills: {missing} unanswered, {twice} answered twice"
    if missing or twice: raise Failure(text)
    return text

@test
def k_keys():
    """Keys pressed at the very moment the connection dies, and while it is gone."""
    id = sid("k"); link = Link(target); n = kills = 0
    link.create(id=id, kind="terminal", argv=["sh", "-c", "stty -echo; exec cat"])
    t = Terminal(id, emulate=False); l = Link(target); t.attach(l); got = b""
    for _ in range(25):
        for _ in range(rnd.randint(1, 4)): t.type(f"{n}\n"); n += 1
        l.kill(); kills += 1
        if rnd.random() < 0.5: t.type(f"{n}\n"); n += 1
        l = Link(target); t.attach(l)
    f = Terminal(id, 80, 24).attach(l); f.type("end\n"); f.shows("\nend")  # A new window counts on from the others.
    # Read from the session, which keeps every line once.
    kept = [int(x) for x in re.findall(r"^\|(\d+) +\|", f.emu.dump(), re.M)]
    link.end(id)
    assert kept == list(range(n)), f"{len(kept)} of {n}: {kept}"
    return f"{n} keys over {kills} kills, each arrived once and in order"

@test
def e_numbers():
    """Numbered lines over 20 random kills, with input flowing too."""
    n, rate, kills = 40000, 4000, 20
    id = sid("e"); link = Link(target)
    link.create(id=id, kind="stdio", argv=py("agent.py", n, rate))
    a = Agent(id, ack_every=3); l = Link(target); a.attach(l); said = 0
    partial = 0
    for k in range(kills):
        for _ in range(rnd.randint(1, 5)): a.say({"in": said}); said += 1
        time.sleep(rnd.uniform(0.02, 0.8 * n / rate / kills))
        a.say({"in": said}); said += 1
        l.kill(); partial += bool(a.partial)
        a.say({"in": said}); said += 1  # Said while offline.
        time.sleep(rnd.uniform(0, 0.3)); l = Link(target); a.attach(l)
    a.until(lambda: any(b'"end"' in x for x in a.lines[-500:]), 60)  # Up to 140 echoes can follow it.
    l.send("eof", a.ch); a.until(lambda: a.exit, 30)
    rows = [json.loads(x) for x in a.lines]
    got = [r["n"] for r in rows if "n" in r]; echo = [r["echo"] for r in rows if "echo" in r]
    assert got == list(range(n)), f"numbers wrong: {len(got)}"
    assert echo == list(range(said)), f"echo wrong: {len(echo)} of {said}"
    assert all(len(r["pad"]) == r["n"] % 200 for r in rows if "n" in r)
    assert a.exit["code"] == 7 and a.exit["out_end"] == a.next, a.exit
    assert a.tail_of_stderr() == b"about to stop\n", a.stderr
    a.forget(); time.sleep(0.2)
    assert id not in link.list()
    return f"{n} numbered lines ({a.next} bytes) and {said} inputs over {kills} kills ({partial} in mid-line): none lost, none twice, order kept; exit code 7 and stderr kept"

@test
def e_backpressure():
    """Nobody listens: the agent must wait at the limit and lose nothing."""
    id = sid("bp"); link = Link(target); n = 60000
    link.create(id=id, kind="stdio", argv=py("agent.py", n, 0), buffer=1 << 20)
    time.sleep(3); one = link.list()[id]; time.sleep(1); two = link.list()[id]
    assert one["blocked"] and one["out_held"] == 1 << 20 and one["out_end"] == two["out_end"], (one, two)
    a = Agent(id).attach(link); a.until(lambda: any(b'"end"' in x for x in a.lines[-3:]), 60)
    got = [json.loads(x)["n"] for x in a.lines if b'"n"' in x]
    assert got == list(range(n)); link.end(id)
    return f"agent stood still at exactly 1 MiB held, then all {n} lines arrived ({a.next >> 20} MiB)"

@test
def r_reports():
    """Hooks reporting through random kills, from both kinds of session."""
    n, out = 200, []
    for kind in ("terminal", "stdio"):
        id = sid(f"r-{kind}"); link = Link(target)
        assert link.info["hook"].endswith("/archipel-hook"), link.info
        link.create(id=id, kind=kind, argv=py("hooks.py", link.info["hook"], n, 0.02))
        a = Terminal(id, emulate=False) if kind == "terminal" else Agent(id)
        a.report_acks = lambda: rnd.random() < 0.3  # Confirmations lag, so much comes twice.
        l = Link(target); a.attach(l); kills = offline = 0
        while not a.exit:
            time.sleep(rnd.uniform(0.05, 0.6))
            if a.exit: break
            l.kill(); kills += 1; before = a.last_report
            time.sleep(rnd.uniform(0, 0.6)); l = Link(target)
            now = l.list()[id]; offline += now["reports"] > 0 and not now["attached"]
            a.attach(l)
        assert a.exit["code"] == 3, a.exit
        got = [r["n"] for s, r in a.reports]
        assert got == list(range(n)), f"{kind}: {len(got)} {got}"
        assert all(s == "test" for s, _ in a.reports) and kills > 5 and offline and a.repeated, (kills, offline, a.repeated)
        if kind == "stdio": assert a.lines == [b"line %d" % i for i in range(n)]
        link.end(id); out.append(f"{kind}: {n} reports over {kills} kills, {offline} times some waited for the reconnect, {a.repeated} sent twice and taken once")
    return "\n    ".join(out)

@test
def r_away():
    """Reports and exit while nobody is there, then a client that comes, one after it, and one that never confirms."""
    id = sid("ra"); link = Link(target); n = 40
    link.create(id=id, kind="terminal", argv=py("hooks.py", target.hook, n, 0)); s = time.time()
    while link.list()[id]["running"]: assert time.time() - s < 60; time.sleep(0.1)
    for confirms in (False, True):
        a = Terminal(id, emulate=False); a.report_acks = lambda: confirms; a.attach(link); a.until(lambda: a.exit)
        assert [r["n"] for _, r in a.reports] == list(range(n)), a.reports
        a.detach()
    assert link.list()[id]["reports"] == 0
    a = Terminal(id, emulate=False).attach(link); a.until(lambda: a.exit); assert not a.reports
    link.end(id); return f"{n} kept with the exit, sent again until confirmed, before the exit each time"

@test
def r_last_words():
    """A hook right before the exit is never lost to it."""
    link = Link(target); n = 60; go = f"{target.base}/go-{stamp}"
    for i in range(n):
        id = sid(f"rl{i}"); frozen = i % 10 == 0
        wait = f"while [ ! -e {go} ]; do sleep 0.05; done" if frozen else "read x"
        link.create(id=id, kind="terminal", argv=["sh", "-c", f"{wait}; echo '{{\"bye\":{i}}}' | {target.hook}"])
        t = Terminal(id, emulate=False).attach(link)
        if frozen:  # So that the session finds the hook and the exit in the same moment.
            pid = link.list()[id]["pid"]; session = target.run(f"ps -o ppid= -p {pid}").strip()
            target.run(f"kill -STOP {session}; touch {go}; until ps -o stat= -p {pid} | grep -q Z; do sleep 0.05; done; rm {go}; kill -CONT {session}")
        else: t.type("go\n")
        t.until(lambda: t.exit)
        assert t.reports == [("claude", {"bye": i})], (i, t.reports); t.forget()
    return f"{n} times the last report came before the exit"

@test
def r_ignored():
    """A client that takes no notice, a full queue, and a flood of output beside it."""
    id = sid("ri"); link = Link(target)
    loop = f"yes & i=0; while [ $i -lt 1100 ]; do echo '{{\"n\":'$i'}}' | {target.hook} event x; i=$((i+1)); done; kill $!; echo; echo all done; read x"
    link.create(id=id, kind="terminal", argv=["sh", "-c", loop]); t = Terminal(id, emulate=False); t.reported = lambda *_: None; t.attach(link)
    t.until(lambda: b"all done" in t.tail, 120); held = link.list()[id]["reports"]; assert held == 1000, held
    f = Terminal(id, emulate=False).attach(link); f.until(lambda: len(f.reports) == 1000)
    assert [r["n"] for _, r in f.reports] == list(range(100, 1100))
    link.end(id); return f"{t.received >> 20} MiB of output went through; the newest 1000 were kept and reach the next client"

@test
def r_hook_socket():
    """What a program in the session can do with the way to report: that, and nothing else."""
    id = sid("rh"); link = Link(target); script = """
import os, socket, struct, sys, time
path = os.environ["ARCHIPEL_REMOTE_REPORTS"]
def dial(data):
    s = socket.socket(socket.AF_UNIX); s.connect(path)
    try: s.sendall(data)
    except OSError: pass
    return s
frame = lambda t, p=b"": struct.pack("<BBHII", t, 0, 0, 0, len(p)) + p
report = lambda s: struct.pack("<IB", len(s) + 2, 1) + b"x" + s
me = b'{"id":"%s","window":1000}' % sys.argv[1].encode()
for t in (0x16, 0x12, 0x40, 0x32):
    s = dial(frame(t, me))
    try: s.shutdown(socket.SHUT_WR)
    except OSError: pass  # The session has hung up already, which macOS minds.
    assert s.recv(100) == b"", t
dial(b"\\xff" * 100000)
s = dial(report(b"{}") + frame(0x16, me)); assert s.recv(100) == b""
silent = [dial(b"\\x50\\0") for _ in range(31)]
dial(report(b'{"beside":1}'))
print("ready", flush=True)
sys.stdin.readline(); print("echo", flush=True); sys.stdin.readline()
silent += [dial(b"\\x50\\0") for _ in range(10)]
dial(report(b'{"behind":1}')); print("waiting", flush=True); sys.stdin.read()
"""
    link.create(id=id, kind="stdio", argv=[target.python, "-c", script, id], env={"ARCHIPEL_REMOTE_REPORTS": "/wrong"})
    a = Agent(id).attach(link); a.until(lambda: b"ready" in a.lines or a.exit); assert not a.exit, a.tail_of_stderr()
    s = time.time(); a.push(b"hi\n"); a.until(lambda: b"echo" in a.lines); took = time.time() - s
    a.until(lambda: len(a.reports) == 2); assert a.reports[1] == ("x", {"beside": 1}) and took < 1, (a.reports, took)
    assert "ARCHIPEL" not in bytes(Command(link, ["env"]).wait().out[0]).decode()
    # Now all places are taken, until the silent ones are thrown out.
    a.push(b"\n"); s = time.time(); a.until(lambda: len(a.reports) == 3, 20); assert a.reports[2][1] == {"behind": 1}; late = time.time() - s
    d = target.dir or "/home/dev/.archipel-remote/run"; perms = target.run(f"ls -l {d}/{id}.r"); assert perms.startswith("srw-------"), perms
    link.end(id)
    assert id not in target.run(f"ls {d}"), "a socket stayed behind"
    return f"ending, attaching and asking there do nothing, 31 silent connections hold nothing up, 41 for {late:.0f} s, both sockets gone after"

@test
def r_programs():
    """The user's own status line and notify program, and hooks that must not fail."""
    d = f"{target.base}/hooks-{stamp}"; hook = target.hook; link = Link(target); id = sid("rp")
    big = 'import json, sys; json.dump({"hook_event_name": "PermissionRequest", "tool_input": {"file_path": "/f", "content": "y" * 900_000}}, open(sys.argv[1], "w"))'
    status = json.dumps({"cwd": f"{d}/p", "rate_limits": {"x": 1}, "junk": "z" * 100_000})
    files = {f"{d}/claude/settings.json": json.dumps({"statusLine": {"type": "command", "command": "wc -c | tr -d ' '; pwd; echo user"}}),
        f"{d}/codex/config.toml": f'model = "m"\nnotify = ["sh", "-c", "printf %s \\"$1\\" > {d}/noted", "x"]\n[t]\n', f"{d}/status": status}
    script = f"""cd {d}; export CLAUDE_CONFIG_DIR={d}/claude CODEX_HOME={d}/codex
h() {{ {hook} "$@" 2>&1; echo "[$?]"; }}
h statusline < status; echo '{{"statusLine":{{"type":"command","command":"echo project; exit 9"}}}}' > p/.claude/settings.json; h statusline < status
(unset ARCHIPEL_REMOTE_REPORTS; h statusline < status; h < big)
h codex-notify '{{"type":"turn"}}'; h < big; echo nonsense | h; h event odd </dev/null
{target.python} -c 'import subprocess, sys, time; s = time.time(); p = subprocess.Popen([sys.argv[1]], stdin=-1); print([p.wait()], "slow" if 1 < time.time() - s < 5 else "never")' {hook}; ARCHIPEL_REMOTE_REPORTS=/nowhere h < big; exit"""
    target.run(f"mkdir -p {d}/claude {d}/codex {d}/p/.claude")
    assert Command(link, [target.python, "-c", big, f"{d}/big"]).wait().exit["code"] == 0
    for path, text in files.items(): Command(link, ["sh", "-c", 'cat > "$1"', "x", path], stdin=text.encode()).wait()
    s = time.time(); link.create(id=id, kind="stdio", argv=["sh", "-c", script]); a = Agent(id).attach(link); a.until(lambda: a.exit)
    p = target.run(f"cd {d}/p; pwd -P").strip()
    want = f"{len(status)}|{p}|user|[0]|project|[0]|project|[0]|[0]|[0]|[0]|[0]|[0]|[0] slow|[0]"
    got = b"|".join(a.lines).decode(); assert got == want, f"\n{got}\n{want}"
    kinds = [s for s, _ in a.reports]; assert kinds == ["claude-statusline"] * 2 + ["codex", "claude"] or kinds == ["claude-statusline", "codex", "claude"], kinds
    assert a.reports[0][1] == {"rate_limits": {"x": 1}}, a.reports[0]
    assert a.reports[-1][1] == {"hook_event_name": "PermissionRequest", "tool_input": {"file_path": "/f"}}
    noted = target.run(f"cat {d}/noted; rm -rf {d}"); assert noted == '{"type":"turn"}', noted
    link.end(id); return "status lines run by precedence with their output passed on, notify too, a big payload cut down, every exit code 0"

@test
def r_escapes():
    """Titles and notifications of programs come through as they were written."""
    id = sid("re"); link = Link(target); link.create(id=id, kind="terminal", argv=["sh", "-c", "read x; printf '\\033]2;a title\\007\\033]9;done!\\033\\\\\\033]777;notify;a;b\\007'; read x"])
    t = Terminal(id, emulate=False).attach(link); t.type("\n")
    t.until(lambda: b"\x1b]2;a title\x07\x1b]9;done!\x1b\\\x1b]777;notify;a;b\x07" in t.tail)
    f = Terminal(id, emulate=False).attach(link); f.until(lambda: b"\x1b]2;a title" in f.tail); time.sleep(0.3)
    again = b"]9;" in f.tail or b"]777;" in f.tail; link.end(id); assert not again, f.tail
    return "OSC 2, 9 and 777 byte for byte; after a reattach the title comes again and the notifications do not"

def pct(v, p): return sorted(v)[min(len(v) - 1, int(len(v) * p))] * 1000

marks = iter(range(10**9))  # Never reused: an old mark in the tail would look like an instant echo.

def echo_times(t, count=150):
    times = []
    for i in range(count):
        mark = b"<%d>" % next(marks)
        start = time.perf_counter(); t.type(mark)
        t.until(lambda: mark in t.tail, 60); times.append(time.perf_counter() - start)
        time.sleep(0.01)
    return times

@test
def f_flood(): return flood("f")

def flood(tag):
    """Echo latency in one terminal while `yes` floods another."""
    link = Link(target); e, y = sid(f"{tag}-echo"), sid(f"{tag}-yes"); report = []
    link.create(id=e, kind="terminal", argv=["sh", "-c", "stty -icanon -echo; exec cat"])
    link.create(id=y, kind="terminal", argv=["yes", "flooding this terminal with text"])
    t = Terminal(e, emulate=False).attach(link); time.sleep(0.3)
    quiet = echo_times(t)
    report.append(f"quiet p50 {pct(quiet, .5):.1f} p95 {pct(quiet, .95):.1f} max {max(quiet) * 1000:.1f} ms")
    for window in (64, 128, 256, 1024):
        f = Terminal(y, emulate=False, window=window * 1024).attach(link); time.sleep(1)
        start, got = time.time(), f.received
        busy = echo_times(t); rate = (f.received - got) / (time.time() - start) / 1e6
        report.append(f"flood window {window}K at {rate:.1f} MB/s: p50 {pct(busy, .5):.1f} p95 {pct(busy, .95):.1f} max {max(busy) * 1000:.1f} ms")
        f.detach()
    # A client that stops taking data must cost nothing.
    f = Terminal(y, emulate=False, hold=True, window=1 << 20).attach(link); time.sleep(2)
    got = f.received; time.sleep(1); assert f.received == got == f.window, (got, f.received)
    stalled = echo_times(t, 50)
    report.append(f"flood with a stalled client: stopped at {got >> 10}K, p95 {pct(stalled, .95):.1f} ms")
    if not target.mac: report.append("memory while flooding: " + memory(link, y))
    for id in (e, y): link.end(id)
    return "\n    ".join(report)

def memory(link, *ids):
    """RSS and private memory in KB of the session processes and the bridge."""
    lines = []
    ps = target.run("ps -axo pid=,ppid=,rss=,args=").split("\n")
    table = [(int(p), int(pp), int(r), a) for p, pp, r, a in (l.split(None, 3) for l in ps if l.strip())]
    mine = {pid: (rss, args) for pid, _, rss, args in table if "archipel-remote" in args and "ssh" not in args.split()[0] and " -c " not in args}
    child_parent = {pid: pp for pid, pp, _, _ in table}
    info = link.list()
    for id in ids:
        pid = child_parent[info[id]["pid"]]
        lines.append(f"{id.rsplit('-', 1)[0]} {private(pid)} (rss {mine[pid][0]} KB)")
    bridges = [p for p, (r, a) in mine.items() if " bridge" in a]
    lines += [f"bridge {private(p)} (rss {mine[p][0]} KB)" for p in bridges[-1:]]
    return ", ".join(lines)

def private(pid):
    if target.mac:
        m = re.search(r"phys_footprint: *([\d.]+ \w+)", target.run(f"footprint -p {pid} 2>/dev/null || footprint {pid}", check=False)) or re.search(r"Footprint: *([\d.]+ \w+)", target.run(f"footprint {pid}", check=False))
        return m[1] if m else "?"
    out = target.run(f"cat /proc/{pid}/smaps_rollup")
    return "private %s KB" % sum(int(x) for x in re.findall(r"Private_\w+: +(\d+)", out))

@test
def f_slow_network():
    """The same behind 40 ms round trip and 20 Mbit/s."""
    if target.name != "linux": return "SKIP: needs tc inside the container"
    cid = open(f"{ROOT}/state/{target.name}.cid").read().strip()
    tc = lambda *a: subprocess.run(["docker", "exec", cid, "tc", "qdisc", *a], check=True, capture_output=True, text=True)
    try: tc("add", "dev", "eth0", "root", "netem", "delay", "40ms", "rate", "20mbit")
    except subprocess.CalledProcessError as e: return f"SKIP: {e.stderr.strip()}"
    try: return flood("fs")
    finally: tc("del", "dev", "eth0", "root")

@test
def g_fifteen():
    """15 sessions at once over one connection, past sshd's limit of 10."""
    link = Link(target); ids = [sid(f"g{i}") for i in range(15)]; terms = []
    start = time.time()
    for id in ids: link.create(id=id, kind="terminal", argv=["sh", "-c", "stty -echo; exec cat"])
    made = time.time() - start
    for id in ids: terms.append(Terminal(id, emulate=False).attach(link))
    time.sleep(0.3)
    for i, t in enumerate(terms): t.type(f"I am {i}\n")
    for i, t in enumerate(terms): t.until(lambda: b"I am %d\r\n" % i in t.tail)
    assert all(t.tail.count(b"I am") == 1 for t in terms)
    times = [x for t in terms for x in echo_times_line(t, 5)]
    link.kill(); time.sleep(0.5); link = Link(target)
    start = time.time()
    for t in terms: t.attach(link, wait=False)
    for i, t in enumerate(terms): t.until(lambda: b"I am %d" % i in t.tail)
    back = time.time() - start
    mem = "" if target.mac else "; " + memory(link)
    for id in ids: link.end(id)
    return f"15 attached and answering, {made / 15 * 1000:.0f} ms to create one, echo p95 {pct(times, .95):.1f} ms, all 15 back {back * 1000:.0f} ms after a reconnect{mem}"

def echo_times_line(t, count):
    out = []
    for i in range(count):
        mark = b"<%d>" % next(marks); s = time.perf_counter(); t.type(mark + b"\n"); t.until(lambda: mark in t.tail); out.append(time.perf_counter() - s)
    return out

@test
def h_memory():
    """Idle memory: an empty shell, a full scrollback, a stdio session."""
    link = Link(target)
    a, b, c = sid("h-empty"), sid("h-full"), sid("h-stdio")
    link.create(id=a, kind="terminal", argv=["cat"]); link.create(id=c, kind="stdio", argv=["cat"])
    link.create(id=b, kind="terminal", argv=py("lines.py", 9000, 100000), size={"cols": 200, "rows": 50})
    time.sleep(3); full = memory(link, a, b, c)
    time.sleep(12); later = memory(link, a, b, c)
    t = Terminal(b, 200, 50).attach(link); s = time.time(); t.shows("done$"); took = time.time() - s; size = t.received
    t.detach()
    for id in (a, b, c): link.end(id)
    return f"at first: {full}\n    after 12 s idle: {later}\n    attaching the full one: {size >> 10} KB in {took * 1000:.0f} ms"

@test
def x_exec():
    """One-shot commands: streams, exit codes, stdin, cancelling, odd arguments."""
    link = Link(target)
    c = Command(link, ["sh", "-c", "echo out; echo err >&2; pwd; echo $A; exit 3"], cwd="/", env={"A": "x y"}).wait()
    assert c.out[0] == b"out\n/\nx y\n" and c.out[1] == b"err\n" and c.exit["code"] == 3, (c.out, c.exit)
    odd = "$(touch /tmp/never); `id` 'a' \"b\" \\ * \n ü"
    assert Command(link, ["printf", "%s", odd]).wait().out[0] == odd.encode()
    blob = os.urandom(5 << 20)
    assert Command(link, ["cat"], stdin=blob[:200000]).wait().out[0] == blob[:200000]
    c = Command(link, ["sh", "-c", "trap '' TERM; sleep 100"]); time.sleep(0.3); s = time.time(); c.cancel(); c.wait()
    assert c.exit["signal"] == 9 and 1.5 < time.time() - s < 3.5, c.exit
    c = Command(link, ["sleep", "100"]); time.sleep(0.2); c.cancel(); assert c.wait().exit["signal"] == 15
    c = Command(link, ["no-such-program"]).wait(); assert c.err["message"] == "exec: NOENT", c.err
    c = Command(link, ["sh", "-c", "head -c 50000000 /dev/zero"]).wait(); assert len(c.out[0]) == 50000000
    c = Command(link, ["sh", "-c", "sleep 60 & echo hi"]); s = time.time(); c.wait(); assert c.out[0] == b"hi\n" and time.time() - s < 3
    many = [Command(link, ["sh", "-c", f"sleep 0.3; echo {i}"]) for i in range(40)]
    assert [m.wait().out[0] for m in many] == [b"%d\n" % i for i in range(40)]
    mark = f"77{rnd.randint(1000, 9999)}"
    c = Command(link, ["sleep", mark]); c.until(lambda: c.ok); link.kill(); time.sleep(1.5)
    left = target.run(f"ps -axo args | grep '[s]leep {mark}'", check=False)
    assert not left, left
    return "streams, exit code, 200 KB stdin, hostile arguments, cancel (TERM, then KILL), missing program, 50 MB output, background child, 40 at once, none left after a kill"

@test
def x_survival():
    """What dies with what."""
    link = Link(target); out = []
    ids = [sid(f"s{i}") for i in range(3)]
    for id in ids: link.create(id=id, kind="terminal", argv=["cat"])
    if not target.mac: assert b"Welcome" in link.garbage or link.garbage == b""
    out.append(f"startup chatter skipped: {link.garbage!r}")
    try: link.create(id=ids[0], kind="terminal", argv=["cat"]); assert 0
    except Failure as e: assert e.args[0]["code"] == "SessionExists"
    try: link.create(id=sid("no"), kind="terminal", argv=["/nope"]); assert 0
    except Failure as e: assert e.args[0]["message"] == "exec: NOENT", e
    assert sid("no") not in link.list()
    # Two windows on one session: the newer one wins.
    t1 = Terminal(ids[0], emulate=False).attach(link); l2 = Link(target); t2 = Terminal(ids[0], emulate=False).attach(l2)
    t1.until(lambda: t1.reason == "taken"); t2.type("x\n"); t2.until(lambda: b"x" in t2.tail)
    out.append("newest attach takes over")
    # The bridge dies from KILL on the far side.
    pids = {i: s["pid"] for i, s in link.list().items()}
    par = lambda pid: int(target.run(f"ps -o ppid= -p {pid}"))
    bridges = [int(x.split()[0]) for x in target.run("ps -axo pid=,args=").split("\n") if x.split()[1:3] == [target.bin, "bridge"]]  # Not the ssh clients, which on a Mac show the same words.
    target.run("kill -9 " + " ".join(map(str, bridges))); time.sleep(0.5)
    link = Link(target); now = link.list(); assert all(now[i]["running"] and now[i]["pid"] == pids[i] for i in ids)
    out.append("bridge killed with KILL: all sessions alive")
    # One session process dies: the others stay, its socket gets cleaned up.
    t = Terminal(ids[1], emulate=False).attach(link)
    target.run(f"kill -9 {par(pids[ids[1]])}"); t.until(lambda: t.err); assert t.err["code"] == "SessionDied"
    now = link.list(); assert ids[1] not in now and ids[0] in now and ids[2] in now
    d = target.dir or "/home/dev/.archipel-remote/run"
    names = target.run(f"ls {d}").split(); assert ids[1] not in names, names
    perms = target.run(f"ls -ld {d}; ls -l {d}/{ids[0]}"); assert perms.startswith("drwx------") and "\nsrw-------" in perms, perms
    out.append("session killed with KILL: others alive, stale socket removed; folder 0700, sockets 0600")
    # The helper is replaced while sessions run.
    target.run(f"cp {target.bin} {target.bin}.new && mv {target.bin}.new {target.bin}")
    link.kill(); link = Link(target); t = Terminal(ids[2], emulate=False).attach(link); t.type("y\n"); t.until(lambda: b"y" in t.tail)
    out.append("binary replaced under running sessions: they stay usable")
    # A finished program waits with its result.
    id = sid("fin"); link.create(id=id, kind="terminal", argv=["sh", "-c", "echo last words; exit 5"]); time.sleep(0.5)
    link.kill(); link = Link(target); t = Terminal(id).attach(link); t.shows("last words"); t.until(lambda: t.exit); assert t.exit["code"] == 5
    t.forget(); assert id not in link.list()
    out.append("exit status and last screen kept for a client that was away")
    for i in (ids[0], ids[2]): assert link.end(i)
    assert not set(ids) & set(link.list())
    return "\n    ".join(out)

@test
def x_shell():
    """The user's login shell: job control, window size, a full scrollback limit."""
    id = sid("sh"); link = Link(target); link.create(id=id, kind="terminal", env={"MARK": "it is here", "HISTFILE": "/dev/null"}, scrollback=2000, **({"argv": ["bash", "-il"]} if target.mac else {}))
    t = Terminal(id).attach(link); time.sleep(1.5)
    t.type("echo \"<$MARK|$TERM|$0>\"\r"); t.shows("<it is here|xterm-256color|" + ("bash>" if target.mac else "-bash>"))
    t.type("sleep 500\r"); time.sleep(0.5); t.type("\x03"); t.type("echo code=$?\r"); t.shows("code=130")
    t.resize(91, 33); t.type("stty size\r"); t.shows("33 91")
    t.type("seq 9000\r"); t.shows("\n9000\n"); link.kill(); link = Link(target); f = Terminal(id, 91, 33).attach(link); f.shows("9000"); time.sleep(0.5)
    kept = [int(x) for x in re.findall(r"^\|(\d+) +\|", f.emu.dump(), re.M)]; assert kept == list(range(kept[0], 9001)) and 1500 < len(kept) < 4000, (kept[0], len(kept))  # Ghostty drops whole pages, so the limit is rough.
    f.type("exit 4\r"); f.until(lambda: f.exit); assert f.exit["code"] == 4; f.forget()
    return f"environment, Ctrl-C, resize and exit code right; with a limit of 2000 lines, the last {len(kept)} of 9000 came back without a hole"

@test
def x_silent_network():
    """The network goes quiet without closing anything, as when a Mac sleeps."""
    id = sid("sil"); a = Link(target, idle_ms=3000)
    a.create(id=id, kind="terminal", argv=["sh", "-c", "i=0; while true; do i=$((i+1)); echo line $i some more text to fill things up; done"])
    t = Terminal(id, emulate=False).attach(a); time.sleep(0.5)
    a.p.send_signal(signal.SIGSTOP)
    probe = Link(target); s = time.time()
    while probe.list()[id]["attached"]: time.sleep(0.1)
    took = time.time() - s
    a.p.send_signal(signal.SIGCONT); probe.end(id)
    return f"ssh frozen with a 3 s limit: session on its own again after {took:.1f} s"

@test
def x_hostile():
    """Garbage and broken promises from the client must not hurt sessions."""
    link = Link(target); id = sid("host"); link.create(id=id, kind="terminal", argv=["cat"])
    pid = link.list()[id]["pid"]
    for bad in (b"\xff" * 5000, struct.pack("<BBHII", 0x20, 0, 0, 1, 1 << 30), struct.pack("<BBHII", 0x10, 0, 0, 1, 3) + b"{{{"):
        l = Link(target, ping=False); l.p.stdin.write(bad); time.sleep(0.2)
    l = Link(target)
    for bad in ("../x", "", "a" * 100, "A", ".lock"):
        try: l.create(id=bad, kind="terminal", argv=["cat"]); assert 0, bad
        except Failure as e: assert e.args[0]["code"] == "InvalidId", e
    t = Terminal(id, emulate=False).attach(l)
    try:
        for _ in range(60): l.send("data_at", t.ch, struct.pack("<Q", 0) + b"x" * 200000)
    except OSError: pass
    t.until(lambda: t.err or t.reason or t.gone)
    now = Link(target).list()[id]; assert now["pid"] == pid and now["running"]
    link.end(id)
    return f"garbage, giant frames, bad ids; ignoring the window ends the channel ({t.err or t.reason}), the session lives"

@test
def x_reused_id():
    """An id used again while the old connection hangs must stay reachable."""
    id = sid("reuse"); a = Link(target, idle_ms=6000); b = Link(target)
    a.create(id=id, kind="terminal", argv=["yes", "x" * 60])
    Terminal(id, emulate=False, window=4 << 20).attach(a); time.sleep(0.5)
    a.p.send_signal(signal.SIGSTOP); time.sleep(1.5)
    old = b.list()[id]["pid"]; b.end(id)
    b.create(id=id, kind="terminal", argv=["cat"]); new = b.list()[id]["pid"]; assert new != old
    time.sleep(9)  # Until the bridge of the frozen connection gives up.
    there = id in b.list(); a.p.kill()
    if not there: target.run(f"kill -9 {new}", check=False)
    assert there, "the old session took the new one's socket with it"
    b.end(id); return "the new session is still there after the old one let go"

@test
def x_hangup():
    """A window that stalled, lost its session to a newer one and then left must not hold it up."""
    id = sid("hang"); link = Link(target); link.create(id=id, kind="terminal", argv=["yes", "x" * 60])
    session = target.run(f"ps -o ppid= -p {link.list()[id]['pid']}").strip()
    target.run(f"{target.python} {target.t}/hangup.py {target.dir or '/home/dev/.archipel-remote/run'}/{id} {id}")
    link.end(id); time.sleep(1); left = target.run(f"ps -o pid=,pcpu= -p {session}", check=False).strip()
    if left: target.run(f"kill -9 {session}")
    assert not left, f"still running (pid, cpu): {left}"
    return "the session ends when told to"

@test
def x_signals():
    """Signal numbers that do not exist must not take anything down."""
    id = sid("sig"); l = Link(target); l.create(id=id, kind="terminal", argv=["cat"]); pid = l.list()[id]["pid"]
    t = Terminal(id, emulate=False).attach(l)
    for n in (0, 65, 128, 200, 255): l.send("signal", t.ch, bytes([n])); time.sleep(0.1)
    c = Command(l, ["sleep", "50"]); c.until(lambda: c.ok); l.send("signal", c.ch, bytes([200])); time.sleep(0.5)
    assert l.alive and Link(target).list()[id]["pid"] == pid
    l.end(id); return "session and bridge ignore them"

for name in sys.argv[2:] or list(tests):
    chosen = [n for n in tests if n.startswith(name)]
    for n in chosen:
        s = time.time()
        try: result = tests[n](); word = "SKIP" if result.startswith("SKIP") else "PASS"
        except Exception as e: result, word = f"{type(e).__name__}: {e}\n" + "".join(traceback.format_tb(e.__traceback__)[-2:]), "FAIL"
        # A failed test must not leave a flood running on the machine.
        try:
            link = Link(target)
            for id in link.list():
                if id.endswith("-" + stamp): link.end(id)
            link.close()
        except Exception as e: result += f"\n    CLEANUP FAILED: {e!r}"
        print(f"{word} {target.name} {n} ({time.time() - s:.0f}s)\n    {result}", flush=True)
os._exit(0)
