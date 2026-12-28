import AppKit
import SwiftUI
import Testing
import Vision

@testable import GetHog

// Compiled by GetHogMacTests (Task 8). Not in any target until then — which
// is the point: the shell logic lands testable, and the target lands later.

@MainActor
@Suite("Mac shell structure")
struct MacShellStructureTests {

    @Test("content width, not device, selects compact navigation")
    func contentWidthClassifiesNavigation() {
        #expect(MacWindowLayout.sizeClass(forContentWidth: 719) == .compact)
        #expect(MacWindowLayout.sizeClass(forContentWidth: 720) == .regular)
    }

    @Test("Metrics and Users start expanded")
    func defaultSidebarExpansion() {
        let expansion = MacSidebarExpansion(persistedValue: nil)

        #expect(expansion.expandedSectionIDs == ["Metrics", "Users"])
    }

    @Test("persisted expansion ignores sections the app no longer has")
    func staleSidebarExpansionIsDiscarded() {
        let expansion = MacSidebarExpansion(
            persistedValue: "Data and tools,Removed section,Metrics"
        )

        #expect(expansion.expandedSectionIDs == ["Metrics", "Data and tools"])
        #expect(expansion.persistedValue == "Metrics,Data and tools")
    }

    @Test("reset restores the default expanded sections")
    func resetSidebarExpansion() {
        var expansion = MacSidebarExpansion(persistedValue: "Issues,Data and tools")

        expansion.reset()

        #expect(expansion.expandedSectionIDs == ["Metrics", "Users"])
        #expect(expansion.persistedValue == "Metrics,Users")
    }

