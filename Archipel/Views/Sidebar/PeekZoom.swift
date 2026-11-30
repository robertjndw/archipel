import AppKit
import ArchipelCore
import SwiftUI

/// A picture of the peek's content and where it sat on screen, taken as Return is pressed.
struct PeekSnapshot {
    let image: NSImage
    let screenFrame: CGRect
}

/// Sits behind the popover's content, so its bounds are the content's and it can photograph it.
struct PeekSnapshotSource: NSViewRepresentable {
    let peek: SidebarPeekModel
    let worktree: Worktree.ID

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        peek.setSnapshotSource(view, for: worktree)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        peek.setSnapshotSource(view, for: worktree)
    }
}

extension NSView {
    /// Draws whatever shares this view's frame in its window, the SwiftUI content in front of it
    /// included. The popover's own glass is drawn by the window server and does not come along,
    /// which is fine: the peek paints its own opaque surface.
    func peekSnapshot() -> PeekSnapshot? {
        guard let window, let content = window.contentView else { return nil }
        let rect = convert(bounds, to: content)
        guard rect.width > 1, rect.height > 1, let rep = content.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        content.cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        return PeekSnapshot(image: image, screenFrame: window.convertToScreen(convert(bounds, to: nil)))
    }
}

/// Where the zoom lands: a pane's frame in SwiftUI's global space of the main window, and its corner radius.
struct PeekZoomDestination: Equatable {
    var frame: CGRect
    var radius: CGFloat
}

/// Makes opening a peek look like the peek growing into the pane that now shows the session.
///
/// The popover is a window of its own and the terminal is a Metal surface, so neither can be
/// animated in place. Instead a picture of the peek goes into a borderless child window over the
/// main window, the selection changes under it, and the picture grows into the pane's frame and
/// fades once it is there. A child window rather than a subview of the content: SwiftUI inserts the
/// new terminal's view into its own hierarchy while this runs, and could put it above an overlay
/// that lived there.
///
/// The card is a layer animated by Core Animation. Selecting the session mounts a whole pane, which
/// blocks the main thread for many frames, and a SwiftUI animation froze for that long before it
/// moved.
///
/// Anything that would make the picture lie (a resize, a key, a click, a selection that never
/// lands) drops it at once; the real content is already underneath.
@MainActor
final class PeekZoom {
    private var overlay: NSWindow?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var steps: Task<Void, Never>?

    /// Corner radius of the system popover's content on macOS 27, where the zoom starts.
    static let popoverRadius: CGFloat = 16
    /// Close to the system's window and sheet springs. No bounce, or the card would overshoot the
    /// pane and its corners would show past the edges.
    fileprivate static let zoomDuration = 0.32

