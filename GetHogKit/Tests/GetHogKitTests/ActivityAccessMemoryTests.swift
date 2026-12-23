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
}
