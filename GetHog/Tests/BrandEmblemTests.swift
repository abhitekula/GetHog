import SwiftUI
import Testing
@testable import GetHog

@Suite("Brand product-family emblems")
@MainActor
struct BrandEmblemTests {

    @Test("Every emblem renders at compact header size", arguments: BrandEmblem.allCases)
    func renders(_ emblem: BrandEmblem) {
        let renderer = ImageRenderer(content: BrandEmblemView(emblem: emblem, size: 16))
        #expect(renderer.uiImage != nil)
    }
}
