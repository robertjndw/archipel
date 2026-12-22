"""An agent stand-in: numbered JSON lines out, and an echo for each line in.
usage: agent.py <count> <lines per second, 0 for flat out>"""
import os, sys, threading, json, time
n, rate = int(sys.argv[1]), float(sys.argv[2])
lock = threading.Lock(); buf = b""
def emit(o, last=False):
    # Written in odd pieces, so that a kill can hit the middle of a line.
    global buf
    with lock:
        buf += json.dumps(o).encode() + b"\n"
        while len(buf) >= 777 or (last and buf): os.write(1, buf[:777]); buf = buf[777:]
def echo():
    for line in sys.stdin: emit({"echo": json.loads(line)["in"]}, True)
    emit({"eof": True}, True)
t = threading.Thread(target=echo); t.start()
start = time.monotonic()
for i in range(n):
    emit({"n": i, "pad": "x" * (i % 200)})
    if rate:
        wait = start + (i + 1) / rate - time.monotonic()
        if wait > 0: time.sleep(wait)
emit({"end": n}, True)
print("about to stop", file=sys.stderr)
t.join()
sys.exit(7)
