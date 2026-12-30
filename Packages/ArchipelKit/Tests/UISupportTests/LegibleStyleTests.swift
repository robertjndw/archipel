import SwiftUI
import Testing
@testable import UISupport

struct LegibleStyleTests {
    private func glyph(on fill: Color, _ scheme: ColorScheme = .light) -> Color {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return LegibleStyle(fill: fill).resolve(in: environment)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func lightTintsGetABlackGlyph(_ scheme: ColorScheme) {
        for fill in [Color.yellow, .teal, .green, .orange] { #expect(glyph(on: fill, scheme) == .black) }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func darkerTintsKeepTheWhiteOne(_ scheme: ColorScheme) {
        for fill in [Color.blue, .purple, .pink, .red] { #expect(glyph(on: fill, scheme) == .white) }
    }

    @Test func whateverIsPickedCanBeRead() {
        for step in 0...20 {
            let fill = Color(white: Double(step) / 20)
            let white = LegibleStyle.whiteContrast(on: fill.resolve(in: EnvironmentValues()))
            let contrast = glyph(on: fill) == .white ? white : 21 / white
            #expect(contrast >= LegibleStyle.minimumContrast)
        }
    }

    @Test func aGlyphOnTheTintGoesByTheWindowsColor() {
        var environment = EnvironmentValues()
        environment.solidTint = .yellow
        #expect(LegibleStyle(fill: nil).resolve(in: environment) == .black)
        environment.solidTint = .blue
        #expect(LegibleStyle(fill: nil).resolve(in: environment) == .white)
    }
}
