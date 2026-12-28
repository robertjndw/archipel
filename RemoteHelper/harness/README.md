# Test rig

Runs the real binaries over real ssh connections and cuts those connections at
random moments. Needs Docker for the Linux machines; `mac` starts an
unprivileged `sshd` on 127.0.0.1 as you, reachable only with a throwaway key.

```sh
cd RemoteHelper
zig build release && zig build tools -Doptimize=ReleaseSafe
harness/rig.sh up linux                 # or amd64, mac
python3 harness/prove.py linux          # everything, about 4 minutes
python3 harness/prove.py linux a_ x_    # only some, by prefix; SEED=n for other moments
harness/rig.sh down linux images
```

`claude.py` does the same with the real Claude Code and its chat adapter, which
`rig.sh claude linux` downloads into the container. Nobody signs in: it talks to
a stand-in for the API.

Keys, logs and the Mac's copy of the helper go to `/private/tmp/archipel-rig-<uid>`,
or to `RIG_DIR`. A second rig beside a running one also needs its own `RIG_NAME` and
`RIG_PORT`; it uses that port, the next one and the one 100 above.
