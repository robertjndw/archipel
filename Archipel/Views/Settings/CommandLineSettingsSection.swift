import ControlKit
import SwiftUI

/// The "Command Line" section of General: the switch for the control socket, the link for
/// terminals Archipel did not start, and the skill that tells agents about the command.
struct CommandLineSettingsSection: View {
    @Environment(AppModel.self) private var model

    /// Where `~/.local/bin` and the agents' skill folders are looked for. Previews pass a throwaway one.
    let home: URL
    /// Stands in for the app's stable link, which a preview model does not have.
    let targetOverride: URL?

    @State private var linkStatus: CommandLinkInstaller.Status = .notInstalled
    @State private var isOnPATH = true
    @State private var linkFailure: String?
    @State private var isWorkingOnLink = false
    @State private var skillLines: [SkillLine] = []
    @State private var isInstallingSkill = false

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, targetOverride: URL? = nil) {
        self.home = home
        self.targetOverride = targetOverride
    }

    private struct SkillLine: Identifiable {
        let id = UUID()
        let text: String
        let isProblem: Bool
    }

    private var installer: CommandLinkInstaller? {
        (targetOverride ?? model.commandLineLink).map { CommandLinkInstaller(home: home, target: $0) }
    }

    private var isEnabled: Bool { model.settings.commandLineToolEnabled }

    var body: some View {
        Section {
            Toggle(isOn: enabled) {
                Text("Allow the archipel command")
                Text("Lets terminals and agents create worktrees, start agents and open files in Archipel.")
            }
            .accessibilityIdentifier("settings.commandLine.enabled")

            LabeledContent {
                linkButton
            } label: {
                Text("Command in other terminals")
                linkSubtitle
            }
            .task(id: model.commandLineLink) { await refreshLink() }

            LabeledContent {
                Button("Install") { installSkill() }
                    .disabled(!isEnabled || isInstallingSkill)
                    .accessibilityIdentifier("settings.commandLine.installSkill")
            } label: {
                Text("Skill for agents")
                if skillLines.isEmpty {
                    Text("Tells Claude, Codex and OpenCode when and how to use the command.")
                } else {
                    ForEach(skillLines) { line in
                        Text(line.text).foregroundStyle(line.isProblem ? .red : .secondary)
                    }
                }
            }
        } header: {
            Text("Command Line")
        }
    }

    private var enabled: Binding<Bool> {
        Binding(
            get: { model.settings.commandLineToolEnabled },
            set: { model.setCommandLineTool(enabled: $0) }
        )
    }

    // MARK: Link

    @ViewBuilder private var linkButton: some View {
        if linkStatus == .installed {
            // Stays available with the switch off, so the link can still be taken out.
            Button("Remove") { changeLink { try $0.uninstall() } }
                .disabled(isWorkingOnLink)
                .accessibilityIdentifier("settings.commandLine.remove")
        } else {
            Button("Install") { changeLink { try $0.install() } }
                .disabled(!isEnabled || isWorkingOnLink || installer == nil || isOccupied)
                .accessibilityIdentifier("settings.commandLine.install")
        }
    }

    private var isOccupied: Bool {
        if case .occupied = linkStatus { return true }
        return false
    }

    @ViewBuilder private var linkSubtitle: some View {
        if let linkFailure {
            Text(linkFailure).foregroundStyle(.red)
        } else if installer == nil {
            Text("Archipel could not create its own link to the command, so it can't be installed.")
                .foregroundStyle(.red)
        } else {
            switch linkStatus {
            case .notInstalled:
                Text("Adds a link in ~/.local/bin, for terminals that Archipel didn't start.")
            case .installed:
                Text("Installed in ~/.local/bin.")
            case .otherBuild:
                Text("~/.local/bin/archipel points to another Archipel build. Install to use this one.")
            case .occupied(let reason):
                Text(reason).foregroundStyle(.red)
            }
            if !isOnPATH {
                Text("~/.local/bin is not on your PATH. Add it in your shell profile.")
            }
        }
    }

    private func refreshLink() async {
        guard let installer else { return }
        let path = await model.loginPATH.value
        let result = await Task.detached { (installer.status(), installer.isOnPATH(path)) }.value
        linkStatus = result.0
        isOnPATH = result.1
    }

    private func changeLink(_ change: @escaping @Sendable (CommandLinkInstaller) throws -> Void) {
        guard let installer else { return }
        isWorkingOnLink = true
        linkFailure = nil
        Task {
            let failure = await Task.detached { () -> String? in
                do {
                    try change(installer)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            linkFailure = failure
            await refreshLink()
            isWorkingOnLink = false
        }
    }

    // MARK: Skill

    private func installSkill() {
        isInstallingSkill = true
        let home = home
        Task {
            // The agents' folders follow variables such as CLAUDE_CONFIG_DIR that are set in the
            // login shell, not in the environment the app was started with.
            let environment = await LoginEnvironment.resolvedEnvironment()
            let report = await Task.detached { SkillInstaller.install(agents: nil, home: home, environment: environment) }.value
            skillLines = Self.lines(for: report)
            isInstallingSkill = false
        }
    }

    private static func lines(for report: SkillInstallReport) -> [SkillLine] {
        // The report's own wording names a flag of the command, which means nothing here.
        if report.problem != nil {
            return [SkillLine(text: String(localized: "Claude, Codex and OpenCode don't seem to be set up on this Mac."), isProblem: true)]
        }
        return report.results.map { result in
            let place = (result.path as NSString).abbreviatingWithTildeInPath
            let outcome: String = switch result.status {
            case .installed: String(localized: "installed")
            case .updated: String(localized: "updated")
            case .upToDate: String(localized: "already up to date")
            case .leftAlone, .failed: result.detail ?? String(localized: "not written")
            }
            return SkillLine(text: "\(place): \(outcome)", isProblem: result.isProblem)
        }
    }
}

#if DEBUG
/// A home folder for previews, so they never look at or write to the real one.
@MainActor private func previewHome(install: Bool) -> (home: URL, target: URL) {
    let home = FileManager.default.temporaryDirectory.appending(path: "archipel-preview-\(UUID().uuidString)", directoryHint: .isDirectory)
    let target = home.appending(path: "Library/Application Support/Archipel/bin/archipel")
    try? FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
    if install { try? CommandLinkInstaller(home: home, target: target).install() }
    return (home, target)
}

#Preview("Command line on") {
    let folder = previewHome(install: false)
    return Form { CommandLineSettingsSection(home: folder.home, targetOverride: folder.target) }
        .formStyle(.grouped)
        .environment(AppModel.preview())
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
}

#Preview("Command line off") {
    let model = AppModel.preview()
    model.settings.commandLineToolEnabled = false
    let folder = previewHome(install: false)
    return Form { CommandLineSettingsSection(home: folder.home, targetOverride: folder.target) }
        .formStyle(.grouped)
        .environment(model)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
}

#Preview("Command installed") {
    let folder = previewHome(install: true)
    return Form { CommandLineSettingsSection(home: folder.home, targetOverride: folder.target) }
        .formStyle(.grouped)
        .environment(AppModel.preview())
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
}
#endif
