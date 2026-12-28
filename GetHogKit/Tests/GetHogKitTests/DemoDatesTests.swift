import Foundation
import Testing

@testable import GetHogKit

@Suite("Demo dates")
struct DemoDatesTests {
    private let now = PostHogDate.parse("2026-12-28T10:00:00Z")!

    private func moved(_ text: String, file: String = "sample", now: Date? = nil) -> String {
        String(decoding: DemoDates.moved(Data(text.utf8), file: file, now: now ?? self.now), as: UTF8.self)
    }

    @Test("the last day in a file becomes yesterday, and the gaps stay")
    func lastDayIsYesterday() {
        #expect(
            moved(#"["2026-01-15T12:00:01.200Z","2026-01-31","2026-01-31 23:59:00"]"#)
                == #"["2026-12-11T12:00:01.200Z","2026-12-27","2026-12-27 23:59:00"]"#
        )
    }

    @Test("replay milliseconds move by the same whole days")
    func replayMilliseconds() {
        // 2026-01-15T12:00:00.100Z becomes 2026-12-27T12:00:00.100Z.
        #expect(moved(#"{"timestamp":1768478400100}"#) == #"{"timestamp":1798372800100}"#)
    }

    @Test("a detail that ends earlier than its list moves with the list")
    func sharedLastDay() {
        #expect(moved(#""2026-01-24""#, file: "experiment_detail_complete") == #""2026-12-20""#)
        #expect(moved(#""2026-01-31""#, file: "experiments") == #""2026-12-27""#)
    }

    @Test("other dates, identifiers and numbers are left alone")
    func leavesTheRest() {
        let text = #"{"api":"2022-05-15","key":"catalog-2026-01-a","id":"018f9000-0000-7000-8000-000000000001","n":17684784001}"#
        #expect(moved(text) == text)
    }

    @Test("a clock behind the file changes nothing")
    func clockBehind() {
        let text = #""2026-01-31""#
        #expect(moved(text, now: PostHogDate.parse("2026-01-20T00:00:00Z")!) == text)
    }
}
