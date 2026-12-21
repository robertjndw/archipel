<div align="center">

<img src="docs/images/icon.png" width="128" alt="Archipel app icon">

# Archipel

A macOS app for running coding agents. Claude Code, Codex, OpenCode and plain shells run in
embedded Ghostty terminals, each in its own git worktree, with an Arc style sidebar
that shows what every agent is doing.

![macOS 27](https://img.shields.io/badge/macOS-27-black?logo=apple)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white)
![Terminal](https://img.shields.io/badge/terminal-Ghostty-3551F3)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)

</div>

![Archipel with a Claude Code session next to a side-by-side diff, while the sidebar shows one agent working and one waiting for permission](docs/images/archipel-dark.png)

Running three or four agents at once usually means a pile of terminal tabs,
branches that get in each other's way and a lot of checking whether something
is done yet. In Archipel every task gets its own worktree with its own
sessions, and the sidebar shows which agents are working, waiting for you or done.

## Features

### Islands, projects and worktrees

- Work is grouped as islands > projects > worktrees. Switch islands with
  <kbd>Ctrl</kbd>+<kbd>1</kbd> to <kbd>9</kbd> or a two-finger swipe over the sidebar.
  Agents in other islands keep running, and the island gets a badge when one needs you.
  If "Switch to Desktop N" is turned on in the macOS keyboard settings, it takes
  those keys first; <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>]</kbd> and <kbd>[</kbd> still work.
- Open more than one window with <kbd>⌘</kbd><kbd>N</kbd>, each on its own island or
  worktree and all sharing the same projects. A worktree is open in one window at a time:
  pick it in another and it moves there, with its sessions still running.
- Add a worktree from one search field: pick an existing local or remote branch,
  or type a name to create a new one. Worktrees you made with `git worktree` yourself are picked
  up too. To start before you know what to call the branch, press Return on the empty field
  or use New Worktree (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>N</kbd>). The branch gets a generated
  two-word name like `quiet-harbor`, publishing asks for the real name first, and Rename Branch
  works until the branch is published.
- Start a worktree from a GitHub issue: Add Worktree lists the repository's open issues next to
  its branches, and finds one by title, by `#42` or by its link. Picking it creates a branch named
  after it, like `42-fix-login-crash`, and starts your default agent with the issue as its first
  message. Issues come from `gh`, and the Pull Requests setting turns them off too.
- Switch the branch a worktree has checked out with <kbd>⇧</kbd><kbd>⌘</kbd><kbd>B</kbd>,
  from its context menu or by clicking the branch name in the Changes panel. Pick a
  local or remote branch, or type a name to create one. Uncommitted changes come
  along, and you get a warning when an agent is still working in that worktree.
- Add a project from a folder or clone a repository
  (<kbd>⌥</kbd><kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd>). Drag project headers to reorder them.
- Islands and projects get an SF Symbol and any color. A project can also use an
  icon found in its repository (app icon, favicon or logo) or its owner's GitHub
  avatar. Archipel's own icon can be swapped under Settings > Appearance.
- Archive a worktree when you're done with it. Its folder is deleted, but the branch,
  sessions, tabs and uncommitted files are kept, and Undo or Show Archive… brings it back.
  Ignored files such as `.env` are lost, so the setup script runs again on restore.
  Archiving an island only hides it.
- Removing a worktree still offers to delete its folder and branch, ticked when its
  pull request was merged.
- Each project can have a setup script that runs in new worktrees (installing
  dependencies, copying `.env`) and a run script for <kbd>⌘</kbd><kbd>R</kbd>.

### Sessions

- Agents run in [Ghostty](https://ghostty.org) terminals that use your Ghostty
  config and your login shell environment. Relative and `path:line` links in the
  terminal open the file at that line.
- Presets start an agent with extra arguments. They are in File > New Session with
  Preset, and the first nine are on <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>1</kbd> to <kbd>9</kbd>.
- After a relaunch, agents resume the conversation they were in. Conversation History
  (<kbd>⌘</kbd><kbd>Y</kbd>) reopens an older one.
- Press <kbd>Space</kbd> in the sidebar to peek at the session under the pointer
  without switching to it.
- Drop files onto a session to paste their paths.
- When an agent starts a dev server, its URL shows up as a link on the tab.

### Chat

- Claude Code, Codex and OpenCode can also run as a chat instead of a terminal,
  using the [Agent Client Protocol](https://agentclientprotocol.com). Settings > Agents
  decides which one new sessions get, and <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>C</kbd> switches
  a running session.
- Type `@` to mention a file. <kbd>⌘</kbd><kbd>F</kbd> searches the conversation, and
  prompts you send while the agent is busy wait in a queue.
- Questions and permission requests are answered right in the chat. Finished steps
  fold away, subagents and background work stay visible, and file paths in replies
  are links.
- MCP servers you add under Settings > MCP Servers are available in every agent's chats.
- <kbd>⌘</kbd><kbd>+</kbd> and <kbd>⌘</kbd><kbd>-</kbd> zoom the chat.

### Notifications

- A worktree row lights up when its agent finishes or asks for input.
- Notifications have Allow, Deny and Reply buttons, so you can answer an agent
  without switching to Archipel. They are held back while you share your screen.
- The Dock icon gets a badge, and the menu bar icon lists every session, the ones
  waiting for you first. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> jumps to the next one.
- The bell in the sidebar header (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>U</kbd>) narrows the
  sidebar to the worktrees that need you, from every island, and jumps to the next
  one. It gets a dot when something is waiting.
- Claude sessions show how many subagents they are running.

### Reviewing and committing

![Light mode with an agent session, the file editor and the Files inspector](docs/images/archipel-light.png)

- Split the window into panes, each with tabs for sessions, files and diffs.
- Side-by-side diffs and an editor with syntax highlighting.
- Leave comments on diff lines and send them to an agent in one go.
- Stage, discard, commit, push and pull from the Changes panel. Pull only
  fast-forwards.
- With `gh` installed, the sidebar shows each branch's pull request and whether its checks
  pass. Click it or press <kbd>⌥</kbd><kbd>⌘</kbd><kbd>3</kbd> to see the checks and review
  comments. You can send failing logs and comments to an agent, resolve comments, and archive
  the worktree after the merge.
- Open a worktree or file in VS Code, Cursor, Zed, Xcode or another editor.
- Move files and folders to the trash from the Files tab.

### Status bar

- The focused session's model and how full its context is.
- Your Claude and Codex usage limits.
- Stay Awake, which keeps the Mac (and optionally the display) from sleeping while agents work.
- CPU and memory per terminal, including processes that kept running after
  their tab was closed.

### Optional features

All are off until you turn them on under Settings > Features.

- **Smart Suggestions.** Branches get real names, commits a message, sessions a
  title and notifications a plain sentence, written on your Mac by Apple
  Intelligence or by a model of one of your agents.
- **Orchestrator** (experimental). Give it a goal and a planner splits it into
  tasks, agents work through them and a reviewer checks their work. Start a run
  with <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>T</kbd>.
- **Worktree Boundaries** (experimental). Set an island or a project to "This Worktree
  Only" and its agents, shells and scripts can change files only in their own worktree,
  enforced by the macOS sandbox. Reading files and the network stay open, so it guards
  against accidents, not against an agent that is trying to get out.

## Command line

The `archipel` command lets a script or an agent ask the running app to do what you do
by hand: make a worktree, start an agent in it, open a file.

```sh
archipel worktree list
archipel worktree create fix/login --agent claude --prompt "Fix the login redirect"
archipel session start --worktree fix/login --agent codex
archipel open Sources/App/Login.swift:42
```

Every session Archipel starts has the command already, and `archipel guide` prints a
guide for agents. For other terminals, Settings > General can link it into
`~/.local/bin` and install a short skill that points Claude, Codex and OpenCode at the
guide. Commands leave your selection alone unless you pass `--focus`.

The command talks to Archipel over a Unix socket, the same way the hooks do, so any
program running as you can use it. An agent can also start another agent, with your
default or a preset you name. If you don't want that, turn the command off in
Settings > General.

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Go to island, worktree, session or command | <kbd>⌘</kbd><kbd>K</kbd> |
| New window / close window | <kbd>⌘</kbd><kbd>N</kbd> / <kbd>⇧</kbd><kbd>⌘</kbd><kbd>W</kbd> |
| Open file quickly | <kbd>⌘</kbd><kbd>P</kbd> |
| New worktree without choosing a branch | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>N</kbd> |
| New session with your default agent | <kbd>⌘</kbd><kbd>T</kbd> |
| New session with the other agents | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>T</kbd>, <kbd>⇧</kbd><kbd>⌘</kbd><kbd>T</kbd> |
| Switch to recent tab | <kbd>Ctrl</kbd><kbd>Tab</kbd> |
| New session with a preset | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>1</kbd>...<kbd>9</kbd> |
| New orchestrator run | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>T</kbd> |
| Switch session between chat and terminal | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>C</kbd> |
| Conversation history | <kbd>⌘</kbd><kbd>Y</kbd> |
| Next / previous tab | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>]</kbd> / <kbd>⇧</kbd><kbd>⌘</kbd><kbd>[</kbd> |
| Split right | <kbd>⌘</kbd><kbd>\\</kbd> |
| Focus next / previous pane | <kbd>⌘</kbd><kbd>]</kbd> / <kbd>⌘</kbd><kbd>[</kbd> |
| Switch island | <kbd>Ctrl</kbd><kbd>1</kbd>...<kbd>9</kbd> |
| Next / previous island | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>]</kbd> / <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>[</kbd> |
| Next session needing attention | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> |
| Show only what needs me in the sidebar | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>U</kbd> |
| Add worktree | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>N</kbd> |
| Switch branch | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>B</kbd> |
| Add project | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> |
| Clone repository | <kbd>⌥</kbd><kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> |
| Run project | <kbd>⌘</kbd><kbd>R</kbd> |
| Commit | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>C</kbd> |
| Save all files | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>S</kbd> |
| Show Files / Changes / Pull Request / toggle inspector | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>1</kbd> / <kbd>2</kbd> / <kbd>3</kbd> / <kbd>0</kbd> |
| Open in external editor | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>E</kbd> |

<kbd>⌘</kbd><kbd>K</kbd> belongs to the palette everywhere, so it does not clear the
terminal the way it does in other terminal apps. Use <kbd>Ctrl</kbd><kbd>L</kbd> for that.

## Installation

Download `Archipel-<version>.dmg` from the
[releases](https://github.com/robertjndw/archipel/releases) and drag Archipel into
Applications.

Or install it with [Homebrew](https://brew.sh):

```sh
brew install --cask robertjndw/tap/archipel
```

Archipel updates itself, so `brew upgrade` leaves it alone unless you pass `--greedy`.

### From source

**Requirements:** macOS 27, Xcode 27 and Zig 0.17 (`brew install zig`). You only need
the agents you want to use: [Claude Code](https://docs.anthropic.com/en/docs/claude-code) and/or
[Codex](https://github.com/openai/codex) and/or [OpenCode](https://opencode.ai), plus the [GitHub CLI](https://cli.github.com)
to see pull requests. Chats with Claude Code and Codex need an adapter from the ACP
registry. Archipel downloads it when you start the first chat, or earlier from
Settings > Agents. Adapters that come from npm need Node.js on your login `PATH`.

```sh
git clone https://github.com/robertjndw/archipel.git
cd archipel
./scripts/build-ghostty.sh   # once (delete Vendor/ghostty first after a tag bump)
./scripts/install.sh         # builds a Release copy into /Applications
```

Run `./scripts/install.sh` again to update. It quits and relaunches an installed
copy that is running, and leaves it untouched if the build fails. It replaces a
copy installed from a DMG too. Copies built from source do not update themselves.

Copies installed from a DMG update themselves. Beta versions can be turned on
under Settings > About.

## How agent status works

Archipel starts each agent itself and injects what it needs per launch, so your own
agent configuration is left alone. The one exception is opt-in: with "Full status in
shell tabs" turned on in Settings > Agents > Claude Code, Archipel adds its hook entries to
your Claude `settings.json`, so a Claude you start by hand in a shell tab reports its
status too, and takes them out again when you turn it off. Claude Code gets hooks through
`--settings`.
Codex gets hooks through `-c hooks.<Event>` overrides, plus `notify` and approval
notifications as a fallback. Hooks call `archipel-hook`, which forwards the event to
the app over a Unix socket in `~/Library/Application Support/Archipel`.

Codex only runs hooks you have trusted. The first time it starts with Archipel's hooks
it shows a "Hooks need review" prompt: choose "Trust all and continue" (or trust them
in `/hooks`). Codex remembers that in its own `config.toml`, keyed by the hook's command
line, so Archipel points the hooks at a stable link in its support directory and asks
again only if that path changes. Until the hooks are trusted, status comes from
`notify` and Codex's approval notifications: finished turns and approvals work, but
start of a turn and subagents are not reported. Once hooks report a session, `notify`
is ignored for it so a turn is not finished twice. Settings > Agents > Codex shows
whether the hooks are active.

OpenCode reports through a small plugin that Archipel adds to each OpenCode it starts,
using `OPENCODE_CLI_CONFIG_CONTENT`. OpenCode replaces its plugin list with that value,
so Archipel passes the plugins from your own `cli.json` along with its own; if that file
cannot be read, the plugin is left out and the session is followed through its terminal
title only. OpenCode keeps using your background service and providers. The plugin
reports the conversation shown in its own tab (turns, permission requests, questions and
errors) and ignores the other sessions the shared service knows about. Permission
requests in OpenCode are answered in the terminal, so their notifications only bring the
session forward. Sessions start with `opencode --session=<id>`, which makes resuming work after a
relaunch.

Chat sessions don't use hooks. Archipel talks to the agent over ACP, and turns,
questions and permission requests come in through that connection.

## Development

```sh
./scripts/build-ghostty.sh   # clones Ghostty at a pinned tag and builds GhosttyKit
open Archipel.xcodeproj      # then build and run the Archipel scheme
```

The script clones Ghostty into `Vendor/ghostty` and builds
`GhosttyKit.xcframework` plus Ghostty's runtime resources. Both are ignored by git.

### Signing

The project builds without an Apple Developer account: by default everything is
signed ad-hoc ("Sign to Run Locally"). macOS then treats each rebuild as a new app
and asks again for privacy permissions such as access to `~/Documents`. To sign
with your own team, copy `Configs/Local.xcconfig.example` to `Configs/Local.xcconfig`
(ignored by git) and fill in your team ID and a bundle id prefix of your own.

### Debug builds next to an installed copy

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

### Project layout

- `Archipel/` - the SwiftUI app. `App/` is the entry point and the menu
  commands, `Model/` is `AppModel` and `AppSettings`, `Services/` wraps system
  APIs (notifications, sleep, process stats), and `Views/` has a folder per
  feature. The Xcode groups follow the folders on disk, so new files are picked
  up without touching the project.
- `Packages/ArchipelKit` - `ArchipelCore` (model, status logic, persistence),
  `AgentKit` (agent launch commands, hook decoding, hook socket server),
  `ControlKit` (the `archipel` command's protocol, parser and socket server),
  `GitKit` (async wrapper over git: status, staging, diffs, branches, worktrees),
  `ACPKit` (the Agent Client Protocol client and the adapter registry),
  `ChatUI` (the chat view), `SuggestionKit` (the text Smart Suggestions writes),
  `InspectorUI` (the Files and Changes sidebar), `EditorUI` (the file editor
  and the side-by-side diff view; syntax highlighting comes from highlight.js
  through the HighlighterSwift package), `UISupport` (view helpers those two
  share) and the `archipel-hook` and `archipel-cli` helpers, which agents and
  terminals call. Run `swift test` here. `editor-demo` opens an editor or diff
  in a window of its own.
- `ArchipelUITests/` - end-to-end tests that drive the real app against a
  throwaway workspace and fixture git repositories. Run them with
  `./scripts/ui-tests.sh`; see [CONTRIBUTING.md](CONTRIBUTING.md#ui-tests).
- `Packages/TerminalKit` - the only code that talks to Ghostty. Includes
  `terminal-demo`, a one-window harness for testing a surface in isolation.
- `scripts/` - `build-ghostty.sh`, `install.sh`, `ui-tests.sh`,
  `render-app-icons.sh` for the alternate app icons, and `build-dmg.sh`,
  `notarize.sh` and `build-appcast.py`, which the release workflows use.
  Releases and in-app updates (beta and stable channels) are described in
  [docs/releasing.md](docs/releasing.md).
- `Configs/` - shared build settings and the optional `Local.xcconfig`.

## Contributing

Issues and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md).
Please report security issues privately, see [SECURITY.md](SECURITY.md).

## Acknowledgements

The terminals are [Ghostty](https://github.com/ghostty-org/ghostty), updates come
from [Sparkle](https://sparkle-project.org) and syntax highlighting from
[highlight.js](https://highlightjs.org) through
[HighlighterSwift](https://github.com/smittytone/HighlighterSwift). Their
licenses are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md),
[`Packages/TerminalKit/THIRD_PARTY_NOTICES.md`](Packages/TerminalKit/THIRD_PARTY_NOTICES.md)
and
[`Packages/ArchipelKit/THIRD_PARTY_NOTICES.md`](Packages/ArchipelKit/THIRD_PARTY_NOTICES.md).

## License

Archipel is available under the [MIT License](LICENSE).
