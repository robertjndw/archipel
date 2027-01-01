# How agent status works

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
again only if that path changes. On another machine there is one more hook, `Interrupt`,
which Codex asks about there once. Until the hooks are trusted, status comes from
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
errors) and ignores the other sessions the shared service knows about. When you switch to
another conversation in the tab, the session takes on the state of that one. Permission
requests in OpenCode are answered in the terminal, so their notifications only bring the
session forward. Sessions start with `opencode --session=<id>`, which makes resuming work after a
relaunch.

Chat sessions don't use hooks. Archipel talks to the agent over ACP, and turns,
questions and permission requests come in through that connection.

## Sessions on another machine

An agent on another machine goes on while this Mac can't reach it, so its status is what it
was last seen doing. A connection that is right back changes nothing. After about 15 seconds
without one, or at once when only you can connect again, a session that was at work or waiting
for you shows a gray, still symbol and "Last seen working" or "Last seen waiting for you". It
no longer counts as working or waiting in the menu bar, the status bar, the Dock badge, the
Live Activity or the list of what needs you, since nobody knows whether it still is and a
request can't be answered from here. Results and errors that had arrived stay. When the
machine is back, the session shows its last status again until it reports something new.

A run of the Orchestrator that was at work shows the same. What it asks you, such as to approve
its plan, is answered on this Mac and still counts.

The same goes for turning Remote Machines off. When a machine is removed, its sessions become
idle. A session that has yet to be shown again, for example after a relaunch, has no status
until its machine is connected.

`archipel session list` still names the last known state. `archipel status` does not count it.

What runs in a shell on another machine can't be seen from here, so closing or restarting one
asks first once you have pressed Return in it or it was there before Archipel started.

Neither the processes nor the transcript of an agent there can be looked at. A background
command counts as a server as soon as its name looks like one. Other background work holds the
result back until the agent reports its end, or until nothing was heard of it for 10 minutes
while the machine was connected. The session then shows as finished, although the work may
still be running.

## When a request counts as answered

No agent reports that you approved something. Its next report comes when the command has
ended, which can take minutes. So when you press a key that can answer the prompt while
Claude or Codex asks for approval, Archipel looks at the terminal once more half a second
later (a second on another machine), and takes the request as answered if the prompt is
gone. Keys that only cover the prompt, such as Control-O in Claude, don't count.

Otherwise a request is answered when the tool call it was for ends, whether it worked or
not. Calls run side by side, so another one that starts or ends leaves the request waiting,
unless the terminal shows no prompt any more. A subagent's request also stays when the main
turn ends. OpenCode names each request it opens and closes, so answering one of several
leaves the others waiting.

Allow and Deny in a notification or the Live Activity answer only the request they name. When
several are waiting, when the prompt in the terminal doesn't show what you read, or when the
session's machine is out of reach, they open the session instead.

Claude's multiple choice questions and plans come in as permission requests. Questions are
shown as questions, and neither can be answered from a notification.

## When a turn counts as finished

Claude can end a turn while a workflow, background agent, shell or monitor is still
running. It starts another turn when that work ends. Until then the session keeps
showing progress, and the "Finished" notification comes after the last turn. If you stop
the work yourself, the turn counts as finished shortly after.

The notification is about one session, so it comes even while another one in the same worktree
is still working. The worktree's row lights up once all of them are done.

Servers are an exception, since they never end. A background command counts as a server
when it listens on a port and looks like one, for example `npm run dev`. A file watcher
does not, so a session with one running keeps showing progress. Any other command, such as
`go run .`, counts once its port has stayed open for a minute, unless its name says that it
is a test, a check or a training job.

When Claude runs on this Mac and works on another machine, it isn't told when a background
command there ends, so no other turn follows and the result is shown right away. The
session still counts the command, and closing it asks first.

A turn you stop yourself has no result, so it is not announced. Codex and Claude write to
their transcript when that happens, and Archipel reads it when you press Esc or Control-C
and when the terminal's title or progress changes. The transcript of a session on another
machine can't be read, so there the `Interrupt` hook reports it. Claude has that hook since
2.1.335. Older versions warn about a hook they don't know, so they are not given it, and a
turn you stop there keeps showing as working until the next one ends.

If a turn ends in an error such as a rate limit, the session shows a red warning and the
notification says "Stopped by an error". A process that crashes and a chat that can't start count
as errors too.

Codex has no hook for errors, so they are read from its session log, once its hooks are
trusted and only on this Mac. It doesn't report background tasks. A Claude you start in a
shell tab without "Full status in shell tabs" reports neither. OpenCode only reports errors.
