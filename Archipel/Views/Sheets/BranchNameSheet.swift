import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// Names a worktree's branch before it is published: Rename Branch… for any unpublished branch,
/// and Publish for one that still has the name the app made up. Not the shared rename alert, which
/// cannot say while typing that a name is taken or not valid.
struct BranchNameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let worktree: Worktree
    let purpose: BranchNameRequest.Purpose

    @State private var typed = ""
    @FocusState private var fieldFocused: Bool
    /// What the last check found for `resolvedName`. Nil while unchecked, so nothing is flagged on
    /// a name the user is still typing.
    @State private var problem: NameProblem?
    @State private var isWorking = false
    @State private var failure: String?
    /// A name a model wrote for the work in the worktree, offered in the footer. Never typed in by
    /// itself: the field stays what the user made it, so Return cannot accept a name unseen.
    @State private var suggestion: String?
    @State private var isSuggesting = false
    /// Presses of Suggest a Name.
    @State private var asks = 0
    /// Suggest a Name was pressed and nothing came back, which the sheet has to say.
    @State private var foundNoSuggestion = false
    /// Previews have no model to ask, so they set it up front.
    private var asksForSuggestion = true
    /// Off only for previews, which have no repository to ask.
    private var asksGit = true

    init(worktree: Worktree, purpose: BranchNameRequest.Purpose) {
        self.worktree = worktree
        self.purpose = purpose
        // A rename starts from the name it changes, like renaming a file. Publishing starts empty:
        // the generated name is only the prompt, so a Return out of habit cannot publish it.
        _typed = State(initialValue: purpose == .rename ? worktree.branch ?? "" : "")
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $typed, prompt: Text(currentBranch))
                    .focused($fieldFocused)
                    .disabled(isWorking)
                    .onChange(of: typed) {
                        failure = nil
                        problem = nil
                    }
                    .task(id: resolvedName) { if asksGit { await checkName() } }
                    .onAppear { fieldFocused = true }
                    .accessibilityIdentifier("branchName.field")
            } footer: {
                footer
            }
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: suggestion)
        .animation(reduceMotion ? nil : Motion.disclosure, value: isSuggesting)
        .animation(reduceMotion ? nil : Motion.disclosure, value: foundNoSuggestion)
        .formStyle(.grouped)
        .scrollDisabled(true)
        .sheetTitle(purpose == .publish ? "Publish Branch" : "Rename Branch")
        .frame(width: SheetLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .untinted()
                    .disabled(isWorking)
                    .accessibilityIdentifier("branchName.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(purpose == .publish ? "Publish" : "Rename") { Task { await confirm() } }
                    .disabled(!canConfirm)
                    .accessibilityIdentifier("branchName.confirm")
            }
            if isWorking {
                ToolbarItem(placement: .status) { OrbitIndicator().controlSize(.small) }
            }
        }
        .sheetButtons()
        .interactiveDismissDisabled(isWorking)
        // Closing the sheet cancels it.
        .task(id: asks) {
            guard asksForSuggestion, canSuggest, asks > 0 || model.suggestsBranchNamesUnasked else { return }
            await suggest()
            if !Task.isCancelled { foundNoSuggestion = asks > 0 && suggestion == nil }
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let message = failure ?? problem?.message {
                SheetFailureLabel(message)
            } else if let resolvedName, resolvedName != typed.trimmingCharacters(in: .whitespacesAndNewlines) {
                // The prefix setting and the dash for spaces would otherwise come as a surprise on the remote.
                Text("The branch will be called \(resolvedName).")
            } else if purpose == .publish {
                Text("Name the branch before it goes to the remote.")
            } else {
                Text("The branch hasn't been published, so only the name here changes.")
            }
            if purpose == .publish || offeredSuggestion != nil || isSuggesting || offersToSuggest || foundNoSuggestion {
                Spacer(minLength: 0)
            }
            if offersToSuggest {
                Button("Suggest a Name") { asks += 1 }
                    .buttonStyle(.link)
                    .disabled(isWorking)
                    .lineLimit(1)
                    .help("Sends the worktree's changes to the agent model chosen in Settings")
                    .motionTransition(.opacity, reduced: .fadeIn)
                    .accessibilityIdentifier("branchName.suggest")
            } else if foundNoSuggestion {
                Text("No suggestion")
                    .lineLimit(1)
                    .motionTransition(.opacity, reduced: .fadeIn)
            }
            if isSuggesting {
                OrbitIndicator()
                    .controlSize(.small)
                    // It has no text to line up by, and would hang below the line and make it taller.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .help("Writing a name for the branch")
                    .accessibilityLabel("Writing a name for the branch")
                    .motionTransition(.opacity, reduced: .fadeIn)
            }
            if let name = offeredSuggestion, let suggestion {
                Button("Use \(name)") { typed = suggestion }
                    .buttonStyle(.link)
                    .disabled(isWorking)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .motionTransition(.opacity, reduced: .fadeIn)
                    .accessibilityIdentifier("branchName.useSuggestion")
            }
            if purpose == .publish {
                // Its own button, with no key, so keeping the generated name is always a choice.
                Button("Use \(currentBranch)") { Task { await keepGeneratedName() } }
                    .buttonStyle(.link)
                    .disabled(isWorking)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("branchName.keepGenerated")
            }
        }
    }

    // MARK: Suggesting

    /// Only for a branch that still has the name the app made up.
    private var canSuggest: Bool {
        worktree.isOnPlaceholderBranch && model.suggester(for: .branchNames) != nil
    }

    /// An agent's model is sent the worktree's changes, so that waits until the user presses the button.
    private var offersToSuggest: Bool {
        canSuggest && !model.suggestsBranchNamesUnasked && !isSuggesting && suggestion == nil && !foundNoSuggestion
    }

    private func suggest() async {
        isSuggesting = true
        defer { isSuggesting = false }
        guard let written = await model.suggestBranchName(for: worktree.id) else { return }
        suggestion = await freeName(for: written)
    }

    // MARK: State

    /// The branch the suggestion would make, unless that is the name the worktree has or the field
    /// already leads to it.
    private var offeredSuggestion: String? {
        guard let suggestion, let name = model.newBranchName(fromTyped: suggestion),
              name != currentBranch, name != resolvedName
        else { return nil }
        return name
    }

    /// What the worktree is on now, which a terminal can have changed since the sheet opened.
    private var currentBranch: String {
        model.workspace.worktree(id: worktree.id)?.branch ?? worktree.branch ?? ""
    }

    /// The branch the typed text would make, with the prefix setting applied as everywhere else.
    private var resolvedName: String? {
        model.newBranchName(fromTyped: typed)
    }

    private var canConfirm: Bool {
        guard !isWorking, let resolvedName, problem == nil else { return false }
        // Renaming to the same name has nothing to do. Publishing under it is the same as keeping it.
        return purpose == .publish || resolvedName != currentBranch
    }

    private enum NameProblem: Equatable {
        case invalid
        case taken(String)

        var message: String {
            switch self {
            case .invalid: String(localized: "Not a valid branch name.")
            case .taken(let name): String(localized: "A branch named \(name) already exists, here or on a remote.")
            }
        }
    }

    // MARK: Git

    private func checkName() async {
        guard let name = resolvedName, name != currentBranch,
              let project = model.project(ofWorktree: worktree.id)
        else {
            problem = nil
            return
        }
        // Debounced: one round of git calls per pause in typing, not per keystroke.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let isValid = await model.git.isValidBranchName(name, in: project.folderURL)
        guard !Task.isCancelled else { return }
        guard isValid else {
            problem = .invalid
            return
        }
        let taken = await otherBranchNames(in: project)
        guard !Task.isCancelled else { return }
        problem = GitClient.branchNameConflicts(name, with: taken) ? .taken(name) : nil
    }

    /// A list that cannot be read leaves the check to git, which refuses a taken name anyway.
    private func otherBranchNames(in project: Project) async -> Set<String> {
        var taken = (try? await model.takenBranchNames(in: project)) ?? []
        taken.remove(currentBranch)
        return taken
    }

    /// The suggestion with a number after it when its branch exists already, as after two worktrees
    /// on the same problem.
    private func freeName(for written: String) async -> String? {
        guard let project = model.project(ofWorktree: worktree.id) else { return nil }
        return GitClient.freeBranchName(written, existing: await otherBranchNames(in: project)) { model.newBranchName(fromTyped: $0) }
    }

    private func confirm() async {
        guard canConfirm, let name = resolvedName else { return }
        if name == currentBranch {
            await keepGeneratedName()
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            try await model.renameBranch(of: worktree.id, to: name)
        } catch {
            failure = error.localizedDescription
            return
        }
        if purpose == .publish { model.publishBranch(of: worktree.id) }
        dismiss()
    }

    private func keepGeneratedName() async {
        guard !isWorking else { return }
        model.keepGeneratedBranchName(of: worktree.id)
        model.publishBranch(of: worktree.id)
        dismiss()
    }
}

