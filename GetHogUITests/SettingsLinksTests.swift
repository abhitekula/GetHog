import XCTest

/// The two rows in Settings that lead out of the app: the App Store review page
/// and the source repository. Neither is tapped, because each opens another app.
@MainActor
final class SettingsLinksTests: XCTestCase {

    func testSettingsOffersTheRatingAndRepositoryLinks() {
        let app = DemoLaunch.launch(tab: "settings")
        XCTAssertTrue(DemoLaunch.wait(for: app.navigationBars["Settings"]), "Settings never rendered.")

        let about = app.buttons["About GetHog"].firstMatch
        for _ in 0..<12 where !(about.exists && about.isHittable) {
            app.swipeUp()
        }
        DemoLaunch.settle(app)

        for title in ["Rate GetHog", "Star on GitHub"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(row.exists, "Settings has no \(title) row beside About.")
            XCTAssertTrue(row.isHittable, "The \(title) row is there but cannot be tapped.")
        }
    }
}
