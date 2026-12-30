import ChatUI
import SwiftUI
import UISupport

/// The line that rises above the island switcher when something is archived, like Mail's Undo Send:
/// where it went, and the way back. It goes by itself after a few seconds.
struct ArchiveNoticeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let notice = model.archiveNotice {
                capsule(for: notice)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)).combined(with: .scale(scale: 0.96)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        .animation(reduceMotion ? Motion.crossfade : Motion.archive, value: model.archiveNotice)
    }

    private func capsule(for notice: ArchiveNotice) -> some View {
        HStack(spacing: 10) {
            Button { model.showArchive() } label: {
                HStack(spacing: 6) {
                    ArchiveBox(phase: notice.phase)
                        .foregroundStyle(.secondary)
                    // In a narrow sidebar the verb goes before the name does: the symbol says it too.
                    ViewThatFits(in: .horizontal) {
                        line(notice.text, of: notice)
                        line(notice.subject, of: notice)
                    }
                    // One line dissolves into the next. As one text whose words change, both are
                    // legible on top of each other halfway.
                    .id(notice.phase)
                    .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(notice.phase != .archived)
            .help("Show Archive")
            .accessibilityLabel(notice.text)
            .accessibilityIdentifier("sidebar.archiveNotice")
            if notice.phase == .archived {
                Button("Undo") { model.undoArchive(notice) }
                    .buttonStyle(.plain)
                    .fontWeight(.medium)
                    .foregroundStyle(.tint)
                    .fixedSize()
                    .help("Undo (⌘Z)")
                    .accessibilityIdentifier("sidebar.archiveNotice.undo")
                    .transition(.opacity)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: Chrome.controlHeight)
        .glassEffect(.regular, in: .capsule)
        .onHover { model.holdArchiveNotice($0) }
    }

    private func line(_ text: String, of notice: ArchiveNotice) -> some View {
        Text(verbatim: text)
            .lineLimit(1)
            .truncationMode(.middle)
            .shimmer(isActive: notice.phase != .archived, base: notice.phase == .archived ? .primary : .secondary)
    }
}

/// Bounces when something was archived. Counted, because an effect keyed on the phase would also play on
/// Undo.
private struct ArchiveBox: View {
    let phase: ArchiveNotice.Phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landings = 0

    var body: some View {
        Image(systemName: "archivebox")
            .symbolEffect(.bounce, options: .nonRepeating, value: landings)
            // An island is archived by the time its notice comes up.
            .onAppear { land() }
            .onChange(of: phase) { land() }
    }

    private func land() {
        if phase == .archived, !reduceMotion { landings += 1 }
    }
}

#if DEBUG
private func previewNotice(_ phase: ArchiveNotice.Phase, _ subject: String) -> some View {
    let model = AppModel.preview()
    model.archiveNotice = ArchiveNotice(phase: phase, target: .worktrees([PreviewFixtures.fixWorktreeID]), subject: subject)
    return ArchiveNoticeView()
        .environment(model)
        .frame(width: 240, height: 60)
}

#Preview("Phases") {
    VStack {
        previewNotice(.archiving, "fix/login-crash")
        previewNotice(.archived, "fix/login-crash")
        previewNotice(.archived, "fix/login-crash-on-cold-start-when-keychain-is-locked")
        previewNotice(.archived, "3 worktrees")
        previewNotice(.restoring, "fix/login-crash")
    }
    .padding()
}

#Preview("Dark") {
    previewNotice(.archived, "fix/login-crash")
        .padding()
        .preferredColorScheme(.dark)
}
#endif
