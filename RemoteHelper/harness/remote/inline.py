"""A stand-in for interfaces that repaint part of the normal screen instead of
using the alternate one: moves up over its last frame, erases, draws again at
the current width. Asks the terminal for its attributes first."""
import os, re, select, shutil, signal, sys, termios, tty
tty.setraw(0); w = sys.stdout; pick = 0; height = 0; note = ""
for i in range(30): w.write(f"earlier output {i}\r\n")
w.write("\x1b[?25l\x1b[?2004h\x1b[?1004h\x1b[>1u\x1b[?u\x1b[c"); w.flush()
def draw():
    global height
    cols = shutil.get_terminal_size().columns
    inner = cols - 4; text = "A paragraph that has to be wrapped to whatever width the window has right now, with a wide 你好 in it."
    rows = ["╭" + "─" * (cols - 2) + "╮"]
    rows += [f"│ {text[i:i + inner - 4]}".ljust(4) + "\x1b[%dG│" % cols for i in range(0, len(text), inner - 4)]
    rows += ["│ " + ("\x1b[7m> " if i == pick else "  ") + f"choice {i}\x1b[0m\x1b[{cols}G│" for i in range(4)]
    rows += [f"│ {note}\x1b[{cols}G│", "╰" + "─" * (cols - 2) + "╯"]
    w.write("\x1b[?2026h" + (f"\x1b[{height}A" if height else "") + "\r\x1b[J" + "\r\n".join(rows) + "\r\n\x1b[?2026l"); w.flush()
    height = len(rows)
r, s = os.pipe(); os.set_blocking(s, False)
signal.set_wakeup_fd(s); signal.signal(signal.SIGWINCH, lambda *_: None)
draw()
while True:
    ready, _, _ = select.select([0, r], [], [])
    if r in ready: os.read(r, 99)
    if 0 in ready:
        d = os.read(0, 999)
        if re.search(rb"\x1b\[\?[\d;]+c", d): note = "terminal answered"
        if b"\x1b[B" in d: pick = (pick + 1) % 4
        if b"q" in d: break
    draw()
w.write("\x1b[<u\x1b[?1004l\x1b[?2004l\x1b[?25h"); w.flush()
