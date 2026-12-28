# archipel-remote

The program Archipel copies to a remote machine. It keeps terminals and agents
running there while the connection comes and goes.

- `session`: one process per terminal or agent. A terminal's screen is kept by
  Ghostty's terminal core and written out again when a window attaches. One that
  comes back and missed little gets only that. An agent's output is held until the
  app confirms it, and input is counted the same way, so nothing is lost or repeated.
- `bridge`: the far end of one ssh connection. Carries every session and command
  over its stdin and stdout. Sessions go on without it.
- `archipel-hook`: the same program under another name, a link next to it. Agents
  run it for their hooks. It leaves what they say with its session, which holds it
  until the app confirms it.

The bridge also connects to servers on this machine, for pages the user opens on
the Mac (`src/forward.zig`), and says which of the ports a terminal's text names
are listened on, and by which session (`src/ports.zig`). It only ever connects to
127.0.0.1 and ::1. Each connection has a window of its own, and all of them share
one in each direction for what is on the wire, so that a terminal stays quick
beside downloads and uploads.

The protocol is described in `src/frame.zig` and `src/proto.zig`.

Raise the version in `build.zig.zon` and `HelperSetup.swift` with each change to the
helper. Macs with different versions of Archipel can share a machine, and an older
app leaves a newer helper in place as long as both speak the same protocol.

```sh
zig build test       # unit tests
zig build release    # static Linux and Mac binaries in zig-out/release
```

[harness/](harness/README.md) tests it over real ssh connections.
