import Foundation

/// The text behind `--help` and `archipel guide`. The guide is the one an agent reads before it
/// uses the command, so it lives here with the code it describes and changes with it.
public enum CommandHelp {
    /// Help for a command path such as `worktree create`, or the overview for an empty one.
    public static func text(for path: String) -> String? {
        pages[path]
    }

    private static let pages: [String: String] = [
        "": """
        archipel - ask the running Archipel app to create worktrees, start agents and open files

        Usage: archipel <command> [options]

        Commands:
          status                    Show the app, the current worktree and the agents it can start
          worktree list             List worktrees (alias: ls)
          worktree create           Create a worktree, optionally with an agent working in it
          worktree remove           Remove a worktree (alias: rm)
          session list              List sessions
          session start             Start a session in a worktree
          open <path|url>           Open a file or web address in Archipel
          guide                     Print the guide to using this command, for agents
          skill install             Install the Archipel skill for Claude, Codex or OpenCode

        Options:
          --json                    Print the result as JSON, for every command but guide
          -h, --help                Show help for a command, e.g. archipel worktree create --help
          --version                 Print the version of the app and of its control protocol

        The working directory decides which project and worktree a command applies to.
        Commands leave the user's selection alone; --focus is for when the user asks for it.

        Exit codes: 0 done, 1 refused or failed, 2 usage error, 3 Archipel not reachable.
        """,
        "status": """
        Usage: archipel status [--json]

        Shows the app version, the project and worktree the working directory is in, how many
        sessions are working, waiting or failed, and the agents (with their presets) that can be
        started.
        """,
        "worktree": """
        Usage: archipel worktree <list|create|remove> [options]

          list      List worktrees
          create    Create a worktree, optionally starting an agent in it
          remove    Remove a worktree

        Run 'archipel worktree <command> --help' for the flags of each.
        """,
        "worktree list": """
        Usage: archipel worktree list [--project <project> | --all] [--json]

        Lists the worktrees of the current project, or of the one named by --project, or of every
        project with --all. A * marks a project's main checkout.

          --project <project>   A project's id, path or name
          --all                 Every project (not together with --project)
        """,
        "worktree create": """
        Usage: archipel worktree create [<branch>] [options]

        Creates a worktree the way Archipel does: from the project's base branch, in its worktrees
        folder, running its setup script. Without a branch a name is generated.

          --project <project>   A project's id, path or name (default: the one holding the working directory)
          --existing            Check out a branch that already exists, locally or on a remote
          --agent <agent>       Start this agent in the new worktree (claude, codex, opencode, ...)
          --preset <name>       One of the user's presets for that agent (needs --agent)
          --prompt <text>       The agent's first message; '-' reads it from standard input (needs --agent)
          --focus               Select the new worktree in the app (only when the user asks)

        Prints the path, branch and id of the new worktree.

        Example:
          archipel worktree create fix/login --agent claude --prompt - <<'EOF'
          Fix the login redirect bug described in docs/bugs/login.md. Run the tests when done.
          EOF
        """,
        "worktree remove": """
        Usage: archipel worktree remove <worktree> [--delete-branch] [--force] [--json]

        Removes a worktree's folder and keeps its branch. It never removes a project's main checkout
        or the worktree the command is run from. Without --force it also refuses a worktree with
        uncommitted changes, unsaved editor buffers, sessions with work in flight, commands still
        running in a terminal, such as a dev server, or an orchestrator run that is not over.

          <worktree>        A worktree's id, path, branch or name
          --delete-branch   Delete the branch too, unless it has unmerged commits
          --force           Remove despite the refusals above (only when the user said so)
        """,
        "session": """
        Usage: archipel session <list|start> [options]

          list      List sessions
          start     Start a session in a worktree

        Run 'archipel session <command> --help' for the flags of each.
        """,
        "session list": """
        Usage: archipel session list [--worktree <worktree> | --all] [--json]

        Lists the sessions of the current worktree, of the one named by --worktree, or of every
        worktree with --all, with each one's state: not-started, starting, working, needs-input,
        failed, idle or exited. A session is failed when its last turn or its process ended in an
        error, and working for as long as something it started still runs in the background. One that
        didn't start or exited with an error says why.

          --worktree <worktree>   A worktree's id, path, branch or name
          --all                   Every worktree (not together with --worktree)
        """,
        "session start": """
        Usage: archipel session start [options]

        Starts a session in the current worktree, or the one named by --worktree. Without --agent
        it starts the user's default agent.

          --worktree <worktree>   A worktree's id, path, branch or name
          --agent <agent>         The agent to start (claude, codex, opencode, ...)
          --preset <name>         One of the user's presets for that agent
          --prompt <text>         The agent's first message; '-' reads it from standard input
          --focus                 Select the session in the app (only when the user asks)

        Prints the session's worktree path and id. Waits a few seconds for the session to start and
        fails (exit 1) with the reason when it doesn't.
        """,
        "open": """
        Usage: archipel open <path[:line[:column]]|url> [--worktree <worktree>] [--focus] [--json]

        Opens a file, optionally at a line and column, or an http(s) address in the app. The file
        must exist. A relative path is taken from the working directory.

          --worktree <worktree>   Open it in this worktree (default: the one holding the working directory)
          --focus                 Switch to it and bring Archipel forward (only when the user asks)

        Example:
          archipel open Sources/App/Login.swift:42:7
        """,
        "guide": """
        Usage: archipel guide

        Prints the guide to this command, in Markdown. Agents should read it before their first use.
        """,
        "skill": """
        Usage: archipel skill install [--agent claude|codex|opencode]

        Run 'archipel skill install --help' for details.
        """,
        "skill install": """
        Usage: archipel skill install [--agent claude|codex|opencode] [--json]

        Installs a short skill, archipel-cli, that tells the agent to run 'archipel guide'.
        Claude gets it in ${CLAUDE_CONFIG_DIR:-~/.claude}/skills, Codex and OpenCode in the shared
        ~/.agents/skills. Without --agent it installs for every agent whose configuration folder
        exists. A SKILL.md that Archipel did not write, or that was edited, is left alone (exit 1).
        """,
    ]

