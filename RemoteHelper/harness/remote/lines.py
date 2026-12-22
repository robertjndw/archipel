"""Prints the same coloured, wrapping, wide text every time, slowly enough to
be interrupted. usage: lines.py <count> <lines per second>"""
import sys, time
n, rate = int(sys.argv[1]), float(sys.argv[2])
w = sys.stdout
w.write("\x1b]2;lines\x07")
start = time.monotonic()
for i in range(n):
    c = 31 + i % 7
    w.write(f"\x1b[{c}m{i:06d}\x1b[0m ")
    if i % 5 == 0: w.write("\x1b[1;4mbold\x1b[0m " + "long " * 30)
    if i % 7 == 0: w.write("\x1b[48;2;%d;40;90m你好 wide\x1b[0m e\u0301" % (i % 255))
    if i % 11 == 0: w.write("\t\ttabs\x1b[5Dback")
    w.write("\r\n")
    w.flush()
    wait = start + (i + 1) / rate - time.monotonic()
    if wait > 0: time.sleep(wait)
w.write("\x1b[?2004h\x1b[32mdone$ \x1b[0m"); w.flush()
time.sleep(3600)
