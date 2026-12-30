import AgentKit
import ArchipelCore
import ChatUI
import EditorUI
import SwiftUI
import RemoteKit
import TerminalKit
import UISupport

/// The narrowest a pane gets when the divider next to it is dragged.
let minimumPaneWidth: CGFloat = 260

/// The content area of the selected worktree: its panes next to each other.
struct WorktreeContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slots = Slots()
    var addProject: () -> Void = {}
    var cloneRepository: () -> Void = {}

    var body: some View {
        content
            .overlay {
                let showsWelcome = showsWelcome
                // Over the content, so that it can fade out above the first project's panes. The
                // transitions bring their own animation: one around them would reach those panes.
                ZStack {
                    if showsWelcome {
                        Chrome.windowSurface
                            .ignoresSafeArea(.container, edges: .top)
                            .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(Motion.change)))
                        WelcomeScreen(onAddProject: addProject, onCloneRepository: cloneRepository)
                            .transition(.asymmetric(
                                insertion: .identity,
                                removal: (reduceMotion ? AnyTransition.opacity : .opacity.combined(with: .scale(scale: 0.98))).animation(Motion.change)
                            ))
                    }
                }
                .allowsHitTesting(showsWelcome)
            }
    }

    /// A class, because it is updated while the body runs.
    private final class Slots {
        var value = PaneSlots()
    }

    private var showsWelcome: Bool {
        window.shownWorktree == nil && window.worktreeOpenElsewhere == nil && model.workspace.islands.allSatisfy(\.projects.isEmpty)
    }

    @ViewBuilder
    private var content: some View {
        if let worktree = window.shownWorktree, window.isMountedElsewhere(worktree) {
            // A frame or two, until the window that showed the worktree has let go of its views.
            WorktreeTraceView(worktree: worktree)
        } else if let worktree = window.shownWorktree {
            let style = model.settings.paneStyle
            // Identified by slot instead of pane, so the tab rows survive a worktree switch. Rebuilding them is
            // slow, and SwiftUI leaks them (see `PaneTabBar`).
            let slots = slots.value.slots(for: worktree)
            Group {
                if #available(macOS 27.2, *) {
                    // The reader reports no minimum width to the columns around it. Told that two
                    // panes need more room than they have, those would leave the window on both
                    // sides. The panes share what there is instead.
                    GeometryReader { proxy in
                        let minimumWidth = min(minimumPaneWidth, (proxy.size.width / CGFloat(worktree.panes.count)).rounded(.down) - 1)
                        HSplitView {
                            ForEach(slots) { slot in
                                let pane = slot.pane
                                paneView(pane, in: worktree, style: style)
                                    .frame(minWidth: max(0, minimumWidth), maxWidth: .infinity, maxHeight: .infinity)
                                    .ignoresSafeArea(.container, edges: .top)
                                    .centersSplitDivider(
                                        enabled: pane.id == worktree.panes.first?.id,
                                        panes: worktree.panes.map(\.id),
                                        shares: worktree.paneWidthShares
                                    ) { model.setPaneWidthShares($0, in: worktree.id) }
                                    .hidesSplitDivider(style == .comfortable)
                            }
                        }
                    }
                } else {
                    PaneStack(slots: slots, showsHairline: style == .compact) { pane in
                        paneView(pane, in: worktree, style: style)
                            .ignoresSafeArea(.container, edges: .top)
                    } onResize: {
                        model.setPaneWidthShares($0, in: worktree.id)
                    }
                }
            }
            .background {
                Chrome.windowSurface
                    .ignoresSafeArea(.container, edges: .top)
            }
            .ignoresSafeArea(.container, edges: .top)
            .overlay {
                if window.isWorktreeArriving { WorktreeTraceView(worktree: worktree) }
            }
        } else if let worktree = window.worktreeOpenElsewhere {
            OpenElsewhereView(worktree: worktree)
        } else if showsWelcome {
            Color.clear
        } else {
            ContentUnavailableView(
                "Nothing Selected",
                systemImage: "sidebar.left",
                description: Text("Choose a worktree in the sidebar, or add a project to this island.")
            )
            // ContentUnavailableView only takes its ideal height, so without this the status bar
            // ends up halfway up the window.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(FadesInOnArrival())
        }
    }
}

