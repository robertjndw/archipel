import json, os, sys, time

# An ACP agent for the test of a chat over ssh. Says its pid, so the test can tell it is the same one.


def say(message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def text(words):
    say({"method": "session/update", "params": {"sessionId": "s", "update": {
        "sessionUpdate": "agent_message_chunk", "messageId": words, "content": {"type": "text", "text": words}}}})


prompt = None
for line in sys.stdin:
    message = json.loads(line)
    method, number = message.get("method"), message.get("id")
    if method == "initialize":
        say({"id": number, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method == "session/new":
        say({"id": number, "result": {"sessionId": "s"}})
    elif method == "session/prompt":
        if message["params"]["prompt"][0]["text"] == "Die":
            print("no more", file=sys.stderr, flush=True)
            sys.exit(4)
        prompt = number
        text(f"one {os.getpid()}")
        while not os.path.exists("go"):
            time.sleep(0.01)
        say({"id": 0, "method": "session/request_permission", "params": {"sessionId": "s", "toolCall": {"toolCallId": "t", "title": "Edit"},
             "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}]}})
        open("asked", "w").close()
    elif method is None:
        text(f"two {os.getpid()} {message['result']['outcome']['optionId']}")
        say({"id": prompt, "result": {"stopReason": "end_turn"}})
