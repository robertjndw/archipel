# User guide

All features and shortcuts. Installation is covered in the [README](../README.md).

- [Islands, projects and worktrees](#islands-projects-and-worktrees)
- [Sessions](#sessions)
- [Chat](#chat)
- [Notifications](#notifications)
- [Reviewing and committing](#reviewing-and-committing)
- [Status bar](#status-bar)
- [Optional features](#optional-features)
- [Remote machines](#remote-machines)
- [Command line](#command-line)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Updates](#updates)

## Islands, projects and worktrees

- Work is grouped as islands > projects > worktrees. Switch islands with
  <kbd>Ctrl</kbd>+<kbd>1</kbd> to <kbd>9</kbd> or a two-finger swipe over the sidebar.
  Agents in other islands keep running, and the island gets a badge when one needs you.
  If "Switch to Desktop N" is turned on in the macOS keyboard settings, it takes
  those keys first; <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>]</kbd> and <kbd>[</kbd> still work.
- Open more than one window with <kbd>⌘</kbd><kbd>N</kbd>, each on its own island or
  worktree and all sharing the same projects. A worktree is open in one window at a time:
  pick it in another and it moves there, with its sessions still running. Run, New Session and
  other commands on a worktree of another window act in that window and bring it forward. Drag a
  project onto the sidebar of a window on another island to move it there.
- Add a worktree from one search field: pick an existing local or remote branch,
  or type a name to create a new one. Worktrees you made with `git worktree` yourself are picked
  up too. To start before you know what to call the branch, press Return on the empty field
  or use New Worktree (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>N</kbd>). The branch gets a generated
  two-word name like `quiet-harbor`, publishing asks for the real name first, and Rename Branch
  works until the branch is published.
- Start a worktree from a GitHub issue: Add Worktree lists the repository's open issues next to
  its branches, and finds one by title, by `#42` or by its link. Picking it creates a branch named
  after it, like `42-fix-login-crash`, and starts your default agent with the issue as its first
  message. Issues come from `gh`. To turn them off, use Pull requests and issues from GitHub in
  Settings > Features.
- New Worktree and Add Worktree in a folder without a git repository offer to create one. Commit
  your files in Changes afterwards, since a worktree starts from a commit.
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
  Ignored files such as `.env` are lost, and Archipel names them before it archives, unless the
  project's own folder has the same copy. The setup script runs again on restore.
  Archiving an island only hides it. Worktrees on other machines can't be archived, only removed.
- Removing a worktree still offers to delete its folder and branch, ticked when its
  pull request was merged. A worktree locked with `git worktree lock` has to be unlocked first,
  which the sheet offers.
- Each project can have a setup script that runs in new worktrees (installing
  dependencies, copying `.env`) and a run script for <kbd>⌘</kbd><kbd>R</kbd>.

## Sessions

- Agents run in [Ghostty](https://ghostty.org) terminals that use your Ghostty
  config and your login shell environment. Relative and `path:line` links in the
  terminal open the file at that line. On another machine, relative ones start at the
  worktree's folder.
- Presets start an agent with extra arguments. They are in File > New Session with
  Preset, and the first nine are on <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>1</kbd> to <kbd>9</kbd>.
- After a relaunch, agents resume the conversation they were in. History
  (<kbd>⌘</kbd><kbd>Y</kbd>) reopens an older one.
- Press <kbd>Space</kbd> in the sidebar to peek at the session under the pointer
  without switching to it. The arrow keys go through the worktrees and leave the keyboard in
  the sidebar; <kbd>Return</kbd> moves it to the one you picked.
- Drop files onto a session to paste their paths. A terminal on another machine doesn't take
  them, since the files aren't there.
- When an agent starts a dev server, its URL shows up as a link on the tab, in a terminal
  and in a chat. On a narrow tab it is in the tab's context menu.
- Web links open in your browser, or in a tab if you choose that under Settings > General.
  While such a tab has the focus, <kbd>⌘</kbd><kbd>R</kbd> reloads the page instead of running
  the project, <kbd>⌘</kbd><kbd>F</kbd> searches it and <kbd>⌘</kbd><kbd>+</kbd> zooms it. With
  a single pane <kbd>⌘</kbd><kbd>[</kbd> and <kbd>]</kbd> go back and forward. Downloads go to your
  browser, and Archipel asks before it opens a link to another app.

## Chat

- Claude Code, Codex and OpenCode can also run as a chat instead of a terminal,
  using the [Agent Client Protocol](https://agentclientprotocol.com). Settings > Agents
  decides which one new sessions get, and <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>C</kbd> switches
  a running session.
- Type `@` to mention a file. <kbd>⌘</kbd><kbd>F</kbd> searches the conversation, and
  prompts you send while the agent is busy wait in a queue.
- What you typed and didn't send is still there after you quit Archipel, and so is a first
  message, such as an issue's text, that was still waiting for the chat to start. It is kept in
  `~/Library/Application Support/Archipel/unsent-prompts.json`, which only your account can read.
  Images you pasted are in `pasted-images` next to it. They stay as long as an unsent message
  uses them, and otherwise for about three days.
- Questions and permission requests are answered right in the chat. Finished steps
  fold away, subagents and background work stay visible, and file paths in replies
  are links.
- MCP servers you add under Settings > MCP Servers are available in every agent's chats,
  except in projects on another machine.
- Chats with Claude Code and Codex need an adapter from the ACP registry. Archipel
  downloads it when you start the first chat, or earlier from Settings > Agents, which also
  offers updates. Each remote machine has its own adapter and its own row there. Adapters
  that come from npm need Node.js on your login `PATH`.
- <kbd>⌘</kbd><kbd>+</kbd> and <kbd>⌘</kbd><kbd>-</kbd> zoom the chat. They do the same for files
  and diffs.

## Notifications

- A worktree row lights up when its agent finishes or asks for input.
- Notifications have Allow, Deny and Reply buttons, so you can answer an agent
  without switching to Archipel. When it isn't certain which request the agent is showing, they
  open the session instead. They are held back while you share your screen.
- The Dock icon gets a badge, and the menu bar icon lists the sessions that wait
  for you, stopped with an error, are working or have finished something you haven't seen, in
  that order. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> jumps to the next one
  that needs you.
- On macOS 27.3 and later, a Live Activity appears in the menu bar while agents are working,
  waiting for you or have finished something you haven't seen, and disappears once there is
  nothing left to show. Open it to see the most pressing sessions, click one to jump to it, or
  allow or deny the request on top. While it shows, it drops down for a few seconds with what an
  agent asks or finished, in place of a notification. Turn it off under Settings > Notifications
  to get notifications, with Reply, again.
- The bell in the sidebar header (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>U</kbd>) narrows the
  sidebar to the worktrees that need you, from every island, and jumps to the next
  one. It gets a dot when something is waiting, stopped by an error or has finished.
- Claude sessions show how many subagents they are running.

## Reviewing and committing

![Light mode with an agent session, the file editor and the Files inspector](images/archipel-light.png)

- Split the window into panes, each with tabs for sessions, files and diffs. Split Right moves
  the selected tab to a new pane, or starts a session there when it is the only one. Drag a tab
  to the left or right side of a pane to split it there, or to its middle to move the tab in.
- Side-by-side diffs and an editor with syntax highlighting. View > Wrap Lines breaks long lines
  in both.
- Edits you haven't saved come back after a crash. Until you save or discard them, a copy is kept
  in `~/Library/Application Support/Archipel/unsaved-files`, which only your account can read.
- Leave comments on diff lines and send them to an agent in one go, from the diff or the
  Changes tab.
- Stage, discard, commit, push and pull from the Changes panel, for one file or several selected
  ones. Pull only fast-forwards. A push or commit held up by a slow hook shows what the hook
  prints and can be stopped.
- A branch that is published and has no pull request yet gets a Create Pull Request button, which
  opens GitHub's page for it.
- With `gh` installed and signed in, the sidebar shows each branch's pull request and whether its checks
  pass. Click it or press <kbd>⌥</kbd><kbd>⌘</kbd><kbd>3</kbd> to see the checks and review
  comments. You can send failing logs and comments to an agent, resolve comments, and archive
  the worktree after the merge.
- Open a worktree or file in VS Code, Cursor, Zed, Xcode or another editor.
- Move files and folders to the trash from the Files tab.

## Status bar

- The focused session's model and how full its context is.
- Your Claude and Codex usage limits.
- Stay Awake, which keeps the Mac (and optionally the display) from sleeping while agents work.
  What goes on without this Mac, such as an agent on another machine, doesn't keep it awake.
- CPU and memory per tab, chats and orchestrator runs included, along with processes that
  kept running after their tab was closed. What runs on another machine isn't counted.

## Optional features

Turn them on or off under Settings > Features. Only Pull Request Fixes is on from the start.

- **Smart Suggestions.** Branches get real names, commits a message, sessions a
  title and notifications a plain sentence, written on your Mac by Apple
  Intelligence or by a model of one of your agents. With an agent's model, what the text is
  written from goes to that agent's provider, without the contents of files like `.env` and
  private keys. Your changes are only sent when you ask for a suggestion. The settings list what each
  suggestion sends.
- **Pull Request Fixes.** When a pull request's checks fail or it conflicts with its base
  branch, one click sends an agent the failing logs and review comments, or the conflicting
  files and how to update the branch. You can add instructions of your own to these prompts.
- **Orchestrator** (experimental). Give it a goal and a planner splits it into
  tasks, agents work through them and a reviewer checks their work. Start a run
  with <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>T</kbd>.
- **Worktree Boundaries** (experimental). Set an island or a project to "This Worktree
  Only" and its agents, shells and scripts can change files only in their own worktree,
  enforced by the macOS sandbox. Reading files and the network stay open, so it guards
  against accidents, not against an agent that is trying to get out. Projects on other
  machines are not limited, and a limited session can't have Archipel start anything there.
  Shells keep their history, and npm, pnpm, Yarn, Bun, uv, pip and Go get download caches
  that limited sessions share, so they download a package again the first time. Cargo adds to
  the downloads in your `~/.cargo`. Anything else that writes to your home folder, such as a
  global install, is refused.
- **Remote Machines** (experimental). Keep projects on other Macs and Linux machines you reach
  over ssh. See [Remote machines](#remote-machines).

## Remote machines

Turn on Remote Machines under Settings > Features and add a machine there, as `user@host` or
by its name in your ssh config. Then choose File > Add Remote Project… and pick a folder on it.

- The machine needs macOS or Linux on an arm64 or x86_64 processor, git, and the agents you want
  to use, each signed in there. Archipel connects with your ssh keys and settings, and doesn't
  save a password you type.
- Archipel puts a small helper in `~/.archipel-remote` on the machine, and the adapters for chats
  next to it.
- Terminals, agents and chats run on the machine. They go on while this Mac sleeps or is offline
  and after you quit Archipel, and show up again once it connects. If one ends in the meantime,
  you can still see how it ended for 24 hours.
- The Orchestrator directs its runs from this Mac, so they wait while it sleeps or is offline.
  Quitting Archipel interrupts them until you resume them.
- Restarting the machine ends its sessions. Start one again and the agent resumes its
  conversation.
- Claude can run on this Mac instead, which you choose for each machine. Your Claude login then
  stays here, and Claude reads, edits and runs commands only on the machine. It pauses when this
  Mac sleeps, stops when you quit Archipel, and works in terminals only, not in chats or
  orchestrator runs.
- Push, pull, fetch and pull requests go through this Mac and use its logins, which the machine
  never gets. Before Archipel signs in at a repository's address for the first time, or after the
  address has changed, it asks you to approve it. Approved Addresses… in the machine's menu in
  Settings takes that back. Commits are made and hooks run on the machine.
- `localhost` links open the machine's dev servers on this Mac.
- Disconnect leaves the sessions running. Remove… also ends the ones this Mac started and deletes
  the helper. Your projects' folders stay on the machine.

These don't work there: archiving a worktree, Worktree Boundaries, MCP servers from Settings,
opening a project in another editor or in Finder, cloning a repository, project icons found in
the repository or on GitHub, and the `archipel` command inside a session.

How the status of a session is shown while its machine is away is described in
[How agent status works](agent-status.md#sessions-on-another-machine).

## Command line

The `archipel` command lets a script or an agent ask the running app to do what you do
by hand: make a worktree, start an agent in it, open a file.

```sh
archipel worktree list
archipel worktree create fix/login --agent claude --prompt "Fix the login redirect"
archipel session start --worktree fix/login --agent codex
archipel open Sources/App/Login.swift:42
```

Every session Archipel starts on this Mac has the command already, and `archipel guide` prints a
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
| History | <kbd>⌘</kbd><kbd>Y</kbd> |
| Next / previous tab | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>]</kbd> / <kbd>⇧</kbd><kbd>⌘</kbd><kbd>[</kbd> |
| Tab 1 to 8 / last tab | <kbd>⌘</kbd><kbd>1</kbd>...<kbd>8</kbd> / <kbd>⌘</kbd><kbd>9</kbd> |
| Split right | <kbd>⌘</kbd><kbd>\\</kbd> |
| Focus next / previous pane | <kbd>⌘</kbd><kbd>]</kbd> / <kbd>⌘</kbd><kbd>[</kbd> |
| Forward / back in a web tab, with a single pane | <kbd>⌘</kbd><kbd>]</kbd> / <kbd>⌘</kbd><kbd>[</kbd> |
| Switch island | <kbd>Ctrl</kbd><kbd>1</kbd>...<kbd>9</kbd> |
| Next / previous island | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>]</kbd> / <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>[</kbd> |
| Next session needing attention | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> |
| Show only what needs me in the sidebar | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>U</kbd> |
| Add worktree | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>N</kbd> |
| Switch branch | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>B</kbd> |
| Add project | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> |
| Clone repository | <kbd>⌥</kbd><kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> |
| Run project, or reload the page in a web tab | <kbd>⌘</kbd><kbd>R</kbd> |
| Archive worktree | <kbd>Ctrl</kbd><kbd>⌘</kbd><kbd>A</kbd> |
| Commit | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>C</kbd> |
| Save all files | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>S</kbd> |
| Show Files / Changes / Pull Request / toggle inspector | <kbd>⌥</kbd><kbd>⌘</kbd><kbd>1</kbd> / <kbd>2</kbd> / <kbd>3</kbd> / <kbd>0</kbd> |
| Open in external editor | <kbd>⇧</kbd><kbd>⌘</kbd><kbd>E</kbd> |

<kbd>⌘</kbd><kbd>K</kbd> belongs to the palette everywhere, so it does not clear the
terminal the way it does in other terminal apps. Use <kbd>Ctrl</kbd><kbd>L</kbd> for that.

## Updates

Archipel updates itself, so `brew upgrade` leaves it alone unless you pass `--greedy`.
Beta versions can be turned on under Settings > About. Copies built from source do not
update themselves.
