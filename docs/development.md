# Development

## Building

You need macOS 27, Xcode 27 and Zig 0.17 (`brew install zig`).

```sh
./scripts/build-ghostty.sh   # once, and after a tag bump (delete Vendor/ghostty first)
open Archipel.xcodeproj      # then build and run the Archipel scheme
```

The script clones Ghostty at a pinned tag into `Vendor/ghostty` and builds
`GhosttyKit.xcframework` plus Ghostty's runtime resources. Both are ignored by git.

For Remote Machines the app also needs `archipel-remote`, the program it installs on them.
Without it the app still builds, with a warning, but can't connect to a machine.

```sh
cd RemoteHelper && zig build release   # once, and after changing it
```

## Signing

The project builds without an Apple Developer account: by default everything is
signed ad-hoc ("Sign to Run Locally"). macOS then treats each rebuild as a new app
and asks again for privacy permissions such as access to `~/Documents`. To sign
with your own team, copy `Configs/Local.xcconfig.example` to `Configs/Local.xcconfig`
(ignored by git) and fill in your team ID and a bundle id prefix of your own.

## Debug builds next to an installed copy

Debug builds are a separate app, "Archipel Dev" with the bundle id
`<bundle id>.debug`. They keep their own settings and their own workspace, hook
socket and control socket in `~/Library/Application Support/Archipel Dev`, so they
can run next to an installed release without touching its data.

Set `ARCHIPEL_SUPPORT_DIR` to run a build against a throwaway workspace file and
sockets instead. Keep the path short, because Unix socket paths
are limited to about 100 bytes and agent status stops working beyond that.

```sh
open -n --env ARCHIPEL_SUPPORT_DIR=/tmp/archipel-dev path/to/Archipel.app
```

Only one copy at a time can use a support folder. The running one holds a lock on
`instance.lock` in there, and a second one shows an alert and quits.

## Project layout

- `Archipel/` - the SwiftUI app. `App/` is the entry point and the menu
  commands, `Model/` is `AppModel` and `AppSettings`, `Services/` wraps system
  APIs (notifications, sleep, process stats), and `Views/` has a folder per
  feature. The Xcode groups follow the folders on disk, so new files are picked
  up without touching the project.
- `Packages/ArchipelKit` - `ArchipelCore` (model, status logic, persistence),
  `AgentKit` (agent launch commands, hook decoding, hook socket server),
  `ControlKit` (the `archipel` command's protocol, parser and socket server),
  `GitKit` (async wrapper over git: status, staging, diffs, branches, worktrees; its
  `GitRelay` pushes and pulls from this Mac for a repository on another machine),
  `ACPKit` (the Agent Client Protocol client and the adapter registry),
  `ChatUI` (the chat view), `SuggestionKit` (the text Smart Suggestions writes),
  `InspectorUI` (the Files and Changes sidebar), `EditorUI` (the file editor
  and the side-by-side diff view; syntax highlighting comes from highlight.js
  through the HighlighterSwift package), `RemoteFolderKit` (URLs for folders on another
  machine and commands run there), `RemoteKit` (the ssh connection to one and its
  terminals), `RemoteClaudeKit` (Claude on this Mac with tools that act on another
  machine), `UISupport` (view helpers shared by the inspector, the editor, the chat and the app)
  and `SandboxKit` (the sandbox profiles behind Worktree Boundaries). It also builds the
  programs inside the app: `archipel-hook` and `archipel-cli`, which agents and terminals
  call, `archipel-askpass`, which ssh starts to ask for a password or a host key, and
  `archipel-relay`, which runs in the terminal that shows a session on another machine. Run
  `swift test` here. `editor-demo` opens an editor or diff
  in a window of its own.
- `ArchipelTests/` - unit tests of the app target, such as `AppModel`. Run them with
  `./scripts/app-tests.sh`; see [CONTRIBUTING.md](../CONTRIBUTING.md#tests).
- `ArchipelLiveActivity/` - the widget extension that draws the Live Activity.
  `ArchipelLiveActivityShared/` has its Allow and Deny actions, which are compiled into
  the app and the extension.
- `ArchipelUITests/` - end-to-end tests that drive the real app against a
  throwaway workspace and fixture git repositories. Run them with
  `./scripts/ui-tests.sh`; see [CONTRIBUTING.md](../CONTRIBUTING.md#ui-tests).
- `Packages/TerminalKit` - the only code that talks to Ghostty. Includes
  `terminal-demo`, a one-window harness for testing a surface in isolation. Run
  `swift test` here too.
- `RemoteHelper/` - `archipel-remote`, a Zig program that keeps terminals and agents
  running on a remote machine. See its [README](../RemoteHelper/README.md).
- `scripts/` - `build-ghostty.sh`, `install.sh`, `app-tests.sh`, `ui-tests.sh`,
  `embed-remote-helper.sh`, a build phase that copies `archipel-remote` into the app,
  `render-app-icons.sh` for the alternate app icons, and `build-dmg.sh`,
  `notarize.sh` and `build-appcast.py`, which the release workflows use.
  Releases and in-app updates (beta and stable channels) are described in
  [releasing.md](releasing.md).
- `Configs/` - shared build settings and the optional `Local.xcconfig`.

## Installing a copy built from source

```sh
./scripts/install.sh         # builds a Release copy into /Applications
```

Run it again to update. It quits and relaunches an installed copy that is running, and
leaves it untouched if the build fails. It replaces a copy installed from a DMG too.
Copies built from source do not update themselves.
