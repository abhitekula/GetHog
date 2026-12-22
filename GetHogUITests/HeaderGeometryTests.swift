import XCTest

/// The root header stays in one piece through the motions that used to break
/// it: scrolling a long list, letting the tab bar minimize, leaving for another
/// tab and coming back.
///
/// Reported on a phone: the project control sat on the large title's first
/// letters and the pinned search field floated over the first row. The project
/// control is now a trailing bar item, on the side the title never reaches.
final class HeaderGeometryTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testScrolledSessionsHeaderSurvivesATabRoundTrip() throws {
        let app = DemoLaunch.launch(tab: "sessions")
        let list = app.collectionViews["gethog.sessions-list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 20), "The sessions list never appeared.")

        assertHeaderIsWhole(in: app, title: "Sessions", context: "on arrival")

        list.swipeUp(velocity: .fast)
        list.swipeUp(velocity: .fast)
        list.swipeDown(velocity: .slow)

        // Expand a minimized tab bar before choosing another tab.
        let flags = tabButton("Flags", in: app)
        if !flags.isHittable {
            app.tabBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(DemoLaunch.wait(until: { flags.isHittable }), "The Flags tab never became reachable.")
        flags.tap()
        XCTAssertTrue(app.navigationBars["Flags"].waitForExistence(timeout: 10))

        tabButton("Sessions", in: app).tap()
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        assertHeaderIsWhole(in: app, title: "Sessions", context: "after scrolling and a tab round trip")

        list.swipeDown(velocity: .fast)
        list.swipeDown(velocity: .fast)
        assertHeaderIsWhole(in: app, title: "Sessions", context: "back at the top")
    }

    // MARK: - Oracle

    private func tabButton(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.tabBars.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// The title, the project control and the search field each own their own
    /// rectangle, and nothing in the bar's leading slot covers the title.
    private func assertHeaderIsWhole(
        in app: XCUIApplication,
        title: String,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let bar = app.navigationBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "No navigation bar \(context).", file: file, line: line)

        let switcher = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Current project:"))
            .firstMatch
        XCTAssertTrue(switcher.waitForExistence(timeout: 10), "No project control \(context).", file: file, line: line)

        let titleText = bar.staticTexts[title].firstMatch
        if titleText.exists, !titleText.frame.isEmpty, !switcher.frame.isEmpty {
            XCTAssertFalse(
                titleText.frame.insetBy(dx: 2, dy: 5).intersects(switcher.frame),
                "The project control covers the title \(context): title \(titleText.frame), control \(switcher.frame).",
                file: file,
                line: line
            )
            XCTAssertGreaterThan(
                switcher.frame.minX,
                titleText.frame.minX + titleText.frame.width / 2,
                "The project control moved over the title's leading edge \(context).",
                file: file,
                line: line
            )
        }

        let leadingButtons = bar.buttons.allElementsBoundByIndex.filter {
            // Bar controls: labelled and button-sized. The bar also exposes
            // unlabelled container buttons that span the whole title area.
            $0.exists && !$0.frame.isEmpty && !$0.label.isEmpty
                && $0.label != switcher.label && $0.frame.width < 120
        }
        for button in leadingButtons where titleText.exists {
            XCTAssertFalse(
                titleText.frame.insetBy(dx: 2, dy: 2).intersects(button.frame),
                "\"\(button.label)\" covers the title \(context).",
                file: file,
                line: line
            )
        }

        let search = app.searchFields.firstMatch
        if search.exists, !search.frame.isEmpty {
            XCTAssertFalse(
                search.frame.intersects(switcher.frame),
                "The search field overlaps the project control \(context).",
                file: file,
                line: line
            )
            if titleText.exists {
                XCTAssertFalse(
                    search.frame.insetBy(dx: 2, dy: 2).intersects(titleText.frame),
                    "The search field overlaps the title \(context).",
                    file: file,
                    line: line
                )
            }
        }
    }
}
