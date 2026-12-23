import Foundation
import GetHogKit
import Testing

@testable import GetHog

/// Today's "what changed" leads with people's changes since the last visit.
@MainActor
@Suite("Today recent changes")
struct TodayActivityTests {
    private func entry(_ id: String, minutesAgo: Double, system: Bool = false, now: Date) throws -> ActivityLogEntry {
        let date = PostHogDate.iso8601(now.addingTimeInterval(-minutesAgo * 60))
        let json = #"{"id":"\#(id)","activity":"updated","scope":"FeatureFlag","item_id":1,"is_system":\#(system),"created_at":"\#(date)"}"#
        return try JSONDecoder().decode(ActivityLogEntry.self, from: Data(json.utf8))
    }

    @Test("keeps people's changes since the last visit, newest first, at most four")
    func recentFiltersAndCaps() throws {
        let now = Date()
        let entries = try [
            entry("old", minutesAgo: 600, now: now),
            entry("system", minutesAgo: 5, system: true, now: now),
            entry("a", minutesAgo: 10, now: now),
            entry("b", minutesAgo: 1, now: now),
            entry("c", minutesAgo: 20, now: now),
            entry("d", minutesAgo: 30, now: now),
            entry("e", minutesAgo: 40, now: now),
        ]
        let recent = TodayFeedStore.recent(entries, since: now.addingTimeInterval(-60 * 60))
        #expect(recent.map(\.id) == ["b", "a", "c", "d"])
    }
}
