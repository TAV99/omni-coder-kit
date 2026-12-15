import AppKit
import Testing
@testable import OmniUI

struct PaletteContrastTests {
    @Test func plainAppearancesUseTheBaseValues() {
        let pair = Palette.Pair(light: 0x111111, dark: 0x222222, highLight: 0x333333, highDark: 0x444444)
        #expect(pair.value(for: .aqua) == 0x111111)
        #expect(pair.value(for: .darkAqua) == 0x222222)
    }

    @Test func increasedContrastUsesTheStrongerValues() {
        let pair = Palette.Pair(light: 0x111111, dark: 0x222222, highLight: 0x333333, highDark: 0x444444)
        #expect(pair.value(for: .accessibilityHighContrastAqua) == 0x333333)
        #expect(pair.value(for: .accessibilityHighContrastDarkAqua) == 0x444444)
    }

    @Test func pairsWithoutStrongerValuesKeepTheirBase() {
        let pair = Palette.Pair(light: 0x111111, dark: 0x222222)
        #expect(pair.value(for: .accessibilityHighContrastDarkAqua) == 0x222222)
    }
}
