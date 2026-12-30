import ACPKit
import ArchipelCore
import ChatUI
import Foundation
import TerminalKit

/// A chat's terminal-type sign-in: the agent's own command with the method's arguments, run in a
/// terminal shown in the chat's place. It is not a session: nothing about it is saved, and the tab
/// keeps its title and its chat underneath.
struct SignInRun {
    let terminal: TerminalSession
    let method: AuthMethod
    /// What the sign-in adds to the agent's launch, shown under the terminal.
    let summary: TerminalSignInSummary
    /// Set once the command exited with anything but 0. The terminal then stays, so its output
    /// can be read.
    var exitCode: Int32?
    /// Set when it runs on another machine.
    var remote: RemoteSignIn?
}

extension AppModel {
    /// Runs `method` in a terminal in place of the chat, which carries on once the command exits
    /// with 0. Only while the chat asks for a sign-in; a failed run is replaced.
    func startTerminalSignIn(_ method: AuthMethod, for id: Session.ID) {
        guard hasTerminalEngine, let chat = chats[id], Self.isAskingForSignIn(chat),
              signIns[id]?.exitCode != nil || signIns[id] == nil
        else { return }
        Task { [self] in
            let launch: ChatLaunch
            do {
                launch = try await chat.terminalSignInLaunch(for: method)
            } catch {
                guard chats[id] === chat else { return }
                chat.showHostNotice(String(localized: "Couldn't start the sign-in. \(error.localizedDescription)"))
                return
            }
            // Checked again: the tab may have closed, or a second click started a sign-in, while
            // the launch was resolved. Nothing is awaited from here on.
            guard chats[id] === chat, Self.isAskingForSignIn(chat), signIns[id]?.exitCode != nil || signIns[id] == nil,
                  let terminalApp, let worktree = workspace.worktree(containing: id)
            else { return }
            let terminal: TerminalSession
            var remote: RemoteSignIn?
            do {
                if let place = worktree.path.machineID {
                    guard let machine = remoteMachines.machine(place) else { return }
                    let started = try remoteSignIn(method, launch: launch, on: machine, for: id)
                    (terminal, remote) = (started.terminal, started.run)
                } else {
                    terminal = try terminalApp.makeSession(.init(
                        workingDirectory: worktree.path,
                        command: launch.shellCommandLine,
                        environment: launch.terminalEnvironment(),
                        // The output of a sign-in that failed is all the user has to go on.
                        waitAfterCommand: true
                    ))
                }
            } catch {
                chat.showHostNotice(String(localized: "Couldn't open a terminal to sign in. \(error.localizedDescription)"))
                return
            }
            endSignIn(of: id)
            chat.dismissNotice()
            signIns[id] = SignInRun(terminal: terminal, method: method, summary: TerminalSignInSummary(method: method), remote: remote)
            terminal.setOccluded(!sessionIDsOnScreen.contains(id))
            watchSignIn(terminal, of: chat, for: id)
        }
    }

    /// Closes the sign-in terminal and shows the chat's sign-in request again.
    func cancelSignIn(_ id: Session.ID) {
        endSignIn(of: id)
    }

    /// Runs the same method again after a sign-in that failed.
    func retrySignIn(_ id: Session.ID) {
        guard let run = signIns[id], run.exitCode != nil else { return }
        startTerminalSignIn(run.method, for: id)
    }

    /// Closes the sign-in terminal of `id`, if it has one, whatever state it is in.
    func endSignIn(of id: Session.ID) {
        processStates[id]?.cancel(.signIn)
        closeSignIn(of: id)
    }

    private func closeSignIn(of id: Session.ID) {
        guard let run = signIns.removeValue(forKey: id) else { return }
        run.remote.map(endRemoteSignIn)
        run.terminal.close()
    }

    private func watchSignIn(_ terminal: TerminalSession, of chat: ChatSession, for id: Session.ID) {
        processStates[id, default: SessionProcessState()].jobs[.signIn] = Task { [weak self] in
            for await event in terminal.events {
                guard let self, self.signIns[id]?.terminal === terminal else { return }
                switch event {
                case .childExited(let code):
                    guard code == 0 else {
                        self.signIns[id]?.exitCode = Int32(truncatingIfNeeded: code)
                        return
                    }
                    // Not through `endSignIn`, which would cancel this task and with it the retry.
                    self.processStates[id]?.jobs[.signIn] = nil
                    self.closeSignIn(of: id)
                    guard self.chats[id] === chat else { return }
                    await chat.retry(afterSignIn: true)
                    return
                case .openLink(let link, let alternate):
                    // Logins print the page to open.
                    self.openSessionLink(link, alternate: alternate, from: id)
                case .titleChanged, .workingDirectoryChanged, .notification, .bell, .progress, .closeRequested, .openRemotePath:
                    break
                }
            }
        }
    }

    private static func isAskingForSignIn(_ chat: ChatSession) -> Bool {
        guard case .failed(let failure) = chat.phase, case .signInRequired = failure.reason else { return false }
        return true
    }
}
