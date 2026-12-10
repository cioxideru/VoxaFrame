import Foundation
import Testing

@testable import SmartTubeIOSCore

/// Speed labels are exact: 1.25 used to read "1.2×" and 1.75 "1.8×" through `%.2g`.
@Suite("Playback speed label")
struct PlaybackSpeedLabelTests {
    private let english = Locale(identifier: "en_US")

    @Test(
        "Every selectable speed shows its exact value",
        arguments: zip(
            AppSettings.availableSpeeds,
            ["0.25×", "0.5×", "0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"]))
    func exactValues(speed: Double, expected: String) {
        #expect(AppSettings.speedLabel(speed, locale: english) == expected)
    }

    @Test("The label follows the locale's decimal separator")
    func localeSeparator() {
        #expect(AppSettings.speedLabel(1.25, locale: Locale(identifier: "ru_RU")) == "1,25×")
    }
}
