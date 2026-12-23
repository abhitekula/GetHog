import Testing

@testable import GetHog

/// A list's position survives the narrow and wide layouts rebuilding it.
@MainActor
@Suite("Scroll memory")
struct ScrollMemoryTests {
    @Test("the top visible row is what a rebuilt list scrolls back to")
    func restoresTopVisibleRow() {
        let memory = ScrollMemory()
        memory.register("list", order: ["a", "b", "c", "d"])
        memory.row("c", in: "list", isVisible: true)
        memory.row("d", in: "list", isVisible: true)
        memory.listDisappeared("list")
        #expect(memory.restorePoint("list") == AnyHashable("c"))
    }

    @Test("a list at its top restores nothing, and rows passed while restoring don't move the mark")
    func restoreIgnoresItsOwnScroll() {
        let memory = ScrollMemory()
        memory.register("list", order: ["a", "b", "c"])
        memory.row("a", in: "list", isVisible: true)
        #expect(memory.restorePoint("list") == nil)

        memory.row("a", in: "list", isVisible: false)
        memory.row("b", in: "list", isVisible: true)
        #expect(memory.restorePoint("list") == AnyHashable("b"))
        memory.row("a", in: "list", isVisible: true)
        #expect(memory.restorePoint("list") == AnyHashable("b"))
    }

    @Test("a row that is no longer in the list is not restored")
    func dropsVanishedRows() {
        let memory = ScrollMemory()
        memory.register("list", order: ["a", "b"])
        memory.row("b", in: "list", isVisible: true)
        memory.register("list", order: ["a", "c"])
        #expect(memory.restorePoint("list") == nil)
    }
}
