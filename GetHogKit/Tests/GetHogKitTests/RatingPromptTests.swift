import Foundation
import Testing

@testable import GetHogKit

@Suite("Rating prompt")
struct RatingPromptTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let firstDay = Date(timeIntervalSince1970: 1_767_268_800) // 1 January 2026, 12:00 UTC
    private let good = RatingPrompt.Visit(isDemo: false, showsData: true, hasFailure: false)

    private func day(_ offset: Int, hour: Double = 0) -> Date {
        firstDay.addingTimeInterval(Double(offset) * 86_400 + hour * 3_600)
    }

    /// Records one visit and returns whether it is time to ask.
    private func asks(
        _ prompt: inout RatingPrompt,
        at date: Date,
        version: String = "1.1.2",
        visit: RatingPrompt.Visit? = nil
    ) -> Bool {
        prompt.record(visit ?? good, version: version, now: date, calendar: calendar)
    }

    /// Runs one visit a day from `start` and returns the days it asked on.
    private func daysAsked(
        _ prompt: inout RatingPrompt,
        from start: Int = 0,
        count: Int,
        version: String = "1.1.2",
        visit: RatingPrompt.Visit? = nil
    ) -> [Int] {
        (start..<(start + count)).filter { offset in
            let isDue = asks(&prompt, at: day(offset), version: version, visit: visit)
            if isDue { prompt.markAsked(version: version) }
            return isDue
        }
    }

    @Test("asks on the fourth day with a good visit, not on the first launch")
    func asksAfterSeveralDays() {
        var prompt = RatingPrompt()
        let asked = daysAsked(&prompt, count: 4)
        #expect(asked == [3])
    }

    @Test("several visits in one day count once")
    func sameDayCountsOnce() {
        var prompt = RatingPrompt()
        let due = (0..<10).filter { asks(&prompt, at: day(0, hour: Double($0))) }
        #expect(due.isEmpty)
        #expect(prompt.goodDays == 1)
    }

    @Test("the demo never counts and never asks")
    func demoIsIgnored() {
        var prompt = RatingPrompt()
        let demo = RatingPrompt.Visit(isDemo: true, showsData: true, hasFailure: false)
        let asked = daysAsked(&prompt, count: 10, visit: demo)
        #expect(asked.isEmpty)
        #expect(prompt == RatingPrompt())
    }

    @Test("a visit with a failure or without data neither counts nor asks")
    func poorVisitsAreIgnored() {
        var prompt = RatingPrompt()
        _ = daysAsked(&prompt, count: 3)

        let failing = RatingPrompt.Visit(isDemo: false, showsData: true, hasFailure: true)
        let empty = RatingPrompt.Visit(isDemo: false, showsData: false, hasFailure: false)
        let afterFailing = asks(&prompt, at: day(3), visit: failing)
        let afterEmpty = asks(&prompt, at: day(4), visit: empty)
        #expect(!afterFailing)
        #expect(!afterEmpty)
        #expect(prompt.goodDays == 3)

        let afterGood = asks(&prompt, at: day(5))
        #expect(afterGood)
    }

    @Test("a visit that was due but not asked is still due the same day")
    func dueUntilAsked() {
        var prompt = RatingPrompt()
        let due = [day(0), day(1), day(2), day(3), day(3, hour: 1)].map { asks(&prompt, at: $0) }
        #expect(due == [false, false, false, true, true])
    }

    @Test("asks once per version, and a new version needs several good days again")
    func oncePerVersion() {
        var prompt = RatingPrompt()
        let first = daysAsked(&prompt, count: 40)
        let next = daysAsked(&prompt, from: 40, count: 40, version: "1.1.3")
        #expect(first == [3])
        #expect(next == [43])
    }

    @Test("history survives a relaunch, and an unreadable copy starts over")
    func persists() throws {
        let suite = "rating-prompt-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(RatingPrompt.load(from: defaults) == RatingPrompt())
        var prompt = RatingPrompt()
        _ = asks(&prompt, at: day(0))
        prompt.save(to: defaults)
        #expect(RatingPrompt.load(from: defaults) == prompt)

        defaults.set(Data("not a history".utf8), forKey: RatingPrompt.storageKey)
        #expect(RatingPrompt.load(from: defaults) == RatingPrompt())
    }
}
