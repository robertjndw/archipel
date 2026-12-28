"""An agent whose hooks report. Waits for each hook, and prints in between.
usage: hooks.py <archipel-hook> <count> <pause in seconds>"""
import json, subprocess, sys, time
hook, n, pause = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
for i in range(n):
    # Mostly small, some over one frame, some over what a socket holds.
    pad = 300_000 if i % 97 == 50 else 40_000 if i % 13 == 5 else i % 300
    r = subprocess.run([hook, "event", "test"], input=json.dumps({"n": i, "pad": "x" * pad}).encode(), capture_output=True)
    assert (r.returncode, r.stdout, r.stderr) == (0, b"", b""), r
    print(f"line {i}", flush=True)
    time.sleep(pause)
sys.exit(3)
