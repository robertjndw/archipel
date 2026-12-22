"""usage: claude.py start|acp|chat|acpchat, after `rig.sh up linux` and `rig.sh claude linux`.
The real Claude Code and chat adapter over connections that drop. The API is a stand-in inside the
container and the token a dummy, so this needs no account and uses none."""
import sys, time, json, re, difflib
from client import *
import functools; print=functools.partial(print,flush=True)
V=f"{ROOT}/out"
target = Target("linux"); tag = f"{int(time.time())%100000}"

def settle(*terms, quiet=1.5, limit=20):
    end=time.time()+limit; last=None; since=time.time()
    while time.time()<end:
        now=[t.emu.dump() for t in terms]
        if now!=last: last, since = now, time.time()
        elif time.time()-since>quiet: return True
        time.sleep(.15)
    return False

def compare(name, a, b):
    calm=settle(a,b); x,y=a.emu.dump(),b.emu.dump()
    open(f"{V}/tui-{name}-{tag}.txt","w").write(a.emu.screen())
    if x!=y:
        d="\n".join(difflib.unified_diff(y.split("\n"),x.split("\n"),"uninterrupted","interrupted",lineterm=""))
        open(f"{V}/tui-{name}-{tag}.diff","w").write(d)
    print(f"  {name}: {'identical' if x==y else 'DIFFERENT'} settled={calm} rows={x.count(chr(10)+'|')}", flush=True)

def start():
    link=Link(target); terms=[]
    for n in ("ref","cut"):
        id=f"tui-{n}-{tag}"
        link.create(id=id,kind="terminal",argv=["/home/dev/.local/bin/claude"],cwd="/home/dev",size={"cols":100,"rows":32},
            env={"CLAUDE_CONFIG_DIR":f"/home/dev/cfg-{n}-{tag}","DISABLE_AUTOUPDATER":"1","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1","COLORTERM":"truecolor"})
        terms.append(Terminal(id,100,32))
    ref,cut=terms; ref.attach(link); l=Link(target); cut.attach(l)
    pid=link.list()[cut.id]["pid"]
    ref.until(lambda: ref.emu.screen().strip(), 40); time.sleep(2)
    compare("start-uncut",cut,ref)
    l.kill(); time.sleep(.5); l=Link(target); cut.attach(l); compare("start-reattached",cut,ref)
    for i,key in enumerate(("\x1b[B","\x1b[B","\r")):
        ref.type(key); cut.type(key); time.sleep(.3)  # A key still on its way is lost with the connection, a known gap.
        l.kill(); time.sleep(.4)
        l=Link(target); cut.attach(l); compare(f"key{i}",cut,ref)
    for size in ((70,40),(120,24)):
        l.kill(); time.sleep(.3); cut.size=size; cut.emu.resize(*size); ref.resize(*size)
        l=Link(target); cut.attach(l); compare(f"size{size[0]}x{size[1]}",cut,ref)
    print("  same process:", link.list()[cut.id]["pid"]==pid)
    for t in terms: link.end(t.id)

def acp():
    id=f"acp-{tag}"; link=Link(target)
    link.create(id=id,kind="stdio",argv=["/home/dev/acp/claude-agent-acp"],cwd="/home/dev/acp",
        env={"CLAUDE_CONFIG_DIR":"/home/dev/cfg-acp","DISABLE_AUTOUPDATER":"1","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1"})
    pid=link.list()[id]["pid"]; a=Agent(id).attach(link)
    got=lambda:[json.loads(x) for x in a.lines]; ans=lambda n:[m for m in got() if m.get("id")==n and "method" not in m]
    init={"protocolVersion":1,"clientCapabilities":{}}
    new={"cwd":"/home/dev/acp","mcpServers":[]}
    say=lambda n,m,p:a.say({"jsonrpc":"2.0","id":n,"method":m,"params":p})
    say(1,"initialize",init); a.until(lambda:ans(1),40); print("  initialize:",json.dumps(ans(1)[0])[:700])
    say(2,"initialize",init); link.kill()                 # cut off
    say(3,"session/new",new); time.sleep(.5)               # said offline
    link=Link(target); a.attach(link); a.until(lambda:ans(2) and ans(3),40); print("  session/new:",json.dumps(ans(3)[0])[:500])
    say(4,"session/new",new); time.sleep(.05); link.kill(); time.sleep(4)   # answered while away
    link=Link(target); a.attach(link); a.until(lambda:ans(4),40)
    say(5,"no/such",{}); a.until(lambda:ans(5),20)
    print("  answers per request:",{n:len(ans(n)) for n in range(1,6)},"order",[m["id"] for m in got() if "id" in m and "method" not in m])
    print("  same process:",link.list()[id]["pid"]==pid,"| lines",len(a.lines),"| stderr",a.tail_of_stderr()[-300:])
    link.end(id)
TEXT="# Reply\n\n"+"\n".join(f"- **Item {i:03d}** has `code_{i}` and some plain words after it, ümlaut ✓" for i in range(90))+"\n\nEND-OF-REPLY"
def fake(port): return {"ANTHROPIC_BASE_URL":f"http://127.0.0.1:{port}","ANTHROPIC_AUTH_TOKEN":"dummy","DISABLE_AUTOUPDATER":"1","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1"}
def serve(link,port):
    id=f"api{port}-{tag}"; link.create(id=id,kind="stdio",argv=["python3",f"{target.t}/fake_api.py",str(port),TEXT]); return id