    /// - Parameters:
    ///   - popover: The window the picture was taken of. The card has to stay in front of it.
    ///   - predicted: Where the pane will be, if that is known before the selection changes. The
    ///     card then starts at once instead of waiting for the pane's layout.
    ///   - destination: Asked about every frame for a short while after `select` until it returns the
    ///     pane. It returns nil while the pane is still being laid out, or if the selection did not
    ///     land where the peek pointed.
    func run(
        from snapshot: PeekSnapshot,
        over window: NSWindow,
        above popover: NSWindow?,
        background: Color,
        predicted: PeekZoomDestination?,
        select: () -> Void,
        destination: @escaping () -> PeekZoomDestination?
    ) {
        cancel()
        guard let content = window.contentView else {
            select()
            return
        }
        // The popover can stick out past the window's top or side, so the overlay covers both.
        let bounds = window.frame.union(snapshot.screenFrame)
        let overlay = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.isReleasedWhenClosed = false
        overlay.collectionBehavior = [.transient, .ignoresCycle]
        overlay.animationBehavior = .none

        var surface = NSColor.textBackgroundColor.cgColor
        window.effectiveAppearance.performAsCurrentDrawingAppearance { surface = NSColor(background).cgColor }
        let card = PeekZoomCard(
            image: snapshot.image,
            frame: Self.local(snapshot.screenFrame, in: bounds),
            radius: Self.popoverRadius,
            background: surface,
            scale: window.backingScaleFactor
        )
        card.frame = NSRect(origin: .zero, size: bounds.size)
        overlay.contentView = card
        window.addChildWindow(overlay, ordered: .above)
        // Above the popover. The system closes it with its own animation, and ordering the popover
        // out does not stop that animation, so the card has to cover it.
        if let popover { overlay.level = NSWindow.Level(rawValue: popover.level.rawValue + 1) }
        self.overlay = overlay
        overlay.displayIfNeeded()

        // Typing or clicking means the user is already working in what is underneath.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            self?.cancel()
            return event
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let place = { (target: PeekZoomDestination) in
            PeekZoomDestination(
                frame: Self.local(Self.screenRect(ofGlobal: target.frame, in: content, of: window), in: bounds),
                radius: target.radius
            )
        }
        var leftAt: ContinuousClock.Instant?
        if let predicted, !reduceMotion {
            card.zoom(to: place(predicted))
            leftAt = .now
            // Flushed now. Otherwise the animation only starts at the end of this run loop turn,
            // after the selection below has mounted the pane.
            CATransaction.flush()
        }

        select()

        // The pane frames come from SwiftUI's layout, which runs after the selection has changed,
        // so the destination may take a frame or two to exist.
        steps = Task { [weak self, weak window] in
            var landed = false
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, window != nil else { return }
                if let target = destination() {
                    // Also after a predicted start: the pane may have ended up somewhere else.
                    if !reduceMotion, card.zoom(to: place(target)) { leftAt = .now }
                    landed = true
                    break
                }
            }
            if landed, let leftAt {
                try? await Task.sleep(until: leftAt + .seconds(Self.zoomDuration))
                guard !Task.isCancelled else { return }
            }
            // The pane is under the card by now, so fading the card out is the cross-fade. With
            // Reduce Motion there was no travel, and the peek just gives way to the pane behind it.
            let fade = reduceMotion && landed ? 0.2 : 0.15
            card.fadeOut(duration: fade)
            try? await Task.sleep(for: .seconds(fade))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    func cancel() {
        steps?.cancel()
        steps = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let overlay {
            overlay.parent?.removeChildWindow(overlay)
            overlay.orderOut(nil)
            overlay.contentView = nil
        }
        overlay = nil
    }

    /// A screen rect in the overlay's own top-left-origin space.
    private static func local(_ rect: CGRect, in overlay: CGRect) -> CGRect {
        CGRect(x: rect.minX - overlay.minX, y: overlay.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// SwiftUI's global space on macOS is the hosting view's, with a top-left origin.
    private static func screenRect(ofGlobal rect: CGRect, in content: NSView, of window: NSWindow) -> CGRect {
        let local = content.isFlipped ? rect : CGRect(
            x: rect.minX, y: content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        return window.convertToScreen(content.convert(local, to: nil))
    }
}

/// The moving card: the pane's color and shape, with the picture of the peek on top.
private final class PeekZoomCard: NSView {
    private let card = CALayer()
    private let picture = CALayer()
    /// Height over width. The picture keeps this ratio and scales with the card's width.
    private let aspect: CGFloat
    private var target: PeekZoomDestination

    init(image: NSImage, frame: CGRect, radius: CGFloat, background: CGColor, scale: CGFloat) {
        aspect = frame.width > 0 ? frame.height / frame.width : 1
        target = PeekZoomDestination(frame: frame, radius: radius)
        super.init(frame: .zero)
        wantsLayer = true
        card.backgroundColor = background
        card.masksToBounds = true
        card.cornerRadius = radius
        card.cornerCurve = Chrome.paneCornerStyle == .continuous ? .continuous : .circular
        card.frame = frame
        picture.contents = image.layerContents(forContentsScale: scale)
        picture.contentsGravity = .resize
        picture.frame = CGRect(origin: .zero, size: frame.size)
        card.addSublayer(picture)
        layer?.addSublayer(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// Animates the card to `destination` from wherever it is on screen. Returns false if it is
    /// already heading there.
    @discardableResult
    func zoom(to destination: PeekZoomDestination) -> Bool {
        let frame = destination.frame
        guard abs(frame.minX - target.frame.minX) > 1 || abs(frame.minY - target.frame.minY) > 1
            || abs(frame.width - target.frame.width) > 1 || abs(frame.height - target.frame.height) > 1
        else { return false }
        target = destination
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        move(card, to: frame)
        spring(card, "cornerRadius", to: destination.radius)
        card.cornerRadius = destination.radius
        move(picture, to: CGRect(x: 0, y: 0, width: frame.width, height: frame.width * aspect))
        // The picture is gone before it gets blurry, and by then the card already has the
        // pane's color and shape.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = picture.presentation()?.opacity ?? picture.opacity
        fade.toValue = 0
        fade.duration = 0.24
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        picture.add(fade, forKey: "opacity")
        picture.opacity = 0
        return true
    }

    func fadeOut(duration: Double) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = card.presentation()?.opacity ?? card.opacity
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        card.add(fade, forKey: "opacity")
        card.opacity = 0
    }

    private func move(_ layer: CALayer, to frame: CGRect) {
        let bounds = CGRect(origin: .zero, size: frame.size)
        let position = CGPoint(x: frame.midX, y: frame.midY)
        spring(layer, "bounds", to: bounds)
        spring(layer, "position", to: position)
        layer.bounds = bounds
        layer.position = position
    }

    /// Starts from the layer's position on screen, including a spring that is still running.
    private func spring(_ layer: CALayer, _ keyPath: String, to value: Any) {
        let animation = CASpringAnimation(perceptualDuration: PeekZoom.zoomDuration, bounce: 0)
        animation.keyPath = keyPath
        animation.fromValue = (layer.presentation() ?? layer).value(forKeyPath: keyPath)
        animation.toValue = value
        animation.duration = animation.settlingDuration
        layer.add(animation, forKey: keyPath)
    }
}
