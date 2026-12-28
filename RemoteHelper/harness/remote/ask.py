"""Asks the terminal a question over and over and counts the answers.
usage: ask.py <count> <log> <pause>. Each question is a cursor report for its own
column, so an answer names its question."""
import os, sys, time, termios, tty, re, select
n, log, rate = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
tty.setraw(0)
got = {}; buf = b""; slow = 0
def read(timeout):
    global buf
    r, _, _ = select.select([0], [], [], timeout)
    if not r: return False
    buf += os.read(0, 4096)
    while m := re.search(rb"\x1b\[(\d+);(\d+)R", buf):
        k = (int(m[1]), int(m[2])); got[k] = got.get(k, 0) + 1
        buf = buf[m.end():]
    return True
for i in range(n):
    key = (1 + i // 70, 1 + i % 70)
    os.write(1, b"\x1b[%d;%dH\x1b[6n" % key)
    t = time.monotonic()
    while key not in got and time.monotonic() - t < 5: read(1)
    if time.monotonic() - t > 1: slow += 1
    time.sleep(rate)
while read(1): pass
missing = sum(1 for i in range(n) if (1 + i // 70, 1 + i % 70) not in got)
twice = sum(1 for v in got.values() if v > 1)
open(log, "w").write(f"{n} {missing} {twice} {slow}\n")