def chat():
    link=Link(target); ids=[serve(link,p) for p in (9101,9102)]; terms=[]
    for n,p in (("ref",9101),("cut",9102)):
        cfg=json.dumps({"hasCompletedOnboarding":True,"theme":"dark","projects":{"/home/dev/w":{"hasTrustDialogAccepted":True}}})
        target.run(f"mkdir -p /home/dev/w /home/dev/chat-{n}; echo {shlex.quote(cfg)} > /home/dev/chat-{n}/.claude.json")
        id=f"chat-{n}-{tag}"
        link.create(id=id,kind="terminal",argv=["/home/dev/.local/bin/claude"],cwd="/home/dev/w",size={"cols":100,"rows":32},env={"CLAUDE_CONFIG_DIR":f"/home/dev/chat-{n}","COLORTERM":"truecolor",**fake(p)})
        terms.append(Terminal(id,100,32))
    ref,cut=terms; ref.attach(link); l=Link(target); cut.attach(l); pid=link.list()[cut.id]["pid"]
    settle(ref,cut,quiet=2); compare("chat-start",cut,ref)
    for t in terms: t.type("hello there")
    time.sleep(.5)
    for t in terms: t.type("\r")
    kills=0; end=time.time()+40
    while "END-OF-REPLY" not in ref.emu.screen() and time.time()<end:
        time.sleep(random.uniform(.2,.9)); l.kill(); kills+=1; time.sleep(random.uniform(0,.4)); l=Link(target); cut.attach(l)
    cut.shows("END-OF-REPLY",30); settle(ref,cut,quiet=2)
    norm=lambda t:re.sub(r" +\|$","|",re.sub(r"[A-Z][a-zé-]+ for \d+s","WORKED",re.sub(r"<[^>]*>","",t.emu.dump())),flags=re.M)
    a,b=norm(cut),norm(ref); items=[len(re.findall(r"Item \d{3}",x)) for x in (a,b)]
    open(V+"/tui-chat.txt","w").write(cut.emu.screen())
    print("  kills mid-reply:",kills,"| text and scrollback", "identical" if a==b else "DIFFERENT","| items cut/ref",items,"| unique",len(set(re.findall(r"Item (\d{3})",a))),"| same process",link.list()[cut.id]["pid"]==pid)
    if a!=b: open(V+"/tui-chat.diff","w").write("\n".join(difflib.unified_diff(b.split("\n"),a.split("\n"),"ref","cut",lineterm="")))
    fresh=Terminal(cut.id,100,32).attach(l); time.sleep(1.5); print("  fresh window same:",fresh.emu.dump()==cut.emu.dump())
    for i in [t.id for t in terms]+ids: link.end(i)
def acpchat():
    link=Link(target); api=serve(link,9103); id=f"acpc-{tag}"
    link.create(id=id,kind="stdio",argv=["/home/dev/acp/claude-agent-acp"],cwd="/home/dev/acp",env={"CLAUDE_CONFIG_DIR":"/home/dev/cfg-acpc",**fake(9103)})
    l=Link(target); a=Agent(id).attach(l); got=lambda:[json.loads(x) for x in list(a.lines)]; ans=lambda n:[m for m in got() if m.get("id")==n and "method" not in m]
    say=lambda n,m,p:a.say({"jsonrpc":"2.0","id":n,"method":m,"params":p})
    say(1,"initialize",{"protocolVersion":1,"clientCapabilities":{}}); a.until(lambda:ans(1),40)
    say(2,"session/new",{"cwd":"/home/dev/acp","mcpServers":[]}); a.until(lambda:ans(2),40)
    if "error" in ans(2)[0]: print("  session/new error",ans(2)[0]); return
    s=ans(2)[0]["result"]["sessionId"]; kills=0
    def prompt(n):
        nonlocal l,kills
        start=len(a.lines); say(n,"session/prompt",{"sessionId":s,"prompt":[{"type":"text","text":"hello"}]}); end=time.time()+45
        while not ans(n) and time.time()<end:
            time.sleep(random.uniform(.2,.9)); l.kill(); kills+=1; time.sleep(random.uniform(0,.4)); l=Link(target); a.attach(l)
        a.until(lambda:ans(n),20)
        ups=[m["params"]["update"] for m in got()[start:] if m.get("method")=="session/update"]
        text="".join(u["content"]["text"] for u in ups if u["sessionUpdate"]=="agent_message_chunk")
        print(f"  prompt {n}: chunks",sum(u["sessionUpdate"]=="agent_message_chunk" for u in ups),"| reply exact:",text==TEXT,"| answers",len(ans(n)),ans(n)[0].get("result",ans(n)[0].get("error")))
    prompt(3); prompt(4); print("  kills:",kills)
    for i in (id,api): link.end(i)
try: globals()[sys.argv[1]](); print(sys.argv[1],"done")
except Exception as e: import traceback; traceback.print_exc()
os._exit(0)