/// Fades in an empty page such as No Tabs. Not a transition: with a new worktree the whole pane is new,
/// and a transition inside it would not play.
private struct FadesInOnArrival: ViewModifier {
    @State private var hasArrived = false

    func body(content: Content) -> some View {
        content
            .opacity(hasArrived ? 1 : 0)
            .onAppear { withAnimation(Motion.crossfade) { hasArrived = true } }
    }
}

extension AnyTransition {
    /// For a placeholder over content that is still loading: appears at once and fades out. Has its own
    /// animation, so the content below is not animated.
    static var handOver: AnyTransition { .asymmetric(insertion: .identity, removal: .crossfade) }
}

/// Gives its one subview `width` instead of the full width; see `WindowModel.holdPanes`.
private struct HeldWidth: Layout {
    let width: CGFloat?
    /// For a chat, whose column sits in the middle of its pane and stays there. Text of a terminal or
    /// a file starts at the leading edge.
    let isCentered: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = min(width ?? bounds.width, bounds.width)
        let x = isCentered ? bounds.minX + ((bounds.width - width) / 2).rounded() : bounds.minX
        subviews.first?.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

extension WorktreeContentView {
    /// Before macOS 27.2 the inspector is a plain pane next to the content, which no safe area
    /// tells the cards about.
    private var hasPlainInspector: Bool {
        if #available(macOS 27.2, *) { false } else { window.showsInspector }
    }

    private func paneView(_ pane: Pane, in worktree: Worktree, style: AppSettings.PaneStyle) -> some View {
        PaneView(
            worktree: worktree,
            pane: pane,
            isFocused: pane.id == worktree.focusedPane?.id,
            isLeading: pane.id == worktree.panes.first?.id
        )
        .modifier(PaneCard(
            style: style,
            isFirst: pane.id == worktree.panes.first?.id,
            isLast: pane.id == worktree.panes.last?.id,
            hasPlainInspector: hasPlainInspector
        ))
    }
}

/// The comfortable pane style: each pane a rounded card on the window surface. No border: the card
/// is the color of its content, and the gap is all that separates two of them.
///
/// The gaps come from padding inside each pane rather than from the split itself, so the same
/// modifier works in `HSplitView` and in `PaneStack`, and the split divider keeps its place (and
/// its drag) in the middle of the gap, with its hairline hidden. Neighbours each give half the gap,
/// which keeps the divider centered for the snap.
///
/// Next to the sidebar or the inspector the outer card gives up its gap: those columns sit on the
/// same surface and keep their own content inset, which already makes about the room two cards
/// leave between them. Only against the window edge does the card need the gap itself.
///
/// Whether a column is there is read from the pane's place in the window, not from the column's
/// state: where the pane starts for the sidebar, and how much of the trailing edge the system
/// inspector covers. The state flips once while AppKit slides the column over many frames, so a gap
/// that followed it would open or close in one step, a jerk against the direction of the slide.
/// Following the edge, the gap opens over the last points of the way, in step with it.
struct PaneCard: ViewModifier {
    let style: AppSettings.PaneStyle
    let isFirst: Bool
    let isLast: Bool
    let hasPlainInspector: Bool
    @Environment(\.windowCornerRadius) private var windowRadius

