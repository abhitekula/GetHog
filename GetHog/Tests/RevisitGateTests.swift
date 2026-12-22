import Foundation
import Testing

@testable import GetHog

@Suite("Revisit gate")
@MainActor
struct RevisitGateTests {
    @Test("returning within the window reuses what is on screen")
    func recentVisitIsSkipped() {
        let gate = RevisitGate()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(gate.shouldLoad("p1", isShowingData: true, now: start))
        #expect(!gate.shouldLoad("p1", isShowingData: true, now: start.addingTimeInterval(30)))
        #expect(gate.shouldLoad("p1", isShowingData: true, now: start.addingTimeInterval(RevisitGate.defaultWindow + 1)))
    }

    @Test("a write made since the last load forces the next one")
    func writeForcesReload() {
        let gate = RevisitGate()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(gate.shouldLoad("p1", isShowingData: true, now: start, writeGeneration: 4))
        #expect(!gate.shouldLoad("p1", isShowingData: true, now: start.addingTimeInterval(5), writeGeneration: 4))
        #expect(gate.shouldLoad("p1", isShowingData: true, now: start.addingTimeInterval(6), writeGeneration: 5))
    }
}
