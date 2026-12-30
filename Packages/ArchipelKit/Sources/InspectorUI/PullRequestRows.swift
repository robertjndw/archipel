import GitKit
import SwiftUI
import UISupport

extension CICheck {
    /// The rollup keeps one check per workflow, name and event, so the three tell rows apart.
    var rowID: String { "\(workflow ?? "")\u{1F}\(name)\u{1F}\(event ?? "")" }

    /// The workflow, with the event where the same check ran for several, as GitHub writes it.
    fileprivate var origin: String? {
        let parts = [workflow, event.map { "(\($0))" }].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    fileprivate var statusDescription: LocalizedStringKey {
        switch status {
        case .failed: "Failed"
        case .pending: startedAt == nil ? "Waiting" : "Running"
        case .passed: "Passed"
        case .skipped: "Skipped"
        }
    }
}

struct CheckRow: View {
    let check: CICheck
    /// Nil when the check can't be sent.
    let sendMenu: PullRequestSendMenu?
    let isSending: Bool
    let open: () -> Void
    let send: (PullRequestSendTarget) -> Void
    @State private var isHovered = false
    @State private var isMenuOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsActions: Bool { sendMenu != nil && (isHovered || isMenuOpen) }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 6) {
                    ZStack { status }
                        .frame(width: 16, height: 16)
                        // On the glyph alone: a check that goes from running to failed keeps its row.
                        .motion(Motion.status, value: Glyph(status: check.status, isStarted: check.startedAt != nil))
                    Text(check.name)
                        .foregroundStyle(check.status == .skipped ? .secondary : .primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if let origin = check.origin {
                        Text(verbatim: origin)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(check.detailsURL == nil)
            .help(check.detailsURL == nil ? Text(check.name) : Text("Open \(check.name) in the browser"))
            .accessibilityElement(children: .combine)
            ZStack(alignment: .trailing) {
                if showsActions, let sendMenu {
                    SendGlyph(title: "Send This Check to Agent", menu: sendMenu, isSending: isSending, isMenuOpen: $isMenuOpen, send: send)
                        .transition(.opacity)
                } else {
                    time
                        .transition(.opacity)
                }
            }
        }
        .padding(.trailing, 4)
        .onHover { hovering in withAnimation(reduceMotion ? nil : Motion.hover) { isHovered = hovering } }
    }

    @ViewBuilder
    private var status: some View {
        switch check.status {
        case .failed: symbol("xmark", .red)
        case .passed: symbol("checkmark", .green)
        case .skipped: symbol("minus", .secondary)
        case .pending:
            if check.startedAt == nil {
                symbol("clock", .secondary)
            } else {
                OrbitIndicator().controlSize(.small)
                    .motionTransition(.opacity, reduced: .crossfade)
            }
        }
    }

    /// What `status` draws depends on.
    private struct Glyph: Equatable {
        var status: CICheck.Status
        var isStarted: Bool
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .fontWeight(.semibold)
            .imageScale(.small)
            .foregroundStyle(color)
            .accessibilityLabel(check.statusDescription)
            // Drawn on like the symbol in the ring above, which changes with it.
            .motionTransition(.asymmetric(insertion: AnyTransition(.symbolEffect(.drawOn)), removal: .opacity), reduced: .crossfade)
    }

    private var time: some View {
        Group {
            if check.status == .pending, let started = check.startedAt {
                // The host's clock can be ahead of ours, which would make the timer count down.
                Text(min(started, .now), style: .timer)
            } else if let duration = check.durationText {
                Text(verbatim: duration)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}

/// One unresolved review thread. Clicking it opens the file at the commented line.
struct ThreadRow: View {
    let thread: ReviewThread
    /// Shows the checkmark until the row is removed.
    let isResolving: Bool
    /// Whether the replies show. Kept by the tab, whose list animates its rows' heights with it.
    @Binding var isExpanded: Bool
    let sendMenu: PullRequestSendMenu?
    let isSending: Bool
    let jump: () -> Void
    let resolve: () -> Void
    let send: (PullRequestSendTarget) -> Void
    @State private var isHovered = false
    @State private var isMenuOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsActions: Bool { isHovered || isMenuOpen || isResolving }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Button(action: jump) {
                    if let first = thread.comments.first {
                        CommentText(comment: first, lineLimit: isExpanded ? nil : 4, showsDate: !showsActions)
                    } else {
                        Text(verbatim: thread.shortLocation)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .buttonStyle(.plain)
                .help(Text("Show \(thread.location) in the editor"))
                if showsActions {
                    actions
                        .transition(.opacity)
                }
            }
            footer
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(thread.comments.dropFirst().enumerated()), id: \.offset) { _, reply in
                        CommentText(comment: reply, lineLimit: nil, showsDate: true)
                    }
                }
                .padding(.top, 5)
                .motionTransition(.disclosure, reduced: .fadeIn)
            }
        }
        .padding(.vertical, 5)
        .padding(.trailing, 4)
        .opacity(isResolving ? 0.5 : 1)
        .contentShape(.rect)
        .onHover { hovering in withAnimation(reduceMotion ? nil : Motion.hover) { isHovered = hovering } }
        .animation(reduceMotion ? nil : Motion.hover, value: isResolving)
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            if thread.isResolvable { Button("Resolve", action: resolve) }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if let sendMenu, !isResolving {
                SendGlyph(title: "Send This Comment to Agent", menu: sendMenu, isSending: isSending, isMenuOpen: $isMenuOpen, send: send)
            }
            if thread.isResolvable {
                Button("Resolve", systemImage: isResolving ? "checkmark.circle.fill" : "checkmark.circle", action: resolve)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(isResolving ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .symbolEffect(.bounce, value: reduceMotion ? false : isResolving)
                    .allowsHitTesting(!isResolving)
                    .help("Resolve")
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Text(verbatim: thread.shortLocation)
                .truncationMode(.middle)
                .help(thread.location)
            if thread.replyCount > 0 {
                Text(verbatim: "·")
                Button {
                    withAnimation(reduceMotion ? nil : Motion.disclosure) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text(thread.replyCount == 1 ? "1 reply" : "\(thread.replyCount) replies")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            // Mouse clicks skip the button's withAnimation.
                            .animation(reduceMotion ? nil : Motion.disclosure, value: isExpanded)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(isExpanded ? "Hide replies" : "Show replies")
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .foregroundStyle(.secondary)
    }
}

/// A file that conflicts with the base branch, drawn like a row of the Changes tab. Clicking it
/// opens the file. It has no send button: the files of one merge are resolved together.
struct ConflictRow: View {
    /// Relative to the repository's top.
    let path: String
    let open: () -> Void

    var body: some View {
        let name = (path as NSString).lastPathComponent
        let directory = (path as NSString).deletingLastPathComponent
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: FileIcon.symbol(for: name))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(verbatim: directory)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
        .help(Text("Show \(path) in the editor"))
        .accessibilityElement(children: .combine)
    }
}

private struct CommentText: View {
    let comment: ReviewThread.Comment
    let lineLimit: Int?
    /// False while the hover actions cover the date.
    let showsDate: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: comment.author)
                    .fontWeight(.semibold)
                Spacer(minLength: 4)
                if let date = comment.createdAt {
                    Text(date, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .opacity(showsDate ? 1 : 0)
                }
            }
            .lineLimit(1)
            CommentBody(markdown: comment.body, lineLimit: lineLimit)
        }
        .font(.callout)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// A view of its own, so hovering a comment, which hides its date, does not parse its text again.
private struct CommentBody: View {
    let markdown: String
    let lineLimit: Int?

    var body: some View {
        Text(Self.styled(markdown))
            .lineLimit(lineLimit)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Only inline Markdown is rendered. Blocks such as code fences don't fit in a few lines.
    private static func styled(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }
}
