"""A full-screen program on the alternate screen that ends on a known frame.
usage: full.py <frames> <frames per second>. A key ends it."""
import os, sys, time, termios, tty
n, rate = int(sys.argv[1]), float(sys.argv[2])
fd = 0; old = termios.tcgetattr(fd); tty.setraw(fd)
w = sys.stdout
for i in range(60): w.write(f"before {i}\r\n")
w.write("shell$ full\r\n\x1b[?1049h\x1b[?1h\x1b[?25l\x1b[?1002h\x1b[?1006h\x1b[>1u\x1b[2;20r")
start = time.monotonic()
for i in range(n):
    # Whole frames only change what differs, so a lost byte stays visible.
    row = 2 + i % 19
    w.write(f"\x1b[?2026h\x1b[1;1H\x1b[7m frame {i:05d} \x1b[0m\x1b[{row};{1 + i % 40}H\x1b[38;5;{i % 256}m█{i}\x1b[0m")
    if i % 13 == 0: w.write("\x1b[20;1H\nscrolled %d" % i)
    w.write("\x1b[22;1H\x1b[?2026l"); w.flush()
    wait = start + (i + 1) / rate - time.monotonic()
    if wait > 0: time.sleep(wait)
w.write("\x1b[23;5H\x1b[1mready"); w.flush()
os.read(0, 1)
w.write("\x1b[<u\x1b[r\x1b[?1006l\x1b[?1002l\x1b[?25h\x1b[?1l\x1b[?1049lshell$ "); w.flush()
termios.tcsetattr(fd, termios.TCSADRAIN, old)
time.sleep(3600)
