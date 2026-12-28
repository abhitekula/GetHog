import XCTest

/// The six screens the App Store listing shows, each in the state worth
/// showing: tips dismissed, the recording drawn, and Today with its numbers
/// picked. Demo data only, like everything in this target.
///
/// Files are named `store-…` so a full sweep's own captures are left alone.
final class StoreScreenshotTests: ScreenshotCase {

    private static let arguments = [
        "-com.apple.TipKit.HideAllTips", "1",
        // Two insights from `insights_list.json`, in the demo project. XML
        // because the argument domain reads the short form's items as strings.
        "-today.1001.numbers",
        """
        <array><integer>710101</integer><integer>710104</integer></array>
        """,
    ]

    func testToday() {
        captureStore("store-today", tab: "today") { app in
            DemoLaunch.wait(for: app.navigationBars["Today"])
                && self.waitForText("Trial starts", in: app)
        }
    }

    func testErrorIssue() {
        captureStore(
            "store-error",
            url: "gethog://error_tracking/018f3300-0000-7000-8000-000000000901"
        ) { app in
            DemoLaunch.wait(for: app.navigationBars["CheckoutRenderError"])
        }
    }

    func testReplay() {
        captureStore("store-replay", url: "gethog://replay/\(DemoLaunch.replaySessionID)") { app in
            let slider = app.sliders["Playback position"]
            guard DemoLaunch.wait(timeout: 150, until: { slider.exists && slider.isEnabled })
            else { return false }
            // A recording starts by itself. Three seconds in, the page is drawn
            // and the pointer is on its way across it.
            return DemoLaunch.wait(timeout: 10) {
                let position = (slider.value as? String) ?? ""
                return ["3 ", "4 ", "5 "].contains { position.hasPrefix($0) }
            }
        }
    }

    func testFlag() {
        captureStore("store-flag", tab: "flags") { app in
            guard DemoLaunch.wait(for: app.navigationBars["Flags"]) else { return false }
            let row = app.buttons
                .matching(NSPredicate(format: "label CONTAINS %@", "new-onboarding"))
                .firstMatch
            guard DemoLaunch.wait(for: row) else { return false }
            row.tap()
            return self.waitForText("Flag enabled", in: app)
        }
    }

    func testDashboard() {
        captureStore("store-dashboard", tab: "dashboards") { app in
            let row = app.buttons
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Product overview"))
                .firstMatch
            guard DemoLaunch.wait(for: row) else { return false }
            row.tap()
            return self.waitForText(DemoLaunch.firstTileTitle, in: app)
        }
    }

    func testActivity() {
        captureStore("store-activity", tab: "activity") { app in
            DemoLaunch.wait(for: app.navigationBars["Activity"])
        }
    }

    private func captureStore(
        _ name: String,
        tab: String? = nil,
        url: String? = nil,
        reach: @escaping (XCUIApplication) -> Bool
    ) {
        capture(
            launching: {
                Screenshot.launch($0, tab: tab, openURL: url, extraArguments: Self.arguments)
            },
            steps: [ScreenshotStep(name, reach: reach)],
            in: [.light]
        )
    }

    private func waitForText(_ prefix: String, in app: XCUIApplication) -> Bool {
        DemoLaunch.wait(
            for: app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", prefix))
                .firstMatch
        )
    }
}