    // One modifier chain for both styles rather than a branch: a branch would give the pane a new
    // identity on every switch and remount the terminals inside it.
    func body(content: Content) -> some View {
        let gap = Chrome.paneGap(for: style)
        // Not ConcentricRectangle: that would round only the corners next to the window's, and
        // from a fallback radius rather than the window's real one.
        let shape = PaneShape(windowRadius: windowRadius, gap: gap)
        // The reader is here for its place in the window only. It is given the pane's whole slot,
        // so what it reports does not depend on the padding worked out from it.
        GeometryReader { proxy in
            let slotEdge = max(0, proxy.frame(in: .global).minX)
            let leading = isFirst ? max(0, gap - slotEdge) : gap / 2
            let covered = hasPlainInspector ? gap : proxy.safeAreaInsets.trailing
            let trailing = isLast ? max(0, gap - covered) : gap / 2
            content
                .environment(\.paneLeadingEdge, isFirst ? min(slotEdge + leading, PaneLeadingEdge.far) : PaneLeadingEdge.far)
                .clipShape(shape)
                .overlay {
                    // No `if` for the compact style, for the identity reason above. Both shapes are
                    // empty there.
                    ZStack {
                        // A clipped terminal comes out about a third of a pixel fatter in the
                        // corner than the shape it was clipped to, which shows on 1x displays. With
                        // the surface painted over the slivers, the edge you see is a drawn one.
                        PaneShape(windowRadius: windowRadius, gap: gap, part: .surround)
                            .fill(Chrome.windowSurface)
                        PaneShape(windowRadius: windowRadius, gap: gap, part: .edge)
                            .fill(.white.opacity(Chrome.paneEdgeOpacity))
                    }
                    .allowsHitTesting(false)
                }
                .padding(EdgeInsets(
                    top: gap,
                    leading: leading,
                    bottom: gap,
                    trailing: trailing
                ))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// Where a pane's card starts, in points from the window's leading edge, for what has to keep
/// clear of the window buttons. Capped at `far`: past that nothing depends on it, and a value that
/// kept changing would evaluate its readers on every frame of a sidebar slide.
enum PaneLeadingEdge {
    static let far: CGFloat = 200
}

extension EnvironmentValues {
    @Entry var paneLeadingEdge: CGFloat = PaneLeadingEdge.far
}

/// Stands in for `HSplitView` before macOS 27.2. On 27.0.1 an `HSplitView` in the detail column
/// asks for more room than the window has once a second pane is open, and the sidebar ends up
/// partly outside the window. 27.2.1 lays it out fine in a reader; 27.1 was never tried, so it
/// gets this too.
///
/// The GeometryReader is what prevents it: the panes inside report no minimum width to the
/// columns around them.
private struct PaneStack<Content: View>: View {
    let slots: [PaneSlots.Slot]
    /// Off in the comfortable style, where the gap between the cards already parts them.
    let showsHairline: Bool
    @ViewBuilder let content: (Pane) -> Content
    /// Called with every pane's share of the width once a divider has been let go.
    let onResize: ([Double]) -> Void

    /// The shares of the two panes at the divider being dragged. Empty otherwise: the workspace
    /// keeps the widths, so they come back with the worktree and after a relaunch.
    @State private var weights: [Pane.ID: CGFloat] = [:]
    /// The widths of the two panes next to the divider being dragged, as they were when the drag began.
    @State private var dragOrigin: (leading: CGFloat, trailing: CGFloat)?
    /// A drag that is cancelled (an app switch, a sheet) never reaches `onEnded`. This resets on
    /// its own either way, so the drag is wrapped up from here too.
    @GestureState private var isDragging = false

    private var panes: [Pane] { slots.map(\.pane) }

    private static var dividerWidth: CGFloat { 1 }
    /// How far to either side of the hairline a drag may start.
    private static var grabMargin: CGFloat { 4 }

    var body: some View {
        GeometryReader { proxy in
            let widths = widths(fitting: proxy.size.width)
            HStack(spacing: 0) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    content(slot.pane)
                        .frame(width: widths[index])
                        .frame(maxHeight: .infinity)
                    if index < panes.count - 1 {
                        divider(after: index, widths: widths)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
        .onChange(of: isDragging) { _, dragging in
            if !dragging { finishDrag() }
        }
    }

    /// Keeps the widths the divider was left at. Runs from both `onEnded` and the reset of
    /// `isDragging`, in whichever order they come, so only the first one commits: the second
    /// would otherwise store the shares the panes had before the drag.
    private func finishDrag() {
        dragOrigin = nil
        guard !weights.isEmpty else { return }
        onResize(panes.map { Double(weight(of: $0)) })
        weights = [:]
    }

    private func weight(of pane: Pane) -> CGFloat {
        // A worktree's panes either all have a stored share or none has, so the fallback is in
        // the same unit as the shares next to it.
        weights[pane.id] ?? CGFloat(pane.widthShare ?? 1 / Double(max(panes.count, 1)))
    }

    private func widths(fitting total: CGFloat) -> [CGFloat] {
        let available = max(0, total - Self.dividerWidth * CGFloat(panes.count - 1))
        let sum = panes.reduce(0) { $0 + weight(of: $1) }
        guard sum > 0 else { return panes.map { _ in 0 } }
        return panes.map { available * weight(of: $0) / sum }
    }

    private func divider(after index: Int, widths: [CGFloat]) -> some View {
        Divider()
            .opacity(showsHairline ? 1 : 0)
            .overlay {
                Color.clear
                    .frame(width: Self.dividerWidth + 2 * Self.grabMargin)
                    .contentShape(.rect)
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .updating($isDragging) { _, dragging, _ in dragging = true }
                            .onChanged { drag in
                                let origin = dragOrigin ?? (widths[index], widths[index + 1])
                                dragOrigin = origin
                                resize(index, origin: origin, by: drag.translation.width)
                            }
                            .onEnded { _ in finishDrag() }
                    )
            }
            // Above the pane that follows, which would otherwise take the clicks on its side of the hairline.
            .zIndex(1)
    }

    /// Moves width between the two panes at the divider. Their combined share stays what it was, so
    /// the other panes keep their widths.
    private func resize(_ index: Int, origin: (leading: CGFloat, trailing: CGFloat), by offset: CGFloat) {
        let pair = origin.leading + origin.trailing
        guard pair > 0 else { return }
        // Two panes squeezed under twice the minimum can only share what there is.
        let minimum = min(minimumPaneWidth, pair / 2)
        let leading = min(max(origin.leading + offset, minimum), pair - minimum)
        let share = weight(of: panes[index]) + weight(of: panes[index + 1])
        weights[panes[index].id] = share * leading / pair
        weights[panes[index + 1].id] = share * (pair - leading) / pair
    }
}

private struct PaneView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let worktree: Worktree
    let pane: Pane
    let isFocused: Bool
    /// The first pane, which is the one that can end up under the window buttons.
    let isLeading: Bool

    /// A single pane has nothing to stand out from.
    private var isDimmed: Bool { !isFocused && worktree.panes.count > 1 }

    /// The tab row and the card take the color of what the pane shows, so they read as one surface.
    private var surface: PaneSurface {
        PaneSurface(showsTerminal: shownInterface == .terminal, colors: model.terminalColors)
    }

    private var shownInterface: SessionInterface? {
        guard case .session(let id) = pane.selectedTab?.content else { return nil }
        // A chat's sign-in shows a terminal in its place.
        if model.signIn(of: id) != nil { return .terminal }
        // A session that cannot be found is drawn as what sessions are by default, a terminal.
        return worktree.sessions.first { $0.id == id }?.effectiveInterface ?? .terminal
    }

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(LayoutDefaults.editorZoom) private var editorZoom = Double(ChatZoom.actualSize)

    var body: some View {
        let surface = surface
        VStack(spacing: 0) {
            PaneTabBar(
                worktree: worktree,
                pane: pane,
                isFocused: isFocused,
                isLeading: isLeading,
                background: surface.color
            )
            HeldWidth(width: window.heldPaneWidths[pane.id], isCentered: shownInterface == .acp) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // PaneView is reused across worktrees, but its content has to start fresh.
                    .id(pane.id)
            }
        }
        .background(surface.color)
        .overlay {
            // So the eye finds the pane that takes the keys. It must never take a click: the click
            // is what focuses the pane, and the terminal under it needs it too.
            surface.veil
                .opacity(isDimmed ? surface.veilOpacity : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .animation(reduceMotion ? nil : Motion.hover, value: isDimmed)
                .id(pane.id)
        }
        // Above the veil, or the highlight would be paler over a pane without the focus.
        .overlay {
            PaneDropLayer(worktree: worktree, pane: pane)
                .padding(.top, PaneTabBar.height)
                .id(pane.id)
        }
        // A dark terminal in a light window needs light text and dark glass in its tab row, and
        // the other way round. Always set, so a change of tab never changes the view's identity.
        .environment(\.colorScheme, surface.colorScheme ?? colorScheme)
        // No fade when a session switches between terminal and chat. The terminal is a Metal view
        // and ignores opacity, so the content always cuts. A fading tab row then showed the wrong
        // surface color for the length of the fade, or longer while the main thread was busy
        // mounting a long chat.
        // Has the pane's identity, because PaneView is reused: the next worktree's pane often has the same
        // frame, and onGeometryChange would never report it.
        .background {
            Color.clear
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    window.paneFrames[pane.id] = frame
                }
                .onAppear { window.mountedPanes.insert(pane.id) }
                .onDisappear {
                    window.paneFrames[pane.id] = nil
                    window.mountedPanes.remove(pane.id)
                }
                .id(pane.id)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch pane.selectedTab?.content {
        case .session(let id):
            if let tab = pane.selectedTab { SessionContent(sessionID: id, tabID: tab.id, isFocused: isFocused) }
        case .file(let url):
            FileEditor(url: url, store: model.documents, root: worktree.path) { link in
                let show = { (file: URL) in
                    // A folder would open as a tab that can only say it is a folder.
                    if model.isDirectory(file) { model.revealInFinder(file) } else { model.openFile(file, in: worktree.id, window: window.id, preview: false) }
                }
                switch PreviewLinkPolicy.action(for: link, root: worktree.path) {
                case .file(let file):
                    show(file)
                case .fileOutsideRoot(let file):
                    // `/etc/hosts` or `../../other-repo/notes.md`: nothing the document's own
                    // repository holds, so it is not shown on the strength of a click alone.
                    ExternalLinkConfirmation.openFile(file) { show(file) }
                case .web(let url):
                    model.openWebLink(url, in: worktree.id, window: window.id)
                case .system(let url):
                    NSWorkspace.shared.open(url)
                case .confirm(let url):
                    ExternalLinkConfirmation.open(url, root: worktree.path)
                case .ignore:
                    break
                }
            }
            .environment(\.contentZoom, ChatZoom.clamped(editorZoom))
        case .diff(let path, let staged):
            if model.isGitAvailable {
                DiffViewer(
                    root: worktree.path,
                    path: path,
                    staged: staged,
                    comments: model.reviewComments,
                    targets: model.reviewTargets(in: worktree),
                    onSend: { model.sendReviewComments(in: worktree.id, to: $0) },
                    onOpenComment: { model.openReviewComment($0, in: worktree.id, window: window.id) },
                    onOpenFile: { model.openFile($0, in: worktree.id, window: window.id, preview: false) },
                    tab: pane.selectedTab?.id,
                    store: model.diffViewers
                )
                .environment(\.contentZoom, ChatZoom.clamped(editorZoom))
            } else {
                // The viewer runs git of its own as soon as it is on screen, and a diff tab can be
                // restored from the last launch. Without the developer tools every such call
                // brings up the system's install dialog.
                ContentUnavailableView {
                    Label("Git Is Not Installed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(AppModel.gitMissingMessage)
                }
            }
        case .web(let url):
            if let tab = pane.selectedTab { WebTabView(tabID: tab.id, url: url) }
        case .orchestrator(let runID):
            if let tab = pane.selectedTab { OrchestratorTabView(runID: runID, tabID: tab.id, worktree: worktree, isFocused: isFocused).id(runID) }
        case nil:
            ContentUnavailableView {
                Label("No Tabs", systemImage: "terminal")
            } description: {
                Text("Start an agent or a shell in \(worktree.displayName), or open a file from the inspector.")
            } actions: {
                // One view, stacked: the actions of an unavailable view are laid out in a row, where
                // the link would sit beside the buttons and squeeze their names.
                VStack(spacing: 14) {
                    GlassEffectContainer {
                        HStack(spacing: 8) {
                            ForEach(model.enabledAgents, id: \.id) { agent in
                                let canStart = model.canStartSession(with: agent, on: worktree.path.machineID)
                                let other = model.alternateInterface(for: agent, on: worktree.path.machineID)
                                Button(agent.displayName, symbol: agent.symbolName) {
                                    // ⌥-click opens the other interface, the way ⌥ flips where a link opens.
                                    let flips = NSEvent.modifierFlags.contains(.option)
                                    model.newSession(in: worktree.id, agent: agent, pane: pane.id, interface: flips ? other : nil)
                                }
                                .disabled(!canStart)
                                .help(canStart ? startHelp(alternate: other) : model.missingCommandHint(for: agent, on: worktree.path.machineID))
                            }
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    // An unavailable view offers its actions the width of its text column. Four
                    // agents do not fit in that, and their names would be cut short with room to spare.
                    .fixedSize(horizontal: true, vertical: false)
                    if model.canShowHistory(in: window) {
                        Button("Show History") { window.showHistory() }
                            .buttonStyle(.link)
                            .help("Earlier conversations in \(worktree.displayName) (⌘Y)")
                            .accessibilityIdentifier("noTabs.history")
                    }
                }
            }
            .modifier(FadesInOnArrival())
        }
    }

    /// Only agents that can run either way have an Option-click to mention.
    private func startHelp(alternate: SessionInterface?) -> String {
        alternate.map { String(localized: "Option-click to open in \($0.title)") } ?? ""
    }
}

/// The colors a pane draws its content on. The sidebar peek uses the same surface, so the peek
/// reads as a small copy of the pane and its zoom can grow into the pane without a change of color.
struct PaneSurface {
    var color: Color
    var foreground: Color
    /// Laid over a pane without focus at `veilOpacity`.
    var veil: Color
    var veilOpacity: Double
    /// Set when the surface is not in the window's own light or dark, like a dark terminal in a
    /// light window.
    var colorScheme: ColorScheme?

    /// A terminal takes the terminal's colors, and also dims the way Ghostty dims its own splits.
    /// Everything else, a chat included, is drawn on the text background and fades into it.
    init(showsTerminal: Bool, colors: TerminalColors?) {
        if showsTerminal, let colors {
            let background = colors.background
            color = Color(background)
            foreground = Color(colors.foreground)
            veil = Color(colors.unfocusedSplitFill)
            veilOpacity = 1 - colors.unfocusedSplitOpacity
            // Where black and white text have the same contrast.
            colorScheme = background.luminance < 0.18 ? .dark : .light
        } else {
            color = Color(nsColor: .textBackgroundColor)
            foreground = .primary
            veil = color
            veilOpacity = Chrome.unfocusedPaneDim
            colorScheme = nil
        }
    }
}

private extension Color {
    init(_ rgb: TerminalColors.RGB) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

private struct SessionContent: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowCornerRadius) private var windowRadius
    let sessionID: Session.ID
    let tabID: ArchipelCore.Tab.ID
    /// Whether this is the pane the model has the focus in.
    let isFocused: Bool

    var body: some View {
        let activity = model.activity(for: sessionID)
        // A chat shows its own end, with its own way to restart.
        let exitCode: Int32? = if case .exited(let code) = activity.status, model.terminal(of: sessionID) != nil { code } else { nil }
        let signIn = model.signIn(of: sessionID)
        // As `PaneDropHighlight`, which shows where a dragged tab would go in the same place.
        let dropOutline = TerminalDropOutline(
            tint: window.selectedIsland.map { NSColor($0.tint.color) },
            inset: PaneDropHighlight.inset,
            cornerRadius: PaneDropHighlight.cornerRadius(style: model.settings.paneStyle, windowRadius: windowRadius),
            lineWidth: PaneDropHighlight.lineWidth,
            fillOpacity: PaneDropHighlight.fillOpacity
        )
        Group {
            if let signIn {
                // In the chat's place, which stays as it was underneath and comes back when the
                // sign-in ends.
                TerminalView(session: signIn.terminal, focusOnMount: isFocused, dropOutline: dropOutline)
                    .id(signIn.terminal.id)
            } else if let terminal = model.terminal(of: sessionID) {
                // Every pane's terminal or chat mounts when a worktree comes on screen. Only the
                // focused pane's may take the keyboard, or the last one to mount would end up with
                // it while the tab commands act on the other.
                TerminalView(session: terminal, focusOnMount: isFocused, dropOutline: dropOutline)
                    // A new identity per session, so SwiftUI swaps the hosted
                    // terminal view instead of reusing one representable.
                    .id(sessionID)
                    .overlay {
                        if let remote = model.remote(of: sessionID) {
                            RemoteSessionLayer(sessionID: sessionID, state: remote)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        TerminalSearchBar(search: terminal.search)
                    }
                    // Return in the terminal is the bar's default action, as long as the terminal
                    // has the keyboard. A window-wide shortcut on the button would also fire for
                    // a live terminal in the next pane.
                    .onChange(of: terminal.id, initial: true) { [weak window] in
                        terminal.onReturnAfterExit = { window?.restartSession(sessionID) }
                    }
            } else if let chat = model.chat(of: sessionID) {
                ChatSessionContent(
                    chat: chat, sessionID: sessionID, tabID: tabID,
                    hasTerminalEngine: model.hasTerminalEngine,
                    agentSymbolName: model.workspace.session(id: sessionID)?.agent.adapter.symbolName ?? "sparkles",
                    history: model.chatHistory(forSession: sessionID),
                    isFocused: isFocused
                )
                .equatable()
                // Two chat tabs of a pane follow one another here, and neither's scroll place,
                // open rows or half-made choices are the other's.
                .id(ObjectIdentifier(chat))
                .overlay {
                    if let remote = model.remote(of: sessionID) {
                        RemoteSessionLayer(sessionID: sessionID, state: remote, chat: chat)
                    }
                }
            } else if let failure = model.launchFailure(of: sessionID) {
                ContentUnavailableView {
                    Label("Can't Start", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    if model.needsTerminal(sessionID), model.canSwitchInterface(sessionID) {
                        Button("Switch to Terminal") { window.requestInterfaceSwitch(.terminal, for: sessionID) }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            .accessibilityIdentifier("session.switchToTerminal")
                        Button("Machine Settings…") {
                            SettingsView.select(.features)
                            openSettings()
                        }
                        .buttonStyle(.glass)
                        .untinted()
                        .controlSize(.large)
                    } else {
                        Button("Try Again") { window.startAgain(sessionID) }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                        Button("Agent Settings…") {
                            SettingsView.select(.agents)
                            openSettings()
                        }
                        .buttonStyle(.glass)
                        .untinted()
                        .controlSize(.large)
                    }
                }
            } else if let remote = model.remote(of: sessionID) {
                RemoteSessionLayer(sessionID: sessionID, state: remote)
            } else {
                // Late, because a local terminal is usually there within a few frames.
                LateOrbitIndicator()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // One interface's content gives way to the other's as a whole.
        .id(model.workspace.session(id: sessionID)?.effectiveInterface)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The animation stays in here, so the bar fades in while the terminal above it takes
            // its new height at once instead of reflowing its lines on every frame.
            ZStack {
                if let signIn {
                    SignInTerminalBar(
                        agentName: model.chat(of: sessionID)?.agentName ?? String(localized: "the agent"),
                        exitCode: signIn.exitCode,
                        command: signIn.summary.caption
                    ) {
                        model.cancelSignIn(sessionID)
                    } retry: {
                        model.retrySignIn(sessionID)
                    }
                    .transition(reduceMotion ? .crossfade : .opacity)
                } else if let exitCode {
                    ExitedBar(code: exitCode) {
                        window.restartSession(sessionID)
                    } close: {
                        window.close(tab: tabID)
                    }
                    .transition(reduceMotion ? .crossfade : .opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.hover, value: exitCode)
            .animation(reduceMotion ? nil : Motion.hover, value: signIn?.terminal.id)
            .animation(reduceMotion ? nil : Motion.hover, value: signIn?.exitCode)
        }
    }
}

/// What lies over the terminal of a session on another machine: everything until it first shows
/// something, and after that only what is wrong.
private struct RemoteSessionLayer: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let sessionID: Session.ID
    let state: RemoteSessionState
    var chat: ChatSession?

    var body: some View {
        let background = model.terminalColors.map { Color($0.background) } ?? .black
        let isWaiting = isWaiting
        ZStack {
            if !isWaiting {
                RemoteSessionOverlay(obstacle: obstacle, machineName: name, background: chat == nil ? background : nil) {
                    connect(reportsFailure: true)
                } useHere: {
                    if chat == nil { model.reclaimRemoteSession(sessionID) }
                }
            }
            ZStack {
                if isWaiting {
                    // Says by itself how it went.
                    RemoteSessionPlaceholder(obstacle: obstacle, machineName: name) { connect(reportsFailure: false) }
                        .background(chat == nil ? AnyShapeStyle(background) : AnyShapeStyle(.background))
                        .transition(.handOver)
                }
            }
            .allowsHitTesting(isWaiting)
            // Two tabs follow one another in this layer. One that still waits must not fade out over
            // the other's session.
            .id(sessionID)
        }
    }

    /// Whether the session has nothing to show yet.
    private var isWaiting: Bool {
        if let chat { chat.phase.isStarting && obstacle != nil } else { state.stage == .connecting }
    }

    private var name: String { model.remoteMachines.machine(state.machine)?.name ?? String(localized: "The machine") }

    private var obstacle: RemoteSessionObstacle? {
        let obstacle = model.obstacle(on: state.machine)
        // There is no taking it back from here without the machine.
        guard state.stage == .takenOver, obstacle != .turnedOff, obstacle != .removed else { return obstacle }
        return .openElsewhere
    }

    private func connect(reportsFailure: Bool) {
        guard let machine = model.remoteMachines.machine(state.machine) else { return }
        window.connect(to: machine, reportsFailure: reportsFailure)
    }
}

/// Sits below the terminal rather than over it, so the last lines of output
/// stay readable.
private struct ExitedBar: View {
    let code: Int32
    let restart: () -> Void
    let close: () -> Void

    var body: some View {
        BottomActionBar(
            code == 0 ? String(localized: "This session has ended.") : String(localized: "This session exited with code \(code)."),
            systemImage: code == 0 ? "stop.circle" : "exclamationmark.triangle"
        ) {
            Button("Close", systemImage: "xmark", action: close)
                .buttonStyle(.glass)
                .untinted()
            Button("Restart", systemImage: "arrow.clockwise", action: restart)
                .buttonStyle(.glassProminent)
        }
    }
}

// The UI test build has no sample chats, see `AppModel.chatPreview`.
#if DEBUG && !UITESTS
// Previews have no terminal engine, so a session tab shows the spinner it shows while starting.

#Preview("Session Starting") {
    WorktreeContentView()
        .previewEnvironment(AppModel.preview())
        .frame(width: 900, height: 500)
}

#Preview("Chat") {
    WorktreeContentView()
        .previewEnvironment(AppModel.chatPreview())
        .frame(width: 900, height: 500)
}

#Preview("Chat, Dark") {
    WorktreeContentView()
        .previewEnvironment(AppModel.chatPreview(.awaitingPermission))
        .frame(width: 900, height: 500)
        .preferredColorScheme(.dark)
}

#Preview("Can't Start") {
    WorktreeContentView()
        .previewEnvironment(AppModel.launchFailurePreview())
        .frame(width: 900, height: 500)
}

#Preview("Split Panes") {
    WorktreeContentView()
        .previewEnvironment(PanePreviews.model(selecting: PanePreviews.split()))
        .frame(width: 1000, height: 500)
}

#Preview("Split Panes, Compact") {
    let model = PanePreviews.model(selecting: PanePreviews.split())
    model.settings.paneStyle = .compact
    return WorktreeContentView()
        .previewEnvironment(model)
        .frame(width: 1000, height: 500)
}

#Preview("No Tabs") {
    WorktreeContentView()
        .previewEnvironment(PanePreviews.model(selecting: PreviewFixtures.blogWorktree))
        .frame(width: 900, height: 500)
}

#Preview("Nothing Selected") {
    WorktreeContentView()
        .previewEnvironment(AppModel.emptyPreview())
        .frame(width: 700, height: 400)
}

#Preview("Exited Bar") {
    VStack(spacing: 0) {
        ExitedBar(code: 0) {} close: {}
        ExitedBar(code: 1) {} close: {}
        ExitedBar(code: 1) {} close: {}
            .environment(\.colorScheme, .dark)
    }
    .frame(width: 600)
}
#endif
