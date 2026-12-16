import AppKit
import ArchipelCore
import SwiftUI

/// Animates a worktree moving to another window: a picture of its panes flies from the old window
/// to the new one.
///
/// It has to be a picture because a view can only be in one window, and the new window waits until
/// the old one has removed the panes. The picture also covers that wait. Like `PeekZoom`, it is a
/// layer in a borderless window, so mounting the panes does not stall it.
///
/// A click or a key cancels it. The panes are already mounted underneath by then.
@MainActor
final class WorktreeFlight {
    private var overlay: NSWindow?
    private var monitor: Any?
    private var closeObserver: NSObjectProtocol?
    private var steps: Task<Void, Never>?
    private weak var arriving: WindowModel?

    /// Longer than the peek's zoom, since it can cross the whole screen.
    fileprivate static let duration = 0.38
    /// After `duration` the spring is still about 1% short. Across a screen that is 10pt or more,
    /// and fading out then shows all text twice.
    private static let settling = duration * 1.55
    private static let fade = 0.18
    /// How long to wait for the panes to show up. A window that is just opening takes several
    /// hundred milliseconds.
    private static let mountTimeout = Duration.milliseconds(1500)

    /// Call it right after the selection changed. `source` is nil when the old window is not
    /// visible; the picture then fades in at its destination.
    func run(_ picture: WorktreePicture, from source: WindowModel?, to window: WindowModel) {
        cancel()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        window.isWorktreeArriving = true
        arriving = window

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.cancel()
            return event
        }

        // Start right away if we know where the panes will be. Mounting them keeps the main thread
        // busy.
        var card: FlightCard?
        var leftAt: ContinuousClock.Instant?
        if let target = Self.landing(in: window) {
            card = takeOff(picture, from: source, to: target, in: window)
            leftAt = .now
            CATransaction.flush()
        } else if let source, let screen = source.nsWindow?.screen {
            // The new window is still opening, so keep the card where the panes were until then.
            card = present(picture, at: picture.screenFrame, on: screen, in: source)
        }

        steps = Task { [weak self, weak window] in
            let deadline = ContinuousClock.now + Self.mountTimeout
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self, let window else { return }
                guard let worktree = window.openWorktree else { break }
                guard window.isFramePlaced, worktree.panes.allSatisfy({ window.mountedPanes.contains($0.id) }),
                      let target = Self.landing(in: window)
                else { continue }
                if let current = card, current.window?.screen === window.nsWindow?.screen {
                    if current.fly(to: target) { leftAt = .now }
                } else {
                    card = self.takeOff(picture, from: source, to: target, in: window)
                    leftAt = .now
                }
                break
            }
            if let leftAt { try? await Task.sleep(until: leftAt + .seconds(Self.settling)) }
            guard !Task.isCancelled, let self else { return }
            // Not visible yet, the card is still on top.
            window?.isWorktreeArriving = false
            // Two frames for the terminal to draw at its new size.
            try? await Task.sleep(for: .milliseconds(32))
            guard !Task.isCancelled else { return }
            card?.fadeOut(duration: Self.fade)
            try? await Task.sleep(for: .seconds(Self.fade))
            guard !Task.isCancelled else { return }
            self.cancel()
        }
    }

    func cancel() {
        steps?.cancel()
        steps = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        arriving?.isWorktreeArriving = false
        arriving = nil
        removeOverlay()
    }

    private func removeOverlay() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        overlay?.orderOut(nil)
        overlay?.contentView = nil
        overlay = nil
    }

    private func takeOff(_ picture: WorktreePicture, from source: WindowModel?, to target: FlightCard.Place, in window: WindowModel) -> FlightCard? {
        guard let screen = window.nsWindow?.screen else { return nil }
        // With a space per display a window is only drawn on one of them, so a card cannot cross
        // from one to the other.
        if let source, source.nsWindow?.screen === screen {
            let card = present(picture, at: picture.screenFrame, on: screen, in: source)
            card?.fly(to: target)
            return card
        }
        let start = target.frame.insetBy(dx: target.frame.width * 0.03, dy: target.frame.height * 0.03)
        let card = present(picture, at: start, on: screen, in: window)
        card?.fadeIn(duration: Self.fade)
        card?.fly(to: target)
        return card
    }

    /// Puts the card on screen at `frame`, looking like the panes of `window`.
    private func present(_ picture: WorktreePicture, at frame: CGRect, on screen: NSScreen, in window: WindowModel) -> FlightCard? {
        removeOverlay()
        guard let nsWindow = window.nsWindow else { return nil }
        let overlay = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.isReleasedWhenClosed = false
        overlay.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        overlay.animationBehavior = .none
        // Not a child window, because it has to be above both windows.
        overlay.level = .floating
        overlay.setAccessibilityElement(false)
        let card = FlightCard(
            picture: picture,
            at: FlightCard.Place(frame: frame, radius: Self.radius(in: window)),
            background: picture.edgeColor ?? nsWindow.backgroundColor.cgColor,
            scale: nsWindow.backingScaleFactor
        )
        card.frame = NSRect(origin: .zero, size: screen.frame.size)
        overlay.contentView = card
        overlay.setFrame(screen.frame, display: true)
        overlay.orderFrontRegardless()
        self.overlay = overlay
        if let landing = arriving?.nsWindow {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: landing, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
        }
        return card
    }

    /// Where the panes are, or will be: whatever the window shows until then has the same frame.
    private static func landing(in window: WindowModel) -> FlightCard.Place? {
        guard let nsWindow = window.nsWindow, window.isFramePlaced,
              let frame = window.openPanesFrame ?? window.contentCardFrame,
              let onScreen = WindowGeometry.screen(frame, in: nsWindow)
        else { return nil }
        return FlightCard.Place(frame: onScreen, radius: radius(in: window))
    }

    private static func radius(in window: WindowModel) -> CGFloat {
        let windowRadius = window.nsWindow?.cornerRadius ?? WindowMetrics().cornerRadius
        return Chrome.paneRadius(for: window.app.settings.paneStyle, windowRadius: windowRadius)
    }
}

