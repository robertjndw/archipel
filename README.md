<div align="center">

<img src="docs/images/icon.png" width="128" alt="Archipel app icon">

# Archipel

A macOS app for running several coding agents at once. Claude Code, Codex and OpenCode run in
embedded Ghostty terminals, each in its own git worktree.

[![Latest release](https://img.shields.io/github/v/release/robertjndw/archipel?include_prereleases&label=release)](https://github.com/robertjndw/archipel/releases)
![macOS 27](https://img.shields.io/badge/macOS-27-black?logo=apple)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[Install](#install) · [Quick start](#quick-start) · [User guide](docs/guide.md) · [Contributing](CONTRIBUTING.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/archipel-dark.png">
  <img src="docs/images/archipel-light.png" alt="Archipel with a Claude Code session next to the code it changed, while the sidebar shows one agent working and one waiting for permission">
</picture>

</div>

Running three or four agents at once usually means a pile of terminal tabs, branches that
get in each other's way and a lot of checking whether something is done yet. In Archipel
every task gets its own worktree with its own sessions, and the sidebar shows which agents
are working, waiting for you or done.

## Features

- Create a worktree from a branch, a new name or a GitHub issue. Archive it when you're done;
  the branch and sessions are kept in case you need them again.
- Worktrees light up in the sidebar when an agent finishes or asks for input. Notifications
  have Allow, Deny and Reply buttons.
- On macOS 27.3, a Live Activity in the menu bar shows what your agents are doing and lets you
  allow or deny requests from any app.
- Sessions are [Ghostty](https://ghostty.org) terminals that use your own config. Agents can also
  run as a chat, and <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>C</kbd> switches a running session.
- Comment on lines in a side-by-side diff and send the comments to an agent. Stage, commit and
  push from the same window.
- The sidebar shows each branch's pull request and its checks. Failing logs and review comments
  can be sent to an agent.
- Agents resume their conversations after a relaunch.
- Scripts and agents can create worktrees and start sessions with the `archipel` command.
- Your agent configuration is left alone unless you
  [opt in to status for shell tabs](docs/agent-status.md).

The [user guide](docs/guide.md) has the full list, including Smart Suggestions, the
experimental Orchestrator and projects on remote machines.

## Install

With [Homebrew](https://brew.sh):

```sh
brew install --cask robertjndw/tap/archipel
```

Or download the DMG from the [releases page](https://github.com/robertjndw/archipel/releases)
and drag Archipel into Applications. Archipel updates itself after that.

You need macOS 27 and at least one agent:
[Claude Code](https://docs.anthropic.com/en/docs/claude-code),
[Codex](https://github.com/openai/codex) or [OpenCode](https://opencode.ai).
The [GitHub CLI](https://cli.github.com) is optional, for issues and pull requests.

## Quick start

1. Add a project folder with <kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd>.
2. Add a worktree with <kbd>⇧</kbd><kbd>⌘</kbd><kbd>N</kbd>: pick a branch or an issue, or type a new name.
3. Start your default agent with <kbd>⌘</kbd><kbd>T</kbd> and give it a task.
4. Do the same for the next task. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> jumps to the next agent that needs you.

<kbd>⌘</kbd><kbd>K</kbd> opens the command palette, and the guide lists
[all keyboard shortcuts](docs/guide.md#keyboard-shortcuts).

You can also do this from a script:

```sh
archipel worktree create fix/login --agent claude --prompt "Fix the login redirect"
```

The command is ready in every session Archipel starts on this Mac. See
[Command line](docs/guide.md#command-line) for using it in other terminals.

## Build from source

With Xcode 27 and Zig 0.17 (`brew install zig`):

```sh
git clone https://github.com/robertjndw/archipel.git
cd archipel
./scripts/build-ghostty.sh   # once
./scripts/install.sh         # builds a Release copy into /Applications
```

See [Development](docs/development.md) for debug builds, signing and the project layout.

## Contributing

Issues and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md).
Please report security issues privately, see [SECURITY.md](SECURITY.md).

## Acknowledgements

Archipel builds on [Ghostty](https://github.com/ghostty-org/ghostty),
[Sparkle](https://sparkle-project.org), [highlight.js](https://highlightjs.org) and
[HighlighterSwift](https://github.com/smittytone/HighlighterSwift). Their licenses are in the
third-party notices for the [app](THIRD_PARTY_NOTICES.md),
[TerminalKit](Packages/TerminalKit/THIRD_PARTY_NOTICES.md) and
[ArchipelKit](Packages/ArchipelKit/THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE)
