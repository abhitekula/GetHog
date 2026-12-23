import Foundation
import SwiftUI
import Testing
import UIKit

@testable import GetHog

/// Handoff, and an honest account of which parts of it can be checked here.
///
/// The feature this file covers spans three boundaries, and only the first is
/// ours:
///
/// 1. **Building the activity** — the URL, the title, the eligibility flags, and
///    the declaration that lets the system carry any of it. Entirely this app's
///    business, entirely asserted below.
/// 2. **Publishing it** — SwiftUI's `.userActivity` deciding when to fill the
///    activity in and hand it to the system. Not observable from a unit-test
///    host; `swiftUIPublishingIsNotObservableHere` records exactly what was tried
///    and what came back, rather than leaving the gap unmarked.
/// 3. **Carrying it to another device** — two devices, one iCloud account,
///    Bluetooth and Wi-Fi. Not reachable from a simulator at all.
///
/// The reason for writing 2 and 3 down instead of quietly testing 1 is that the
/// defect this file was written for was precisely a Handoff feature that looked
/// present and was inert. A green run here is evidence about the activity, and
/// about nothing further along.
@Suite("Handoff")
struct HandoffTests {

    private let host = URL(string: "https://us.posthog.com")!

    private func consoleURL(_ path: String) -> URL {
        host.appending(path: "project/1").appending(path: path)
    }

    // MARK: - The declaration

