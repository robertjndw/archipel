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
