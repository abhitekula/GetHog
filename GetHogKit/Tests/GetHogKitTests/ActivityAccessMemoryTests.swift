import Foundation
import Testing
@testable import GetHogKit

@Suite("Activity-log refusal memory")
struct ActivityAccessMemoryTests {
    @Test("a refusal stops passive requests for a day, per project, until cleared")
    func refusalWindow() throws {
        let defaults = try #require(UserDefaults(suiteName: "activity-refusal-\(UUID().uuidString)"))
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        let project = SyntheticFixtureCatalog.projectID
        let otherProject = project + 1
        #expect(ActivityAccessMemory.shouldAsk(projectID: project, now: now, defaults: defaults))
        ActivityAccessMemory.record(refusedAt: now, projectID: project, defaults: defaults)
        #expect(!ActivityAccessMemory.shouldAsk(projectID: project, now: now.addingTimeInterval(3_600), defaults: defaults))
        #expect(ActivityAccessMemory.shouldAsk(projectID: otherProject, now: now, defaults: defaults))
        #expect(ActivityAccessMemory.shouldAsk(projectID: project, now: now.addingTimeInterval(90_000), defaults: defaults))
        ActivityAccessMemory.record(refusedAt: nil, projectID: project, defaults: defaults)
        #expect(ActivityAccessMemory.shouldAsk(projectID: project, now: now.addingTimeInterval(3_600), defaults: defaults))
    }

    @Test("a successful read with nothing remembered writes nothing")
    func clearingNothingIsNotAWrite() throws {
        let defaults = try #require(UserDefaults(suiteName: "activity-refusal-\(UUID().uuidString)"))
        let project = SyntheticFixtureCatalog.projectID
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        var changes = 0
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { _ in changes += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        ActivityAccessMemory.record(refusedAt: nil, projectID: project, defaults: defaults)
        #expect(changes == 0)
        ActivityAccessMemory.record(refusedAt: now, projectID: project, defaults: defaults)
        ActivityAccessMemory.record(refusedAt: now, projectID: project, defaults: defaults)
        #expect(changes == 1)
    }
}