    public static let guide = #"""
    # Archipel command line

    `archipel` asks the running Archipel app to do things: create worktrees, start agents in them and open files. `archipel <command> --help` lists the flags; this guide covers the rest. Do not invent commands or flags.

    ## When to use it

    Use `archipel worktree create` instead of raw `git worktree add`. The app creates it from the project's base branch, in the user's worktrees folder, runs the project's setup script and shows it in its sidebar. Raw `git worktree` skips all of that and the app does not track the result.

    ## Context

    The working directory decides the project and worktree: the deepest tracked worktree that holds it. `--project` and `--worktree` take an id, a path, or a name or branch that fits exactly one; an ambiguous one fails and lists the candidates. Projects on another machine are listed with its name; their paths don't exist on this Mac, so pass an id, name or branch for those. Run `archipel status` to see what the app thinks the context is.

    ## Commands

    ```
    archipel status
    archipel worktree list [--project P | --all]
    archipel worktree create [branch] [--project P] [--existing] [--agent A [--preset N] [--prompt T|-]] [--focus]
    archipel worktree remove <worktree> [--delete-branch] [--force]
    archipel session list [--worktree W | --all]
    archipel session start [--agent A] [--preset N] [--worktree W] [--prompt T|-] [--focus]
    archipel open <path[:line[:col]]|url> [--worktree W] [--focus]
    ```

    Add `--json` to any of these commands for the result as JSON; errors then come as `{"error":{"message":...,"candidates":[...]}}` on stdout. Examples:

    ```
    archipel status                                   # app version, current worktree, agents and presets
    archipel worktree list --all                      # * marks a main checkout
    archipel worktree create fix/login --existing     # check out a branch that already exists
    archipel session list --worktree fix/login        # states: working, needs-input, failed, idle ...
    archipel session start --agent codex --worktree fix/login
    archipel open src/login.swift:42:7                # the file must exist
    archipel worktree remove fix/login --delete-branch
    ```

    ## Leave the user's selection alone

    Commands do not move what the user is looking at. Use `--focus` only when the user asks to be taken there.

    ## Handing a task to another agent

    `archipel worktree create <branch> --agent claude --prompt - <<'EOF'` starts a new agent in a new worktree. That agent sees none of this conversation, so write a prompt that stands alone: the goal, the files and branches involved, constraints, how to check the result and what to report. Pass it on standard input with a quoted heredoc so quotes and `$` are not touched:

    ```
    archipel worktree create fix/login --agent claude --prompt - <<'EOF'
    Users are sent to /home after login instead of the page they came from.
    The redirect is in src/auth/login.ts. Keep the existing tests green and
    add one for the redirect. Commit your work on this branch when done.
    EOF
    ```

    Use `archipel session start` for another agent in a worktree that already exists. `--preset` picks one of the user's presets; `archipel status` lists the agents and their presets. A prompt can be up to 128 KB and cannot contain NUL bytes. If the agent doesn't start, `session start` fails with the reason, and `worktree create` keeps the worktree and warns on stderr. The new agent may stop to ask the user for permission or to trust the folder, so it can sit waiting until the user answers.

    ## Removing

    `worktree remove` deletes the worktree's folder and keeps its branch unless you pass `--delete-branch` (a branch with unmerged commits is kept anyway). It always refuses a main checkout and the worktree you are running in. Without `--force` it also refuses uncommitted changes, unsaved editor buffers, sessions with work in flight, commands still running in a terminal (such as a dev server) and orchestrator runs that are not over. If it refuses, tell the user what it found. Use `--force` only when the user said to.

    ## Output and exit codes

    Text output is compact: list columns are aligned, `*` marks a main checkout, and ids are shown only for what you just created. Warnings, such as a failed fetch of the base branch, go to stderr.

    | Code | Meaning |
    | --- | --- |
    | 0 | Done |
    | 1 | Refused or failed; the message says why |
    | 2 | Usage error: fix the command line |
    | 3 | Archipel is not reachable, a sandbox blocked it, or the connection dropped |

    On 3, tell the user rather than working around it. If the connection dropped, whether the command took effect is unknown: check with `worktree list` or `session list` before trying again.

    ## What it cannot do in this version

    It cannot send a message to, read from or wait for another session. After starting an agent, check progress with `archipel session list`; the agent's result is what it commits or reports in its worktree.
    """#
}