    /// Read out of the **built** bundle, not out of `GetHog-Info.plist`.
    ///
    /// Those are two different files: the source plist is merged with generated
    /// `INFOPLIST_KEY_*` settings into the one iOS reads, and this project has
    /// already been bitten once by a key that was written as a build setting,
    /// silently dropped, and believed present. Without this key the system drops
    /// the activity and Handoff never appears — outbound *or* inbound.
    @Test("the built app declares the browsing activity type")
    func activityTypeIsDeclared() throws {
        let declared = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String]
        #expect(declared?.contains(HandoffActivity.browsing) == true, "declared: \(declared ?? [])")
    }

    // MARK: - Building the activity

    @Test("a configured activity carries everything a receiver needs")
    func configureFillsTheActivity() {
        let activity = NSUserActivity(activityType: HandoffActivity.browsing)
        let url = consoleURL("dashboard/7")
        HandoffActivity.configure(activity, webURL: url, title: "Web overview")

        #expect(activity.title == "Web overview")
        #expect(activity.webpageURL == url)
        #expect(activity.isEligibleForHandoff)
        // These two are the privacy half. A console URL names a private analytics
        // project and belongs to one account; it must not end up in Spotlight or
        // in Apple's public index.
        #expect(!activity.isEligibleForSearch)
        #expect(!activity.isEligibleForPublicIndexing)
        #expect(activity.userInfo?[HandoffActivity.urlKey] as? String == url.absoluteString)
    }

    /// **The crash this guard exists for, stated as a test.**
    ///
    /// `-[UAUserActivity setWebpageURL:]` raises `NSInvalidArgumentException` —
    /// "NSUserActivity.webpageURL scheme "ftp" is not allowed" — for any scheme
    /// but `http`/`https`. Measured directly against the framework; it is an
    /// Objective-C exception, so Swift cannot catch it and the process dies.
    ///
    /// The unreachable-sounding case is reachable. `PostHogRegion.selfHosted`
    /// carries whatever the user typed, and onboarding only prepends `https://`
    /// when the text contains no `://` at all.
    ///
    /// This test asserts the *guard*, not the exception. Asserting the exception
    /// would mean raising it, which would take the test runner down with it.
    @Test("only an http(s) console URL is ever handed to NSUserActivity")
    func onlyWebSchemesAreContinuable() {
        #expect(HandoffActivity.continuableURL(URL(string: "https://us.posthog.com/project/1")) != nil)
        #expect(HandoffActivity.continuableURL(URL(string: "http://posthog.example:8000/project/1")) != nil)
        #expect(HandoffActivity.continuableURL(URL(string: "HTTPS://US.POSTHOG.COM/project/1")) != nil)

        #expect(HandoffActivity.continuableURL(nil) == nil)
        #expect(HandoffActivity.continuableURL(URL(string: "ftp://posthog.example/project/1")) == nil)
        #expect(HandoffActivity.continuableURL(URL(string: "gethog://dashboard/7")) == nil)
        #expect(HandoffActivity.continuableURL(URL(string: "file:///tmp/x")) == nil)
    }

    /// A screen with no web equivalent must withdraw the activity rather than
    /// publish an empty one — a Handoff banner that opens nothing is worse than
    /// no banner.
    @Test("a screen with no console page advertises nothing")
    func noURLMeansNoActivity() {
        #expect(HandoffActivity.continuableURL(nil) == nil)
        // `PostHogLink.screen` is the case with no object and therefore no page.
        #expect(PostHogLink.screen(.dashboards).webPath == nil)
    }

    // MARK: - Receiving

    @Test("a continued activity is read back off webpageURL, then userInfo")
    func continuationReadsBothChannels() {
        let url = consoleURL("replay/abc-123")

        let full = NSUserActivity(activityType: HandoffActivity.browsing)
        HandoffActivity.configure(full, webURL: url, title: "Session")
        #expect(HandoffActivity.continuationURL(from: full) == url)

        // A receiver handed the activity by some route that dropped
        // `webpageURL`. The fallback is cheap; whether it is ever exercised by a
        // real transfer is unverified, and nothing depends on the answer.
        let userInfoOnly = NSUserActivity(activityType: HandoffActivity.browsing)
        userInfoOnly.userInfo = [HandoffActivity.urlKey: url.absoluteString]
        #expect(HandoffActivity.continuationURL(from: userInfoOnly) == url)

        let empty = NSUserActivity(activityType: HandoffActivity.browsing)
        #expect(HandoffActivity.continuationURL(from: empty) == nil)
    }

    /// **The part of the loop that can be wrong in a way nobody would see.**
    ///
    /// The system carries a URL; what happens next is this app's parser. A second
    /// device running GetHog continues the activity into `LinkInbox`, which is
    /// the same mailbox a pasted console URL uses — so the guarantee that matters
    /// is that every URL the sending half can publish parses back to the object
    /// it was published for, project id and all.
    ///
    /// Every `PostHogLink` case with a `webPath`, so a case added later without a
    /// round trip fails here rather than handing a colleague's iPad a link that
    /// lands nowhere.
    @Test("every object this app hands off parses back to the same object")
    func handoffURLsRoundTrip() throws {
        let links: [PostHogLink] = [
            .dashboard(id: 7),
            .featureFlag(id: 42),
            .sessionRecording(id: "018f9000-0000-7000-8000-000000000482"),
            .errorIssue(id: "018f9000-0000-7000-8000-000000000483"),
            .insight(shortID: "demo0001"),
        ]

        for link in links {
            let path = try #require(link.webPath, "\(link) has no console path")
            let url = try #require(HandoffActivity.continuableURL(consoleURL(path)))
            let parsed = try #require(PostHogLinkParser.parse(url), "did not parse: \(url)")
            #expect(parsed.link == link)
            // The project has to survive the trip. Resolving an id against
            // whichever project happens to be selected on the receiving device is
            // the one-project's-numbers-under-another's-name bug the whole link
            // layer exists to refuse.
            #expect(parsed.projectID == 1)
        }
    }

    /// The EU and self-hosted hosts go through the same parser, which is not
    /// restricted to posthog.com — so a hand-off from a self-hosted instance
    /// arrives as the same destination.
    @Test("a hand-off from any region parses the same way")
    func regionsRoundTripAlike() throws {
        for host in ["https://eu.posthog.com", "http://posthog.example:8000"] {
            let url = try #require(
                HandoffActivity.continuableURL(
                    URL(string: host)!.appending(path: "project/9").appending(path: "feature_flags/3")
                )
            )
            let parsed = try #require(PostHogLinkParser.parse(url))
            #expect(parsed.link == .featureFlag(id: 3))
            #expect(parsed.projectID == 9)
        }
    }

    // MARK: - The boundary this cannot cross
}
