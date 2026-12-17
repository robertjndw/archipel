import AppKit
import SwiftUI
import UISupport

extension PullRequestSendMenu {
    /// AppKit because a SwiftUI `Menu` can't animate its label and gets rebuilt while open
    /// whenever the inspector redraws.
    @MainActor
    fileprivate func popUp(from anchor: MenuAnchor, send: @escaping (PullRequestSendTarget) -> Void) {
        guard case .choose(let targets, let newSessionTitle) = self, let view = anchor.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for target in targets {
            menu.addItem(ActionMenuItem(target.title, symbol: target.symbolName, isEnabled: true) { send(.session(target.id)) })
        }
        if let newSessionTitle {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(newSessionTitle, symbol: "plus", isEnabled: true) { send(.newSession) })
        }
        // Same offset as `SyncMenu`.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 9 : -9), in: view)
    }
}

/// The tab's main button, styled and placed like Commit in the Changes tab. The plane flies off
/// once the text is in the agent's prompt.
struct PullRequestActionBar: View {
    let step: PullRequestNextStep
    let menu: PullRequestSendMenu
    let isSending: Bool
    let deliveries: Int
    let send: (PullRequestSendTarget) -> Void
    @State private var anchor = MenuAnchor()
    @State private var confirmation: Confirmation?
    /// Nil until something is delivered while the button is on screen.
    @State private var witnessedDelivery: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isChoice: Bool { if case .choose = menu { true } else { false } }

    private enum Confirmation { case takingOff, landed }

    private enum Face: Equatable {
        case offer(PullRequestNextStep), sending, delivered
    }

    private var face: Face {
        if confirmation != nil { return .delivered }
        return isSending ? .sending : .offer(step)
    }

    var body: some View {
        // Not `disabled` while sending: switching button styles recreates the label and cuts the
        // plane's animation short.
        Button(action: press) {
            HStack(spacing: 6) {
                if confirmation == .landed {
                    Image(systemName: "checkmark")
                        .transition(reduceMotion ? .opacity : AnyTransition(.symbolEffect(.drawOn)))
                } else {
                    SyncArrow(
                        systemName: "paperplane.fill", direction: .up, isBusy: isSending,
                        completion: SyncCompletion(count: deliveries, direction: .up)
                    )
                }
                switch face {
                case .offer(let step): Text(verbatim: step.title)
                case .sending: Text("Collecting Details…")
                case .delivered: Text("Added to Prompt")
                }
                if isChoice, case .offer = face {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .opacity(0.7)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .contentTransition(reduceMotion ? .interpolate : .numericText())
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: face)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: confirmation)
        // Opens on mouse down like a native pull-down. The button underneath handles the keyboard
        // and VoiceOver.
        .overlay {
            if isChoice { MenuTrigger(anchor: anchor, tooltip: step.help, isEnabled: !isSending, open: press) }
        }
        .allowsHitTesting(!isSending)
        .help(step.help)
        .accessibilityIdentifier("pullRequest.nextStep")
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .onChange(of: deliveries) {
            witnessedDelivery = deliveries
            confirmation = .takingOff
        }
        // Keyed on the count, so a second delivery restarts the wait.
        .task(id: witnessedDelivery) { await confirmDelivery() }
    }

    private func press() {
        guard !isSending else { return }
        switch menu {
        case .direct(let target): send(target)
        case .choose: menu.popUp(from: anchor, send: send)
        }
    }

    private func confirmDelivery() async {
        guard witnessedDelivery != nil else { return }
        try? await Task.sleep(for: SyncArrow.sendOffDuration)
        guard !Task.isCancelled else { return }
        confirmation = .landed
        try? await Task.sleep(for: .seconds(1.6))
        // If cancelled, the next delivery is already showing its own confirmation.
        guard !Task.isCancelled else { return }
        confirmation = nil
    }
}

/// The small send button in section headers and hovered rows. Opens a menu when there are several
/// agents.
struct SendGlyph: View {
    let title: LocalizedStringKey
    let menu: PullRequestSendMenu
    let isSending: Bool
    /// Keeps the button visible while its menu is open, since moving onto the menu ends the hover.
    var isMenuOpen: Binding<Bool> = .constant(false)
    let send: (PullRequestSendTarget) -> Void
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button(title, systemImage: "paperplane", action: press)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .background(MenuTrigger(anchor: anchor, tooltip: "", isEnabled: false, open: {}))
            .disabled(isSending)
            .help(title)
    }

    private func press() {
        switch menu {
        case .direct(let target): send(target)
        case .choose:
            isMenuOpen.wrappedValue = true
            // Blocks until the menu closes.
            menu.popUp(from: anchor, send: send)
            isMenuOpen.wrappedValue = false
        }
    }
}

/// The send choices for a context menu.
struct SendMenuItems: View {
    let menu: PullRequestSendMenu
    let isSending: Bool
    let send: (PullRequestSendTarget) -> Void

    var body: some View {
        switch menu {
        case .direct(let target):
            Button("Send to Agent", systemImage: "paperplane") { send(target) }
                .disabled(isSending)
        case .choose(let targets, let newSessionTitle):
            ForEach(targets) { target in
                Button { send(.session(target.id)) } label: {
                    Label { Text("Send to \(target.title)") } icon: { Self.icon(target.symbolName) }
                }
                .disabled(isSending)
            }
            if let newSessionTitle {
                Divider()
                Button("Send to \(newSessionTitle)", systemImage: "plus") { send(.newSession) }
                    .disabled(isSending)
            }
        }
    }

    /// Agent logos come from the app's asset catalog, not SF Symbols.
    private static func icon(_ name: String) -> Image {
        NSImage(symbolName: name, bundle: .main, variableValue: 0) == nil ? Image(systemName: name) : Image(name)
    }
}