#if DEBUG
extension BranchNameSheet {
    fileprivate init(previewing worktree: Worktree, purpose: BranchNameRequest.Purpose, typed: String? = nil, suggestion: String? = nil, isSuggesting: Bool = false) {
        self.init(worktree: worktree, purpose: purpose)
        asksGit = false
        asksForSuggestion = false
        _suggestion = State(initialValue: suggestion)
        _isSuggesting = State(initialValue: isSuggesting)
        if let typed { _typed = State(initialValue: typed) }
    }
}

private let previewPlaceholder = Worktree(
    path: PreviewFixtures.root.appending(path: "quiet-harbor"),
    branch: "quiet-harbor",
    placeholderBranch: "quiet-harbor"
)

#Preview("Publish") {
    BranchNameSheet(previewing: previewPlaceholder, purpose: .publish)
        .environment(AppModel.preview())
}

#Preview("Publish, suggestion") {
    BranchNameSheet(previewing: previewPlaceholder, purpose: .publish, suggestion: "fix-login-crash")
        .environment(AppModel.preview())
}

#Preview("Publish, writing a suggestion") {
    BranchNameSheet(previewing: previewPlaceholder, purpose: .publish, isSuggesting: true)
        .environment(AppModel.preview())
}

#Preview("Publish, offering to suggest") {
    let model = AppModel.preview()
    model.settings.suggestionsEnabled = true
    model.settings.suggestionsProvider = .agentModel
    return BranchNameSheet(previewing: previewPlaceholder, purpose: .publish)
        .environment(model)
}

#Preview("Rename, suggestion") {
    BranchNameSheet(previewing: previewPlaceholder, purpose: .rename, suggestion: "fix-login-crash")
        .environment(AppModel.preview())
}

#Preview("Publish, typed") {
    BranchNameSheet(previewing: previewPlaceholder, purpose: .publish, typed: "fix login")
        .environment(AppModel.preview())
}

#Preview("Rename") {
    BranchNameSheet(previewing: PreviewFixtures.featureWorktree, purpose: .rename)
        .environment(AppModel.preview())
}
#endif