    @Test("Display settings reset restores source-list defaults")
    func sidebarSettingsReset() {
        #expect(
            MacSidebarSettings.resetValue(from: "Data,Workspace")
                == MacSidebarExpansion.defaultPersistedValue
        )
    }

    /// On the Mac a section row is a screen's only route — there is no phone
    /// index behind a search tab — so a tab missing from every section is a
    /// screen nothing can open.
    @Test("the sidebar lists every screen but Settings, exactly once")
    func sidebarCoversEveryScreen() {
        let listed = MacRootView.looseTabs + MacRootView.sections.flatMap(\.tabs)
        #expect(Set(listed) == Set(AppTab.allCases).subtracting([.settings]))
        #expect(listed.count == Set(listed).count)
    }

    @Test("settings has no sidebar row; the Settings scene owns it")
    func settingsStaysOut() {
        #expect(!MacRootView.sections.flatMap(\.tabs).contains(.settings))
        #expect(!MacRootView.looseTabs.contains(.settings))
    }

    @Test("search sits loose at the top, never inside a section")
    func searchIsLoose() {
        #expect(MacRootView.looseTabs == [.search, .today])
        #expect(!MacRootView.sections.flatMap(\.tabs).contains(.search))
    }

    @Test("the sidebar's sections are AppTab's, not a copy")
    func sectionsAreTheSharedOnes() {
        #expect(MacRootView.sections.map(\.id) == AppTab.sections.map(\.id))
    }

    @Test("every selected Mac root has one stable acceptance identity")
    func selectedRootAcceptanceIdentities() {
        let roots = MacRootView.looseTabs + MacRootView.sections.flatMap(\.tabs)
        let identifiers = roots.map(\.selectedRootAccessibilityIdentifier)

        #expect(Set(identifiers).count == identifiers.count)
        #expect(identifiers.allSatisfy { $0.hasPrefix("gethog.root.") })
        #expect(Set(identifiers).count == identifiers.count)
    }

    /// The Mac shell's structural split matters only for roots that bring a
    /// second split at regular width. Dashboard is the important control: it
    /// owns navigation, but its landing is not nested.
    @Test("regular nested splits are exactly the six list-detail roots")
    func regularNestedSplitOwners() {
        let owners = Set(AppTab.allCases.filter(\.ownsRegularNestedSplit))

        #expect(owners == Set([
            AppTab.events,
            .sessions,
            .insights,
            .people,
            .errorTracking,
            .flags,
        ]))
        #expect(!AppTab.dashboards.ownsRegularNestedSplit)
    }

    @Test("restored regular split widths clamp to the product bounds")
    func regularSplitWidthClampsRestoredValues() {
        #expect(
            MacRegularListWidth.clamped(
                120,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 300
        )
        #expect(
            MacRegularListWidth.clamped(
                900,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 440
        )
        #expect(
            MacRegularListWidth.clamped(
                .nan,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 380
        )
        #expect(
            MacRegularListWidth.clamped(
                .nan,
                defaultWidth: 280,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 300
        )
        #expect(
            MacRegularListWidth.clamped(
                .infinity,
                defaultWidth: 480,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 440
        )
    }

    @Test("pointer and accessibility commits share the clamped width policy")
    func regularSplitPointerAndAccessibilityAdjustTheSameWidth() {
        let pointerWidth = MacRegularListWidth.dragged(
            380,
            translation: -40,
            defaultWidth: 380,
            minimumWidth: 300,
            maximumWidth: 440
        )
        let accessibilityWidth = MacRegularListWidth.adjusted(
            350,
            direction: .decrement,
            defaultWidth: 380,
            minimumWidth: 300,
            maximumWidth: 440
        )

        #expect(pointerWidth == 340)
        #expect(accessibilityWidth == 340)
        #expect(
            MacRegularListWidth.adjusted(
                300,
                direction: .decrement,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 300
        )
    }

    @Test("pointer drag starts from the rendered width after a malformed restore")
    func regularSplitPointerNormalizesOutOfRangeRestore() {
        #expect(
            MacRegularListWidth.dragged(
                900,
                translation: -20,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 420
        )
        #expect(
            MacRegularListWidth.dragged(
                120,
                translation: 20,
                defaultWidth: 380,
                minimumWidth: 300,
                maximumWidth: 440
            ) == 320
        )
    }

    @Test("regular split widths restore per destination without crossing windows")
    func regularSplitWidthsRestoreAndStaySceneScoped() {
        var firstWindow = MacRegularSplitWidthState(persistedValue: nil)
        let secondWindow = MacRegularSplitWidthState(persistedValue: nil)

        firstWindow.set(width: 412, for: .people)
        firstWindow.set(width: 355, for: .events)
        #expect(
            firstWindow.persistedValue == "events=355.0,people=412.0",
            "Scene restoration needs one deterministic encoding."
        )
        let restoredFirstWindow = MacRegularSplitWidthState(
            persistedValue: firstWindow.persistedValue
        )

        #expect(restoredFirstWindow.width(for: .people, defaultWidth: 380) == 412)
        #expect(restoredFirstWindow.width(for: .events, defaultWidth: 360) == 355)
        #expect(restoredFirstWindow.width(for: .sessions, defaultWidth: 380) == 380)
        #expect(secondWindow.width(for: .people, defaultWidth: 380) == 380)
        #expect(secondWindow.width(for: .events, defaultWidth: 360) == 360)

        var malformedRestore = MacRegularSplitWidthState(
            persistedValue: "people=not-a-number,unknown=400,events=355"
        )
        #expect(malformedRestore.width(for: .people, defaultWidth: 380) == 380)
        #expect(malformedRestore.width(for: .events, defaultWidth: 360) == 355)
        malformedRestore.set(width: .infinity, for: .people)
        #expect(malformedRestore.width(for: .people, defaultWidth: 380) == 380)
    }

    @Test("the regular split restores its bound divider width")
    func regularSplitRestoresDividerWidth() async throws {
        let recorder = MacRegularSplitWidthRecorder(width: 412)
        let root = MacRegularListDetailSplit(
            accessibilityIdentifier: "gethog.mac-product-divider.test",
            accessibilityLabel: "Test list width",
            minimumListWidth: 300,
            idealListWidth: 380,
            maximumListWidth: 440,
            preferredListWidth: Binding(
                get: { recorder.width },
                set: { recorder.width = $0 }
            )
        ) {
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    recorder.renderedListWidth = $0
                }
        } detail: {
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    recorder.renderedDetailWidth = $0
                }
        }
        let controller = NSHostingController(rootView: root.frame(width: 900, height: 600))
        controller.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        window.orderBack(nil)
        defer { window.close() }

        #expect(
            await waitForHostedRegularSplit(controller: controller, window: window) {
                abs(recorder.renderedListWidth - 412) <= 1
                    && recorder.renderedDetailWidth > 400
            },
            "The regular split did not restore its bound divider geometry: list=\(recorder.renderedListWidth), detail=\(recorder.renderedDetailWidth)."
        )

        #expect(recorder.width == 412)
    }

    @Test("the regular divider publishes its numeric slider contract")
    func regularSplitPublishesNumericAccessibilityContract() async throws {
        let recorder = MacRegularSplitWidthRecorder(width: 380)
        let root = MacRegularListDetailSplit(
            accessibilityIdentifier: "gethog.mac-product-divider.test",
            accessibilityLabel: "Test list width",
            minimumListWidth: 300,
            idealListWidth: 380,
            maximumListWidth: 440,
            preferredListWidth: Binding(
                get: { recorder.width },
                set: { recorder.width = $0 }
            )
        ) {
            Color.clear
        } detail: {
            Color.clear
        }
        let controller = NSHostingController(rootView: root.frame(width: 900, height: 600))
        controller.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        window.orderBack(nil)
        defer { window.close() }

        var sliders: [NSSlider] = []
        #expect(
            await waitForHostedRegularSplit(controller: controller, window: window) {
                sliders = self.descendantSliders(in: controller.view).filter {
                    $0.accessibilityIdentifier() == "gethog.mac-product-divider.test"
                }
                return sliders.count == 1
            },
            "The hosted regular split did not mount exactly one semantic divider slider."
        )
        let slider = try #require(sliders.first)

        #expect(slider.accessibilityRole() == .slider)
        #expect(numericAccessibilityValue(slider.accessibilityValue()) == 380)
        #expect(numericAccessibilityValue(slider.accessibilityMinValue()) == 300)
        #expect(numericAccessibilityValue(slider.accessibilityMaxValue()) == 440)
        #expect(slider.accessibilityPerformDecrement())
        #expect(recorder.width == 370)
        #expect(numericAccessibilityValue(slider.accessibilityValue()) == 370)
        #expect(slider.accessibilityValueDescription() == "370 points")
    }

    @Test("every grouped destination knows its one owning sidebar section")
    func sidebarSectionOwnershipComesFromTheSharedSections() {
        for section in AppTab.sections {
            for tab in section.tabs {
                #expect(tab.sidebarSectionID == section.id)
            }
        }
        #expect(AppTab.search.sidebarSectionID == nil)
        #expect(AppTab.settings.sidebarSectionID == nil)
    }

    @Test("opening a collapsed destination expands only its owning section")
    func openingDestinationReconcilesSidebarExpansion() {
        var expansion = MacSidebarExpansion(persistedValue: "Metrics,Issues")

        let reveal = expansion.reconcileOpening(.warehouse)

        #expect(reveal == .warehouse)
        #expect(expansion.expandedSectionIDs == ["Metrics", "Issues", "Data and tools"])
        #expect(expansion.persistedValue == "Metrics,Issues,Data and tools")
    }

    @Test("opening a loose destination preserves every expansion choice")
    func openingLooseDestinationPreservesSidebarExpansion() {
        var expansion = MacSidebarExpansion(persistedValue: "Users,Data and tools")

        let reveal = expansion.reconcileOpening(.search)

        #expect(reveal == .search)
        #expect(expansion.expandedSectionIDs == ["Data and tools", "Users"])
        #expect(expansion.persistedValue == "Users,Data and tools")
    }

    @Test("visible sidebar state always advertises Hide and hidden advertises Show")
    func sidebarCommandMatchesRenderedState() {
        #expect(MacSidebarPresentation.visible.commandTitle == "Hide Sidebar")
        #expect(MacSidebarPresentation.hidden.commandTitle == "Show Sidebar")
        #expect(MacSidebarPresentation.visible.toggled == .hidden)
        #expect(MacSidebarPresentation.hidden.toggled == .visible)
    }

    @Test("sidebar visibility cannot change adaptive navigation topology")
    func adaptiveWidthIsVisibilityIndependent() {
        let shellWidth: CGFloat = 900
        let adaptiveWidth = MacSidebarShellLayout.adaptiveDetailWidth(
            forShellWidth: shellWidth,
            preferredSidebarWidth: MacSidebarShellLayout.defaultWidth
        )

        #expect(adaptiveWidth == 679)
        #expect(MacWindowLayout.sizeClass(forContentWidth: adaptiveWidth) == .compact)
        #expect(
            MacSidebarShellLayout.sourceListWidth(
                presentation: .visible,
                preferredWidth: MacSidebarShellLayout.defaultWidth
            ) == MacSidebarShellLayout.defaultWidth
        )
        #expect(
            MacSidebarShellLayout.sourceListWidth(
                presentation: .hidden,
                preferredWidth: MacSidebarShellLayout.defaultWidth
            ) == 0
        )
        #expect(!MacSidebarShellLayout.isRevealable(sourceListWidth: 1))
        #expect(MacSidebarShellLayout.isRevealable(sourceListWidth: 190))
    }

    @Test("hidden shell reserves no source-list or separator width and keeps detail mounted")
    func hiddenSidebarGeometryIsActuallyZero() async throws {
        let recorder = MacSidebarShellGeometryRecorder()
        let controller = NSHostingController(
            rootView: MacSidebarShellGeometryProbe(recorder: recorder)
        )
        let contentSize = CGSize(width: 900, height: 600)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.alphaValue = 0.01
        window.makeKeyAndOrderFront(nil)
        controller.view.frame = NSRect(origin: .zero, size: contentSize)
        layoutSidebarShell(controller: controller, window: window)
        defer { window.close() }

        #expect(
            await waitForSidebarShellGeometry(
                pumpLayout: { layoutSidebarShell(controller: controller, window: window) }
            ) {
                recorder.detailWidth > 0 && recorder.sidebarWidth > 0
            },
            "The production shell never reported its visible child proposals."
        )
        #expect(recorder.sidebarWidth == MacSidebarShellLayout.defaultWidth)
        #expect(
            recorder.detailWidth
                == contentSize.width
                    - MacSidebarShellLayout.defaultWidth
                    - MacSidebarShellLayout.visibleSeparatorWidth,
            "The visible detail was not proposed the physical remainder."
        )
        let detailAppearances = recorder.detailAppearances

        recorder.presentation = .hidden
        #expect(
            await waitForSidebarShellGeometry(
                pumpLayout: { layoutSidebarShell(controller: controller, window: window) }
            ) {
                recorder.sidebarWidth <= 1
                    && abs(recorder.detailWidth - contentSize.width) <= 1
            },
            "The hidden production shell retained source-list or divider width."
        )
        #expect(
            MacSidebarShellLayout.separatorWidth(presentation: .hidden) == 0,
            "The hidden shell retained a divider hairline."
        )
        #expect(
            recorder.detailAppearances == detailAppearances,
            "Toggling the source list rebuilt the selected detail root."
        )
    }

    private func waitForSidebarShellGeometry(
        timeout: Duration = .seconds(2),
        pumpLayout: @escaping @MainActor () -> Void,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            pumpLayout()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        pumpLayout()
        return condition()
    }

    private func layoutSidebarShell(
        controller: NSHostingController<MacSidebarShellGeometryProbe>,
        window: NSWindow
    ) {
        controller.view.frame = window.contentView?.bounds ?? .zero
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.needsLayout = true
        controller.view.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
    }

    private func waitForHostedRegularSplit<Content: View>(
        timeout: Duration = .seconds(2),
        controller: NSHostingController<Content>,
        window: NSWindow,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            controller.view.frame = window.contentView?.bounds ?? .zero
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        controller.view.frame = window.contentView?.bounds ?? .zero
        return condition()
    }

    private func descendantSliders(in root: NSView) -> [NSSlider] {
        let current = (root as? NSSlider).map { [$0] } ?? []
        return current + root.subviews.flatMap(descendantSliders(in:))
    }

}

