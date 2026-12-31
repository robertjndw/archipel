import AppKit
import SwiftUI

extension View {
    /// Agents edit files while the user is elsewhere, so coming back to the app is the moment to catch up.
    public func onAppActivation(perform action: @escaping @MainActor () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            action()
        }
    }

    /// Runs `refresh` when the view appears, then every `interval` while it stays on screen and the
    /// app is frontmost, and once more when the app comes back.
    ///
    /// Archipel is often left open beside another app, or on a second screen, while agents work. With
    /// `background` it keeps refreshing at that rate while the window can be seen. Leave it out for network
    /// requests and for anything that is kept current elsewhere. A window nobody can see is never
    /// refreshed: that would only spawn git and touch the disk.
    public func refreshing(
        every interval: Duration,
        inBackground background: Duration? = nil,
        perform refresh: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(RefreshingModifier(interval: interval, background: background, refresh: refresh))
    }
}

/// How visible a polling view is, which decides how often it refreshes.
enum RefreshPace: Equatable {
    /// The app is frontmost.
    case active
    /// Another app is frontmost, but the window can still be seen.
    case beside
    case hidden

    init(isActive: Bool, isInSight: Bool) {
        self = isActive ? .active : isInSight ? .beside : .hidden
    }

    /// How long to wait for the next refresh, `age` after the last one, or nil when there is none at
    /// this pace. `isFirst` is for the first since the pace changed.
    func wait(interval: Duration, background: Duration?, age: Duration?, isFirst: Bool) -> Duration? {
        // The first load always runs, even in a covered window, so that the view has something to show.
        guard let age else { return .zero }
        switch self {
        case .active: return isFirst ? .zero : interval
        case .beside: return background.map { max(.zero, max($0, interval) - age) }
        case .hidden: return nil
        }
    }
}

private struct RefreshingModifier: ViewModifier {
    let interval: Duration
    let background: Duration?
    let refresh: @MainActor () async -> Void

    @State private var isActive = NSApplication.shared.isActive
    @State private var isInSight = true
    @State private var last = LastRefresh()

    /// A reference, so that noting the time does not draw the view again.
    private final class LastRefresh {
        var time: ContinuousClock.Instant?
    }

    func body(content: Content) -> some View {
        let pace = RefreshPace(isActive: isActive, isInSight: isInSight)
        content
            .task(id: pace) {
                var isFirst = true
                while let wait = pace.wait(
                    interval: interval, background: background, age: last.time.map { $0.duration(to: .now) }, isFirst: isFirst
                ) {
                    isFirst = false
                    if wait > .zero { try? await Task.sleep(for: wait) }
                    guard !Task.isCancelled else { return }
                    await refresh()
                    // If a change of pace cancelled the refresh, it may not have loaded anything.
                    guard !Task.isCancelled else { return }
                    last.time = .now
                }
            }
            .onSightChange { isInSight = $0 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                isActive = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                isActive = false
            }
    }
}

#if DEBUG
private struct RefreshingPreview: View {
    @State private var refreshes = 0

    var body: some View {
        VStack(spacing: 4) {
            Text(verbatim: "Refreshed \(refreshes) times")
                .font(.title3.monospacedDigit())
            Text(verbatim: "Every second while the app is frontmost, every ten beside another")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .refreshing(every: .seconds(1), inBackground: .seconds(10)) { refreshes += 1 }
    }
}

#Preview {
    RefreshingPreview()
}
#endif
