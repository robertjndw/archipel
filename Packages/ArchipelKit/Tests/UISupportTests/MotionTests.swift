import AppKit
import SwiftUI
import Testing
@testable import UISupport

struct ArrivalsTests {
    @Test func onlyAHigherCountIsAnArrival() {
        var arrivals = Arrivals()
        arrivals.countChanged(from: 0, to: 2)
        #expect(arrivals.plays == 1)
        arrivals.countChanged(from: 2, to: 1)
        arrivals.countChanged(from: 1, to: 0)
        #expect(arrivals.plays == 1)
        arrivals.countChanged(from: 0, to: 1)
        #expect(arrivals.plays == 2)
    }
}

/// With Reduce Motion the change around a transition has no animation. What is drawn right after
/// the change tells a fade from a cut.
@MainActor
struct ReducedTransitionTests {
    @Observable final class Switch { var isOn = false }

    private struct Sample: View {
        let state: Switch
        let transition: AnyTransition

        var body: some View {
            ZStack {
                if state.isOn { Color.black.transition(transition) }
            }
            .frame(width: 20, height: 20)
            // Behind the stack: inside it, a view on its way out is drawn below the ones that stay.
            .background(.white)
            .animation(nil as Animation?, value: state.isOn)
        }
    }

    /// How dark the sample is right after it was turned on, and right after it was turned off again.
    private func darkness(_ transition: AnyTransition) throws -> (on: Double, off: Double) {
        let state = Switch()
        let view = NSHostingView(rootView: Sample(state: state, transition: transition))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 20, height: 20), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        func draw() throws -> Double {
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let color = try #require(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return 1 - color.greenComponent
        }
        #expect(try draw() < 0.1)
        state.isOn = true
        let on = try draw()
        // Past the end of the fade.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        #expect(try draw() > 0.9)
        state.isOn = false
        return (on, try draw())
    }

    @Test func aPlainFadeCutsWithoutAnAnimation() throws {
        let drawn = try darkness(.opacity)
        #expect(drawn.on > 0.9)
        #expect(drawn.off < 0.1)
    }

    @Test func aCrossfadePlaysWithoutAnAnimation() throws {
        let drawn = try darkness(.crossfade)
        #expect(drawn.on < 0.5)
        #expect(drawn.off > 0.5)
    }

    @Test func aFadeInLeavesAtOnce() throws {
        let drawn = try darkness(.fadeIn)
        #expect(drawn.on < 0.5)
        #expect(drawn.off < 0.1)
    }
}
