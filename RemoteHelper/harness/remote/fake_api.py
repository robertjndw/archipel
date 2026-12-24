"""Stands in for the Anthropic API and streams one reply slowly: fake_api.py <port> <reply>"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
port, reply = int(sys.argv[1]), sys.argv[2]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def answer(self, value, code=200):
        body = json.dumps(value).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self): self.answer({}, 404)
    def do_HEAD(self): self.send_response(200); self.end_headers()
    def do_POST(self):
        ask = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        if "count_tokens" in self.path: return self.answer({"input_tokens": 10})
        if "/messages" not in self.path: return self.answer({})
        message = {"id": "msg_1", "type": "message", "role": "assistant", "model": ask.get("model", "x"), "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        if not ask.get("stream"): return self.answer({**message, "content": [{"type": "text", "text": reply}], "stop_reason": "end_turn"})
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def event(kind, **more):
            self.wfile.write(f"event: {kind}\ndata: {json.dumps({'type': kind, **more})}\n\n".encode()); self.wfile.flush(); time.sleep(0.04)
        event("message_start", message=message)
        event("content_block_start", index=0, content_block={"type": "text", "text": ""})
        for i in range(0, len(reply), 25): event("content_block_delta", index=0, delta={"type": "text_delta", "text": reply[i:i + 25]})
        event("content_block_stop", index=0)
        event("message_delta", delta={"stop_reason": "end_turn", "stop_sequence": None}, usage={"output_tokens": 1})
        event("message_stop")
ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