private func numericAccessibilityValue(_ value: Any?) -> Double? {
    (value as? NSNumber)?.doubleValue
}

@MainActor
@Observable
private final class MacRegularSplitWidthRecorder {
    var width: Double
    var renderedListWidth: CGFloat = 0
    var renderedDetailWidth: CGFloat = 0

    init(width: Double) {
        self.width = width
    }
}

@MainActor
@Observable
private final class MacSidebarShellGeometryRecorder {
    var presentation = MacSidebarPresentation.visible
    var preferredWidth = Double(MacSidebarShellLayout.defaultWidth)
    var sidebarWidth: CGFloat = 0
    var detailWidth: CGFloat = 0
    var detailAppearances = 0
}

private struct MacSidebarShellGeometryProbe: View {
    @Bindable var recorder: MacSidebarShellGeometryRecorder

    var body: some View {
        GeometryReader { shellProxy in
            let compact = MacWindowLayout.sizeClass(
                forContentWidth: MacSidebarShellLayout.adaptiveDetailWidth(
                    forShellWidth: shellProxy.size.width,
                    preferredSidebarWidth: CGFloat(recorder.preferredWidth)
                )
            ) == .compact

            MacSidebarShell(
                presentation: recorder.presentation,
                preferredSidebarWidth: $recorder.preferredWidth
            ) {
                Color.clear
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        recorder.sidebarWidth = $0
                    }
            } detail: {
                MacAdaptiveNavigationHost(tab: .events, compact: compact) {
                    Color.clear
                        .onAppear { recorder.detailAppearances += 1 }
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                            recorder.detailWidth = $0
                        }
                }
            }
        }
    }
}

