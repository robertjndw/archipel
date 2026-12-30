"""A dev server for the port tests: python3 server.py <port> <host>...

Says "ready <port>" once it listens. With port 0 the system picks one, the same for all hosts.
"""
import asyncio, base64, hashlib, os, socket, sys, urllib.parse

BLOCK = b"".join(i.to_bytes(4, "big") for i in range(16384))


def content(size):
    while size > 0:
        yield BLOCK[:size]
        size -= len(BLOCK)


async def websocket(reader, writer, headers):
    key = headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    accept = base64.b64encode(hashlib.sha1(key.encode()).digest()).decode()
    writer.write(f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode())
    while True:
        first, size = await reader.readexactly(2)
        size &= 0x7F
        if size == 126: size = int.from_bytes(await reader.readexactly(2), "big")
        elif size == 127: size = int.from_bytes(await reader.readexactly(8), "big")
        mask = await reader.readexactly(4)
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(await reader.readexactly(size)))
        length = bytes([size]) if size < 126 else b"\x7e" + size.to_bytes(2, "big") if size < 65536 else b"\x7f" + size.to_bytes(8, "big")
        writer.write(bytes([first]) + length + data)
        await writer.drain()
        if first & 0x0F == 8: return


async def answer(reader, writer):
    request = (await reader.readuntil(b"\r\n\r\n")).decode()
    line, *rest = request.split("\r\n")
    headers = {k.lower(): v.strip() for k, _, v in (l.partition(":") for l in rest if l)}
    method, target, _ = line.split(" ")
    url = urllib.parse.urlsplit(target)
    query = dict(urllib.parse.parse_qsl(url.query))

    def head(extra, status="200 OK"):
        writer.write(f"HTTP/1.1 {status}\r\nConnection: close\r\n{extra}\r\n\r\n".encode())

    def text(body):
        head(f"Content-Type: text/plain\r\nContent-Length: {len(body)}")
        writer.write(body.encode())

    if url.path == "/ws":
        return await websocket(reader, writer, headers)
    elif url.path == "/bytes":
        head(f"Content-Length: {query['n']}")
        for block in content(int(query["n"])):
            writer.write(block)
            await writer.drain()
    elif url.path == "/sum":
        digest = hashlib.sha256()
        for block in content(int(query["n"])): digest.update(block)
        text(digest.hexdigest())
    elif url.path == "/upload":
        # Up to the end of the request's connection, which shows that the end arrives by itself.
        digest, count = hashlib.sha256(), 0
        while data := await reader.read(65536):
            digest.update(data)
            count += len(data)
        text(f"{count} {digest.hexdigest()}")
    elif url.path == "/events":
        head("Content-Type: text/event-stream\r\nCache-Control: no-cache")
        for i in range(int(query["n"])):
            writer.write(f"data: {i}\n\n".encode())
            await writer.drain()
            await seen.acquire()
    elif url.path == "/seen":
        seen.release()
        text("ok")
    elif url.path == "/wait":
        await asyncio.sleep(float(query["for"]))
        text("waited")
    elif url.path == "/quit":
        os._exit(0)
    else:
        text(f"{target} for {headers.get('host')}")


async def serve(reader, writer):
    try:
        await answer(reader, writer)
        await writer.drain()
    except (ConnectionError, asyncio.IncompleteReadError):
        pass
    writer.close()


async def main():
    # Released by /seen for every event the visitor of /events got. Made here, as Python 3.9 (Apple's)
    # ties it to the loop there is at the time.
    global seen
    seen = asyncio.Semaphore(0)
    port, sockets = int(sys.argv[1]), []
    for host in sys.argv[2:]:
        s = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((host, port))
        port = s.getsockname()[1]
        sockets.append(s)
    servers = [await asyncio.start_server(serve, sock=s, backlog=256) for s in sockets]
    print("ready", port, flush=True)
    await asyncio.gather(*(server.serve_forever() for server in servers))

asyncio.run(main())
