import ArchipelCore
import Foundation
import XCTest

/// One message the stand-in chat agent received from the app, or an answer it was given.
struct ChatAgentMessage: Decodable, Equatable {
    var method: String
    var sessionId: String?
    /// What the user typed, for `session/prompt`; the option chosen, for `permission-answer`.
    var text: String?
}

/// Where the stand-in `opencode` writes down what happened, and the trigger a test pulls.
struct ChatAgentStub {
    /// Every launch, chat and terminal alike, in the format of `installRecordingAgentStub(named:)`.
    let launches: URL
    fileprivate let log: URL
    fileprivate let finishTrigger: URL

    /// Everything the agent received, oldest first. A line still being written is skipped and
    /// shows up on the next read.
    func received() throws -> [ChatAgentMessage] {
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap {
            try? JSONDecoder().decode(ChatAgentMessage.self, from: Data($0.utf8))
        }
    }

    func received(_ method: String) throws -> [ChatAgentMessage] {
        try received().filter { $0.method == method }
    }

    /// The text of every prompt the agent was sent, oldest first.
    func prompts() throws -> [String] {
        try received("session/prompt").compactMap(\.text)
    }

    /// The prompts of one orchestrator role, oldest first. Every role prompt starts with its marker
    /// line, which is also what the stub keys on; answers typed into a role's chat have none and
    /// are not listed here, only in `prompts()`.
    func prompts(for role: RunRole) throws -> [String] {
        try prompts().filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(RolePrompts.marker(for: role)) }
    }

    /// The option the app answered each permission request with, or "cancelled".
    func permissionAnswers() throws -> [String] {
        try received("permission-answer").compactMap(\.text)
    }

    /// The launches that served the chat, as opposed to those that ran in a terminal.
    func chatLaunches() throws -> [AgentLaunch] {
        try AgentLaunch.all(in: launches).filter { $0.arguments == ["acp"] }
    }

    /// Lets a turn started with a prompt containing "slow" finish normally.
    func finishSlowTurn() throws {
        try Data().write(to: finishTrigger)
    }
}

