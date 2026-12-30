import AppKit
import SwiftUI
import Testing
@testable import UISupport

@MainActor
struct BreathingTests {
    @Test func fadesOnlyWhileActive() throws {
        let view = BreathingView(rootView: AnyView(Circle().frame(width: 6, height: 6)))
        view.isBreathing = true
        let layer = try #require(view.layer)
        #expect(layer.animation(forKey: BreathingFade.key) != nil)
        view.isBreathing = false
        #expect(layer.animation(forKey: BreathingFade.key) == nil)
    }

    @Test func aRunningFadeIsNotStartedOver() throws {
        let layer = CALayer()
        BreathingFade.start(on: layer)
        let first = try #require(layer.animation(forKey: BreathingFade.key))
        BreathingFade.start(on: layer)
        #expect(layer.animation(forKey: BreathingFade.key) === first)
    }

    @Test func takesTheSizeOfItsContent() {
        let host = NSHostingView(rootView: Circle().frame(width: 6, height: 6).breathing(isActive: true))
        #expect(host.fittingSize == CGSize(width: 6, height: 6))
    }
}
