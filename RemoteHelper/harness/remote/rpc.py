"""A stand-in for an ACP adapter: answers `initialize` over newline-delimited
JSON-RPC, in one process, counting what it was asked."""
import json, sys
n = 0
for line in sys.stdin:
    m = json.loads(line); n += 1
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "agentInfo": {"name": "stand-in"}, "count": n}}), flush=True)