@MainActor
@Suite("Compact Clickmap composition")
struct CompactClickmapCompositionTests {

    /// A compact Clickmap still owns one scroll view, but its initial viewport
    /// must answer the selected lens before asking someone to scroll past saved
    /// render navigation. This mounts the real screen and deterministic demo
    /// transport; the pixel assertion is about the rendered viewport, not an
    /// ordering constant or a copy of the production layout decision.
    @Test("selected depth outcome is fully visible before compact scrolling")
    func selectedDepthOutcomeIsInitiallyVisible() async throws {
        let model = MacAppModelFactory.makeModel(
            environment: [:],
            demoModeEnabled: true
        )
        await model.bootstrap()

        let root = NavigationStack {
            HeatmapsRoot()
        }
        .environment(model)
        .environment(
            \.horizontalSizeClass,
            MacWindowLayout.sizeClass(forContentWidth: 640)
        )

        let controller = NSHostingController(rootView: root)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setFrame(
            NSRect(x: 80, y: 80, width: 640, height: 480),
            display: false
        )
        window.orderBack(nil)
        defer { window.close() }

        // Load Vision's model before the clock starts; see
        // `ErrorTrackingCompositionTests.renderedSurface`.
        _ = try recognizedText(in: controller.view)

        var renderedText: [String] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            controller.view.layoutSubtreeIfNeeded()
            renderedText = try recognizedText(in: controller.view)
            if contains("No scroll-depth data", in: renderedText) { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(
            contains("No scroll-depth data", in: renderedText),
            "The compact initial viewport clipped the selected depth outcome title. OCR: \(renderedText)"
        )
        #expect(
            contains("No clicks were recorded in this period", in: renderedText),
            "The compact initial viewport clipped the selected depth outcome explanation. OCR: \(renderedText)"
        )
    }

    private func contains(_ text: String, in recognized: [String]) -> Bool {
        recognized.contains { $0.localizedCaseInsensitiveContains(text) }
    }

    private func recognizedText(in view: NSView) throws -> [String] {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return []
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return [] }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
    }
}

@Suite("Mac settings regrouping")
struct MacSettingsRegroupingTests {

    /// Losing a section in the regrouping would be silent — the pane it left
    /// simply gets shorter — so coverage is pinned as set equality.
    @Test("every settings section kept exactly one home")
    func everySectionHasOneHome() {
        let placed = MacSettingsPane.allCases.flatMap(\.sections)
        #expect(Set(placed) == Set(SettingsSectionID.allCases))
        #expect(placed.count == SettingsSectionID.allCases.count)
    }
}

@MainActor
@Suite("Focused command values")
struct FocusedCommandValueTests {

    /// The closures the focus surface carries are `@MainActor` and
    /// non-`Sendable` by design, so a plain main-actor box is what records
    /// their effect — a captured `var` would not survive strict concurrency.
    @MainActor
    private final class Recorder {
        var openedTabs: [AppTab] = []
        var didRun = false
    }
}