extension Sandbox {
    /// An `opencode` that serves the Agent Client Protocol when the app runs it as `opencode acp`
    /// for a chat, and otherwise stands in for the terminal CLI like the recording stub. OpenCode
    /// needs no registry download: the app runs whatever `opencode` the PATH finds with `acp`.
    ///
    /// The prompt picks what a turn does, so a test chooses by what it types:
    /// - "crash": one chunk, then the process exits with status 3.
    /// - "permission": an edit of notes.txt that asks first, with OpenCode's own options. Allowing
    ///   it completes the turn, rejecting fails the edit and cancels the turn.
    /// - "tool": a read of README.md that completes, then "I read README.md."
    /// - "slow": "Working slowly.", then nothing until session/cancel or `finishSlowTurn()`.
    /// - anything else: "Echo: <prompt>", streamed in two chunks.
    ///
    /// The orchestrator's role prompts start with a marker line (`RolePrompts.marker(for:)`) and
    /// are answered with the structured block each role must end with, whatever else they say.
    /// What the goal asks for travels through the plan: a keyword in the goal ends up in the first
    /// task's title, and the stub reads it back from the worker's "Your task:" line (only that
    /// line: later tasks list their dependencies' titles too).
    /// - planner: "Here is the plan." and an `archipel-plan` block with milestone "Basics" and two
    ///   write tasks, "Add greeting" (T1) and "Add farewell" (T2, after T1), one check each. The
    ///   goal may add `two-milestones` (one task each), `read-only-task` (a read-only T3), and
    ///   `ask-first` (a plain question first, the plan once the user's answer arrives). A re-plan
    ///   prompt gets the same plan back, with a rationale.
    /// - worker: a `done` handoff with every check from the prompt reported as passed. A first task
    ///   title ending in `check-fail` reports them failed, `ask-task` is `blocked` with a question
    ///   until the next prompt of the session answers it, `slow-task` holds the turn like "slow"
    ///   and hands off once released, and `permission-task` asks to edit notes.txt first, like
    ///   "permission".
    /// - reviewer: a `pass`. A goal with `finding` gets `changesRequested` with one major finding
    ///   ("Greeting is not wired up") from the first review of the run, a `pass` from every later one.
    /// A prompt without a marker in a session whose first prompt had one (an answer, a repair
    /// request) is answered by the same role as a follow-up.
    ///
    /// Conversations are kept on disk in the sandbox, so `session/load` replays them after a
    /// relaunch, a restart or a switch to the terminal and back. Session ids count up from
    /// `ses_stub1`. Written in Perl with core modules only, because a shell script cannot read
    /// JSON-RPC sensibly.
    func installChatAgentStub() throws -> ChatAgentStub {
        let stub = ChatAgentStub(
            launches: root.appending(path: "opencode-launches.txt"),
            log: root.appending(path: "opencode-acp-log.txt"),
            finishTrigger: root.appending(path: "opencode-finish-slow")
        )
        let script = #"""
            #!/usr/bin/perl
            use strict;
            use warnings;
            use Cwd qw(getcwd);
            use IO::Handle;
            use IO::Select;
            use JSON::PP;

            STDOUT->autoflush(1);
            # The app may close the pipe while a reply is still on its way.
            $SIG{PIPE} = 'IGNORE';

            my $root = '\#(root.path)';
            my $launches = "$root/opencode-launches.txt";
            my $log = "$root/opencode-acp-log.txt";
            my $state = "$root/opencode-acp-state";
            my $finishSlow = "$root/opencode-finish-slow";

            # The same record as the recording stub's, in one write so two launches never interleave.
            {
                my $record = 'session=' . ($ENV{ARCHIPEL_SESSION_ID} // '') . "\n"
                    . 'socket=' . ($ENV{ARCHIPEL_SOCKET} // '') . "\n"
                    . 'cwd=' . getcwd() . "\n";
                $record .= "argument=$_\n" for @ARGV;
                $record .= "\#(Self.endOfLaunch)\n";
                open(my $handle, '>>', $launches) or die "cannot write the launch record: $!";
                print $handle $record;
                close($handle);
            }

            # The terminal interface runs `opencode -s <id>`: nothing to serve, only to stay alive.
            unless (@ARGV && $ARGV[0] eq 'acp') {
                sleep 1 while 1;
            }

            mkdir($state) unless -d $state;
            my $json = JSON::PP->new->utf8->canonical;
            my $cwd = getcwd();
            my $mode = 'build';
            my $nextRequestID = 0;
            my $nextMessageID = 0;

            # Files the tests read

            sub append_line {
                my ($path, $line) = @_;
                open(my $handle, '>>', $path) or die "cannot append to $path: $!";
                print $handle "$line\n";
                close($handle);
            }

            sub log_event {
                my (%entry) = @_;
                append_line($log, $json->encode(\%entry));
            }

            sub history_file { "$state/$_[0].jsonl" }

            sub remember {
                my ($sessionID, $role, $text) = @_;
                append_line(history_file($sessionID), $json->encode({ role => $role, text => $text }));
            }

            sub history {
                my ($sessionID) = @_;
                open(my $handle, '<', history_file($sessionID)) or return;
                my @entries = map { $json->decode($_) } grep { /\S/ } <$handle>;
                close($handle);
                return @entries;
            }

            # A counter on disk, so a session started after a relaunch or a restart gets an id of its own.
            sub new_session_id {
                my $counter = "$state/counter";
                my $count = 0;
                if (open(my $handle, '<', $counter)) {
                    $count = <$handle> // 0;
                    close($handle);
                }
                $count += 1;
                open(my $handle, '>', $counter) or die "cannot write $counter: $!";
                print $handle $count;
                close($handle);
                return "ses_stub$count";
            }

            # Talking JSON-RPC

            sub send_message { print $json->encode($_[0]) . "\n" }

            sub respond { send_message({ jsonrpc => '2.0', id => $_[0], result => $_[1] }) }

            sub respond_error {
                my ($id, $code, $message) = @_;
                send_message({ jsonrpc => '2.0', id => $id, error => { code => $code, message => $message } });
            }

            sub update {
                my ($sessionID, $update) = @_;
                send_message({ jsonrpc => '2.0', method => 'session/update', params => { sessionId => $sessionID, update => $update } });
            }

            sub message_chunk {
                my ($sessionID, $kind, $messageID, $text) = @_;
                update($sessionID, { sessionUpdate => $kind, messageId => $messageID, content => { type => 'text', text => $text } });
            }

            my $buffer = '';
            my $input = IO::Select->new(\*STDIN);

            # The next message from the app, or undef when none came within `$timeout` seconds (no timeout
            # waits for good). Read with sysread into a buffer of our own: Perl's buffered <STDIN> and
            # select() disagree about what is still unread.
            sub next_message {
                my ($timeout) = @_;
                while (1) {
                    while ($buffer =~ s/^([^\n]*)\n//) {
                        my $message = eval { $json->decode($1) };
                        next unless ref $message eq 'HASH';
                        if (defined $message->{method}) {
                            my $params = $message->{params} // {};
                            my %entry = (method => $message->{method});
                            $entry{sessionId} = $params->{sessionId} if defined $params->{sessionId};
                            $entry{text} = prompt_text($params) if $message->{method} eq 'session/prompt';
                            log_event(%entry);
                        }
                        return $message;
                    }
                    return undef if defined $timeout && !$input->can_read($timeout);
                    my $read = sysread(STDIN, $buffer, 65536, length $buffer);
                    # End of input is how the app stops a chat.
                    exit 0 unless $read;
                }
            }

            sub prompt_text {
                my ($params) = @_;
                return join '', map { $_->{text} // '' } grep { ($_->{type} // '') eq 'text' } @{ $params->{prompt} // [] };
            }

            # The agent

            sub config_options {
                return [{
                    id => 'mode', name => 'Session Mode', category => 'mode', type => 'select', currentValue => $mode,
                    options => [
                        { value => 'build', name => 'Build', description => 'The default agent.' },
                        { value => 'plan', name => 'Plan', description => 'Read-only agent.' },
                    ],
                }];
            }

            # Answers everything outside a turn, and whatever arrives during one that the turn does not wait for.
            sub handle {
                my ($message) = @_;
                my $method = $message->{method};
                # A response nobody waits for any more.
                return unless defined $method;
                my $id = $message->{id};
                my $params = $message->{params} // {};

                if ($method eq 'initialize') {
                    respond($id, {
                        protocolVersion => 1,
                        agentCapabilities => {
                            loadSession => JSON::PP::true,
                            promptCapabilities => { embeddedContext => JSON::PP::true, image => JSON::PP::false },
                        },
                        authMethods => [],
                        agentInfo => { name => 'OpenCode', version => '0.0.0-stub' },
                    });
                } elsif ($method eq 'session/new') {
                    my $sessionID = new_session_id();
                    # Exists from here on, as a real session does, so loading it later finds it.
                    append_line(history_file($sessionID), '');
                    respond($id, { sessionId => $sessionID, configOptions => config_options() });
                } elsif ($method eq 'session/load') {
                    my $sessionID = $params->{sessionId} // '';
                    unless (-e history_file($sessionID)) {
                        respond_error($id, -32002, "Session not found: $sessionID");
                        return;
                    }
                    # The replay comes before the response, the way OpenCode sends it.
                    for my $entry (history($sessionID)) {
                        my $kind = $entry->{role} eq 'user' ? 'user_message_chunk' : 'agent_message_chunk';
                        message_chunk($sessionID, $kind, 'msg_replay' . ++$nextMessageID, $entry->{text});
                    }
                    respond($id, { configOptions => config_options() });
                } elsif ($method eq 'session/set_config_option') {
                    $mode = $params->{value} if ($params->{configId} // '') eq 'mode';
                    respond($id, { configOptions => config_options() });
                } elsif ($method eq 'session/prompt') {
                    run_turn($id, $params);
                } elsif (defined $id) {
                    respond_error($id, -32601, "Method not found: $method");
                }
                # Any other notification, session/cancel outside a turn included, needs no answer.
            }

            # Orchestrator roles

            sub role_of {
                my ($text) = @_;
                return $1 if $text =~ /\A\s*\[archipel:(planner|worker|reviewer)\]/;
                return undef;
            }

            # What started the session. Every session is a process of its own and the history is on
            # disk, so the role, the goal and the task come from here and never from memory.
            sub first_prompt {
                my ($sessionID) = @_;
                for my $entry (history($sessionID)) {
                    return $entry->{text} if $entry->{role} eq 'user';
                }
                return '';
            }

            # A keyword that is not part of a longer one: "finding" is not in "findings".
            sub has_word {
                my ($text, $word) = @_;
                return $text =~ /(?<![\w-])\Q$word\E(?![\w-])/ ? 1 : 0;
            }

            sub fenced {
                my ($tag, $data) = @_;
                return "```$tag\n" . $json->encode($data) . "\n```\n";
            }

            sub plan_reply {
                my ($goal, $isRevision) = @_;
                my $keyword = '';
                for my $word (qw(slow-task ask-task check-fail permission-task finding)) {
                    if (has_word($goal, $word)) { $keyword = $word; last; }
                }
                my $greeting = {
                    id => 'T1', title => 'Add greeting' . ($keyword ? " $keyword" : ''), kind => 'write', dependsOn => [],
                    instructions => 'Add a greeting to the project.', acceptanceChecks => ['The greeting is added'],
                };
                my $farewell = {
                    id => 'T2', title => 'Add farewell', kind => 'write', dependsOn => ['T1'],
                    instructions => 'Add a farewell to the project.', acceptanceChecks => ['The farewell is added'],
                };
                my @milestones;
                if (has_word($goal, 'two-milestones')) {
                    @milestones = (
                        { id => 'M1', title => 'Basics', goal => 'The greeting exists.', tasks => [$greeting] },
                        { id => 'M2', title => 'Extras', goal => 'The farewell exists.', tasks => [$farewell] },
                    );
                } else {
                    my @tasks = ($greeting, $farewell);
                    push @tasks, {
                        id => 'T3', title => 'Check notes', kind => 'readOnly', dependsOn => [],
                        instructions => 'Read notes.txt and report what it says.', acceptanceChecks => ['The notes were read'],
                    } if has_word($goal, 'read-only-task');
                    @milestones = ({ id => 'M1', title => 'Basics', goal => 'The greeting and the farewell exist.', tasks => \@tasks });
                }
                return {
                    summary => 'Add a greeting and a farewell.', context => '', needsUser => undef,
                    rationale => $isRevision ? 'Kept the plan as it was.' : undef, milestones => \@milestones,
                };
            }

            sub planner_turn {
                my ($id, $sessionID, $messageID, $first, $followup) = @_;
                my ($goal) = $first =~ /Goal:\n(.*?)\n\nRepository:/s;
                $goal //= $first;
                my $revision = $first =~ /called again to revise the plan/ ? 1 : 0;
                if (!$followup && !$revision && has_word($goal, 'ask-first')) {
                    finish_turn($id, $sessionID, $messageID, 'end_turn', 'Which language should the greeting be in?');
                    return;
                }
                finish_turn($id, $sessionID, $messageID, 'end_turn', "Here is the plan.\n\n", fenced('archipel-plan', plan_reply($goal, $revision)));
            }

            sub worker_turn {
                my ($id, $sessionID, $messageID, $first, $followup) = @_;
                my ($title) = $first =~ /^Your task: [^:\n]+: (.*)$/m;
                $title //= 'the task';
                my ($kind) = $first =~ /^Kind: (\w+)$/m;
                # The checks as the prompt lists them, so a plan the user edited is reported as edited.
                my @checks;
                if ($first =~ /^Acceptance checks:\n(.*?)(?:\n\n|\z)/ms) {
                    my $block = $1;
                    for my $line (split /\n/, $block) {
                        push @checks, $1 if $line =~ /^\d+\. (.*)$/;
                    }
                }
                @checks = ('The check passes') unless @checks;
                my $outcome = has_word($title, 'check-fail') ? 'fail' : 'pass';
                my %done = (
                    status => 'done', summary => "Done: $title", deviations => [], concerns => [], blocker => undef,
                    filesTouched => ($kind // '') eq 'readOnly' ? [] : ['notes.txt'],
                    checks => [map { +{ check => $_, command => 'stub', outcome => $outcome, detail => 'Reported by the stand-in agent.' } } @checks],
                );

                if (has_word($title, 'ask-task') && !$followup) {
                    my $blocked = fenced('archipel-handoff', { %done, status => 'blocked', summary => 'I need an answer first.', checks => [], filesTouched => [], blocker => 'Which wording should the greeting use?' });
                    finish_turn($id, $sessionID, $messageID, 'end_turn', "I have a question.\n\n", $blocked);
                    return;
                }
                my $handoff = fenced('archipel-handoff', \%done);
                if (has_word($title, 'slow-task')) {
                    slow_turn($id, $sessionID, $messageID, "\n\n$handoff");
                } elsif (has_word($title, 'permission-task')) {
                    permission_turn($id, $sessionID, $messageID, "Edited notes.txt.\n\n$handoff");
                } else {
                    finish_turn($id, $sessionID, $messageID, 'end_turn', "Finished the task.\n\n", $handoff);
                }
            }

            sub reviewer_turn {
                my ($id, $sessionID, $messageID, $first) = @_;
                my ($goal) = $first =~ /Goal of the run:\n(.*?)\n\nWorktree:/s;
                $goal //= '';
                # One process per session: that the finding was already reported is kept on disk.
                my $reported = "$state/finding-reported";
                my $report = { verdict => 'pass', summary => 'Nothing to change.', findings => [] };
                if (has_word($goal, 'finding') && !(-e $reported)) {
                    append_line($reported, $sessionID);
                    $report = {
                        verdict => 'changesRequested', summary => 'One problem.',
                        findings => [{
                            id => 'F1', severity => 'major', title => 'Greeting is not wired up',
                            detail => 'The greeting is added but nothing calls it.', file => 'notes.txt', line => 1,
                            verify => 'The greeting is called from the entry point.',
                        }],
                    };
                }
                finish_turn($id, $sessionID, $messageID, 'end_turn', "Here is my review.\n\n", fenced('archipel-findings', $report));
            }

            # Answers a prompt of an orchestrator role, or returns false for any other prompt.
            sub role_turn {
                my ($id, $sessionID, $messageID, $text) = @_;
                my $first = first_prompt($sessionID);
                my $role = role_of($text);
                my $followup = 0;
                unless ($role) {
                    $role = role_of($first) or return 0;
                    $followup = 1;
                }
                if ($role eq 'planner') {
                    planner_turn($id, $sessionID, $messageID, $first, $followup);
                } elsif ($role eq 'worker') {
                    worker_turn($id, $sessionID, $messageID, $first, $followup);
                } else {
                    reviewer_turn($id, $sessionID, $messageID, $first);
                }
                return 1;
            }

            # The prompts and what each one does are listed on `installChatAgentStub()`.
            sub run_turn {
                my ($id, $params) = @_;
                my $sessionID = $params->{sessionId};
                my $text = prompt_text($params);
                my $messageID = 'msg_turn' . ++$nextMessageID;
                remember($sessionID, 'user', $text);
                return if role_turn($id, $sessionID, $messageID, $text);

                if ($text =~ /crash/) {
                    message_chunk($sessionID, 'agent_message_chunk', $messageID, 'About to crash.');
                    exit 3;
                } elsif ($text =~ /permission/) {
                    permission_turn($id, $sessionID, $messageID);
                } elsif ($text =~ /tool/) {
                    my $call = 'call_read_' . $nextMessageID;
                    update($sessionID, {
                        sessionUpdate => 'tool_call', toolCallId => $call, title => 'Read README.md', kind => 'read',
                        status => 'pending', locations => [{ path => "$cwd/README.md" }],
                    });
                    update($sessionID, {
                        sessionUpdate => 'tool_call_update', toolCallId => $call, status => 'completed',
                        content => [{ type => 'content', content => { type => 'text', text => "README contents\n" } }],
                    });
                    finish_turn($id, $sessionID, $messageID, 'end_turn', 'I read README.md.');
                } elsif ($text =~ /slow/) {
                    slow_turn($id, $sessionID, $messageID);
                } else {
                    finish_turn($id, $sessionID, $messageID, 'end_turn', 'Echo: ', $text);
                }
            }

            # Streams the reply in the chunks given, then ends the turn with `$stopReason`.
            sub finish_turn {
                my ($id, $sessionID, $messageID, $stopReason, @chunks) = @_;
                message_chunk($sessionID, 'agent_message_chunk', $messageID, $_) for @chunks;
                remember($sessionID, 'agent', join('', @chunks)) if @chunks;
                respond($id, { stopReason => $stopReason });
            }

            # One chunk, then nothing until the app cancels the turn or the test creates the trigger file.
            # A turn that is released ends with `$final` after "Finished.", when there is one.
            sub slow_turn {
                my ($id, $sessionID, $messageID, $final) = @_;
                message_chunk($sessionID, 'agent_message_chunk', $messageID, 'Working slowly.');
                while (1) {
                    if (-e $finishSlow) {
                        unlink($finishSlow);
                        my $rest = ' Finished.' . ($final // '');
                        message_chunk($sessionID, 'agent_message_chunk', $messageID, $rest);
                        remember($sessionID, 'agent', 'Working slowly.' . $rest);
                        respond($id, { stopReason => 'end_turn' });
                        return;
                    }
                    my $message = next_message(0.1) or next;
                    if (($message->{method} // '') eq 'session/cancel') {
                        remember($sessionID, 'agent', 'Working slowly.');
                        respond($id, { stopReason => 'cancelled' });
                        return;
                    }
                    handle($message);
                }
            }

            # An edit that needs the user's approval, with the option ids and names OpenCode sends.
            # Allowing it ends the turn with `$final`, or "Allowed: edited notes.txt." without one.
            sub permission_turn {
                my ($id, $sessionID, $messageID, $final) = @_;
                my $call = 'call_write_' . $nextMessageID;
                my $toolCall = {
                    toolCallId => $call, title => 'Edit notes.txt', kind => 'edit', status => 'pending',
                    locations => [{ path => "$cwd/notes.txt" }],
                    content => [{ type => 'diff', path => "$cwd/notes.txt", oldText => "first line\n", newText => "first line\nsecond line\n" }],
                };
                update($sessionID, { sessionUpdate => 'tool_call', %$toolCall });
                my $requestID = $nextRequestID++;
                send_message({
                    jsonrpc => '2.0', id => $requestID, method => 'session/request_permission',
                    params => {
                        sessionId => $sessionID,
                        toolCall => $toolCall,
                        options => [
                            { optionId => 'once', kind => 'allow_once', name => 'Allow once' },
                            { optionId => 'always', kind => 'allow_always', name => 'Always allow' },
                            { optionId => 'reject', kind => 'reject_once', name => 'Reject' },
                        ],
                    },
                });

                my $outcome;
                while (1) {
                    my $message = next_message();
                    if (!defined $message->{method} && defined $message->{id} && $message->{id} eq $requestID) {
                        $outcome = $message->{result}{outcome} // {};
                        last;
                    }
                    # After session/cancel the client still answers the request, with the cancelled
                    # outcome, so the loop keeps waiting for that.
                    handle($message) unless ($message->{method} // '') eq 'session/cancel';
                }
                my $answer = ($outcome->{outcome} // '') eq 'selected' ? $outcome->{optionId} : 'cancelled';
                log_event(method => 'permission-answer', sessionId => $sessionID, text => $answer);

                if ($answer eq 'once' || $answer eq 'always') {
                    update($sessionID, { sessionUpdate => 'tool_call_update', toolCallId => $call, status => 'completed' });
                    finish_turn($id, $sessionID, $messageID, 'end_turn', $final // 'Allowed: edited notes.txt.');
                } elsif ($answer eq 'reject') {
                    update($sessionID, {
                        sessionUpdate => 'tool_call_update', toolCallId => $call, status => 'failed',
                        content => [{ type => 'content', content => { type => 'text', text => 'The user declined this tool call' } }],
                    });
                    finish_turn($id, $sessionID, $messageID, 'cancelled');
                } else {
                    finish_turn($id, $sessionID, $messageID, 'cancelled');
                }
            }

            while (1) {
                handle(next_message());
            }

            """#
        let executable = bin.appending(path: "opencode")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return stub
    }
}

extension ArchipelUITestCase {
    /// Waits until the chat agent has been started `count` times and returns the newest launch.
    /// Terminal launches of the same stub do not count. Fails when it was started more often.
    @discardableResult
    func waitForChatLaunch(
        _ count: Int,
        of stub: ChatAgentStub,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> AgentLaunch {
        waitUntil("the chat agent was started \(count == 1 ? "once" : "\(count) times")", file: file, line: line) {
            try stub.chatLaunches().count >= count
        }
        let launches = try stub.chatLaunches()
        XCTAssertEqual(launches.count, count, "The chat agent was started more often than the test asked for.", file: file, line: line)
        return try XCTUnwrap(launches.last, file: file, line: line)
    }

    /// Waits until the agent has been sent `method`, for `sessionID` when one is given.
    func waitUntilChatAgentReceived(
        _ method: String,
        for sessionID: String? = nil,
        from stub: ChatAgentStub,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        waitUntil("the agent received \(method)\(sessionID.map { " for \($0)" } ?? "")", file: file, line: line) {
            try stub.received(method).contains { sessionID == nil || $0.sessionId == sessionID }
        }
    }
}