/// The moving picture. It keeps its size and only the frame around it is resized, because text has
/// the same size in both windows.
private final class FlightCard: NSView {
    struct Place: Equatable {
        /// In screen coordinates.
        var frame: CGRect
        var radius: CGFloat
    }

    /// Only a shadow, since the card clips what it draws.
    private let lift = CALayer()
    private let card = CALayer()
    private let picture = CALayer()
    private var place: Place

    init(picture image: WorktreePicture, at place: Place, background: CGColor, scale: CGFloat) {
        self.place = place
        super.init(frame: .zero)
        wantsLayer = true
        lift.shadowColor = .black
        lift.shadowOpacity = 0
        lift.shadowRadius = 28
        lift.shadowOffset = CGSize(width: 0, height: 14)
        card.backgroundColor = background
        card.masksToBounds = true
        card.cornerCurve = Chrome.paneCornerStyle == .continuous ? .continuous : .circular
        card.cornerRadius = place.radius
        picture.contents = image.image
        picture.contentsScale = scale
        picture.contentsGravity = .resize
        picture.frame = CGRect(origin: .zero, size: image.screenFrame.size)
        card.addSublayer(picture)
        layer?.addSublayer(lift)
        layer?.addSublayer(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = local(place.frame)
        card.frame = frame
        lift.frame = frame
        lift.shadowPath = Self.outline(frame.size, radius: place.radius)
        CATransaction.commit()
    }

    /// Returns false if the card is already heading there.
    @discardableResult
    func fly(to destination: Place) -> Bool {
        guard abs(destination.frame.minX - place.frame.minX) > 1 || abs(destination.frame.minY - place.frame.minY) > 1
            || abs(destination.frame.width - place.frame.width) > 1 || abs(destination.frame.height - place.frame.height) > 1
        else { return false }
        place = destination
        let frame = local(destination.frame)
        let bounds = CGRect(origin: .zero, size: frame.size)
        let position = CGPoint(x: frame.midX, y: frame.midY)
        let outline = Self.outline(frame.size, radius: destination.radius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for layer in [card, lift] {
            spring(layer, "bounds", to: bounds)
            spring(layer, "position", to: position)
            layer.bounds = bounds
            layer.position = position
        }
        spring(card, "cornerRadius", to: destination.radius)
        card.cornerRadius = destination.radius
        spring(lift, "shadowPath", to: outline)
        lift.shadowPath = outline

        // Strongest early on, gone when the card arrives.
        let rise = CAKeyframeAnimation(keyPath: "shadowOpacity")
        rise.values = [(lift.presentation() ?? lift).shadowOpacity, 0.4, 0]
        rise.keyTimes = [0, 0.3, 1]
        rise.duration = WorktreeFlight.duration
        rise.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        lift.add(rise, forKey: "shadowOpacity")
        return true
    }

    func fadeIn(duration: Double) { fade(from: 0, to: 1, duration: duration) }
    func fadeOut(duration: Double) { fade(from: 1, to: 0, duration: duration) }

    private func fade(from: Float, to: Float, duration: Double) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.add(fade, forKey: "opacity")
        card.opacity = to
        CATransaction.commit()
    }

    /// Starts from where the layer is on screen, in case the destination changes on the way.
    private func spring(_ layer: CALayer, _ keyPath: String, to value: Any) {
        let animation = CASpringAnimation(perceptualDuration: WorktreeFlight.duration, bounce: 0)
        animation.keyPath = keyPath
        animation.fromValue = (layer.presentation() ?? layer).value(forKeyPath: keyPath)
        animation.toValue = value
        animation.duration = animation.settlingDuration
        layer.add(animation, forKey: keyPath)
    }

    /// A screen rect in this view's space, which covers the screen from its top left.
    private func local(_ rect: CGRect) -> CGRect {
        guard let window else { return rect }
        return CGRect(x: rect.minX - window.frame.minX, y: window.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func outline(_ size: CGSize, radius: CGFloat) -> CGPath {
        let radius = min(radius, size.width / 2, size.height / 2)
        return CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

private extension WorktreePicture {
    /// The color the panes are drawn on, for the part of a larger pane the picture does not fill.
    /// Read near the bottom right corner, inside the rounding, where there is hardly ever content.
    var edgeColor: CGColor? {
        let x = max(0, image.width - 40), y = max(0, image.height - 40)
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        return NSBitmapImageRep(cgImage: pixel).colorAt(x: 0, y: 0)?.withAlphaComponent(1).cgColor
    }
}
