"""A bridge that stops reading: hangup.py <socket> <session id>
Attaches and takes nothing, loses the session to a newer window, and then goes away."""
import json, socket, struct, sys, time
def connect(): s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); return s
def attach(window): return struct.pack("<BBHII", 0x12, 0, 0, 0, len(b := json.dumps({"id": sys.argv[2], "window": window}).encode())) + b
stuck = connect(); stuck.sendall(attach(4 << 20)); time.sleep(1)
newer = connect(); newer.sendall(attach(1)); time.sleep(0.5)
stuck.close(); time.sleep(0.5)
