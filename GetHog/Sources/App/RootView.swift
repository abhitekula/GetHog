import GetHogKit
import GetHogUI
import SwiftUI

@MainActor
enum IOSOpenDetailsAuthority {
    static func applyChange(
        from previous: FlagWriteScope?,
        to current: FlagWriteScope?,
        openDetails: OpenDetails
    ) {
        guard previous != current else { return }
        openDetails.reset()
    }
}

// `TabRootView`, `PresentedDetail` and `DetailSheetView` moved to
// `App/TabRootView.swift`: this file is iOS-only — `UIDevice`, the size class
// and `tabBarMinimizeBehavior` are all named below — and is excluded from the
// Mac target, which needs those three.


struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(NavPreferences.self) private var nav
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The front screen's refresh, for ⌘R from an iPad keyboard. The Mac's
    /// View ▸ Refresh menu item reads the same value.
    @FocusedValue(\.screenRefresh) private var screenRefresh

    /// The five area tabs, rather than the grouped sidebar layout.
    ///
    /// Narrow width, and also any short window: a Max-size iPhone in
    /// landscape is regular width but compact height, where the sidebar
    /// layout has no room for a sidebar and iOS flattens the first group's
    /// screens into the tab bar in place of the five areas.
    ///
    /// And any phone. An open iPhone Duo is regular in both directions, like
    /// an iPad, but iOS does not give a phone the sidebar or the top bar:
    /// measured on the Duo, the grouped layout came out as a side rail of
    /// seven Metrics screens and a "More" list holding the other thirty.
    /// The difference is the device class, not the size, so no size class
    /// can say it; it is read from the scene's own trait collection.
    private var usesAreaTabs: Bool {
        sizeClass == .compact || verticalSizeClass == .compact || isPhoneScene
    }
    #if os(iOS)
    @State private var isPhoneScene = false
    #else
    private let isPhoneScene = false
    #endif
    /// The tab, or in regular width the sidebar row, that is showing.
    @SceneStorage("rootSelection") private var selection: RootSelection = .area(.today)
    /// The screen the Search tab has pushed, if any, so a resize into regular
    /// width can hand it to the sidebar. The stack itself cannot be read back.
    @SceneStorage("searchPushedScreen") private var searchPushedScreen: AppTab?
    /// The search tab's stack. Heterogeneous — a screen result pushes an
    /// `AppTab`, the root it lands on then pushes its own issues, logs and
    /// traces into the same stack, and an object result pushes a dashboard or a
    /// flag — so no typed path can hold it.
    @State private var searchPath = NavigationPath()
    /// Held here rather than in the screens themselves: this view is the only
    /// thing in the tree that survives a size-class change intact.
    @State private var openDetails = OpenDetails()
    /// The optimistic state behind the survey and experiment writes, owned here
    /// so the list that opened a detail sheet and the sheet itself read one
    /// object across a size-class change.
    @State private var surveyLifecycle = SurveyLifecycleController()
    @State private var experimentLifecycle = ExperimentLifecycleController()
    @State private var hasAppliedDebugTab = false
    /// SwiftUI's own record of how the iPad sidebar has been rearranged.
    /// Regular width only; a new key because the groups changed.
    @AppStorage("sidebarCustomization.areas") private var sidebarCustomization = TabViewCustomization()
    /// Set only when a link could not do what it said. Success is silent; see
    /// `LinkNotice`.
    @State private var linkNotice: LinkNotice?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // Before anything under the root updates for the new width, so a
        // teardown's nil selection writes can be told from Back.
        openDetails.noteWidth(isCompact: sizeClass == .compact)
        return content
            #if os(iOS)
            .background { PhoneSceneReader(isPhone: $isPhoneScene) }
            #endif
    }

    /// The tab tree with the modifiers that configure it. Split from
    /// `content`'s chain, which as one expression came within the type
    /// checker's time limit on a clean build.
    private var readyTabs: some View {
        tabs
            .environment(openDetails)
            .environment(\.replayPositions, openDetails.replayPositions)
            .tabViewStyle(.sidebarAdaptable)
            // **Measured** on iPad Air 11-inch (M4), 820 x 1180, sidebar
            // open: this adds the system's own Edit button to the sidebar
            // header at (18, 36, 54.5, 36) - 18 buttons against 17 without
            // it. The control run kept the `customizationID`s and removed
            // only this line, and the button went away, which is what makes
            // the attribution causal rather than coincidental.
            //
            // **Measured** on iPhone 17, 402 x 874: nothing. No Edit, no
            // Customize, no Rearrange anywhere in the rendered tree, and a
            // 1.2s long press on a tab bar button surfaced no affordance
            // (183 elements before, 185 after). The API cannot be driven
            // into the compact bar programmatically either -
            // `TabCustomization.tabBarVisibility` is get-only. That is why
            // there is a Settings editor at all.
            // Regular width only, where there is a sidebar to arrange. The
            // binding, not the view tree, is what changes across the
            // boundary, so the single `TabView` stays single.
            .tabViewCustomization(usesAreaTabs ? nil : $sidebarCustomization)
            // The five tabs across the top; the grouped sidebar is one
            // tap away and sits beside the content when opened.
            .defaultAdaptableTabBarPlacement(.tabBar)
            // Gives the tab bar's height back to the data while reading down a
            // long list, which is most of what this app is. It restores itself
            // on the first upward scroll, so nothing becomes unreachable.
            .tabBarMinimizeBehavior(.onScrollDown)
            // Nothing typed into this app is a sentence by default: search
            // queries are event names, flag keys, emails and URLs, and
            // autocapitalisation was corrupting every one of them
            // (`zzzqqq` → `Zzzqqq` across all ~29 search fields, measured
            // live on both devices). The handful of true prose fields —
            // annotation text, experiment conclusions, saved-filter names —
            // opt back in with `.sentences` locally, which wins over this.
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            // On iPhone, Cmd-1..4 follow the user's four product tabs. On
            // iPad they remain the four authored primary commands; if the
            // system customization hides one, `open(_:)` routes it through
            // Search under the same effective compact policy. Settings
            // takes the platform-conventional comma rather than a fifth
            // number it would have to compete for.
            .keyboardActions(rootKeyboardActions)
    }

    /// Cmd-1 to 4 for the bar's areas, Cmd-comma for Settings, then the iPad
    /// extras. Typed and kept out of the view chain for the same reason.
    private var rootKeyboardActions: [KeyboardAction] {
        let areas: [KeyboardAction] = nav.barAreas.enumerated().map { index, area in
            // `KeyEquivalent` is expressible by a literal but not
            // convertible from a `Character`, and the digit here is
            // computed rather than written out.
            KeyboardAction(
                key: KeyEquivalent(Character("\(index + 1)")),
                title: area.title
            ) { select(area) }
        }
        let settings = KeyboardAction(key: ",", title: AppTab.settings.title) { open(.settings) }
        return areas + [settings] + iPadKeyboardActions
    }

    private var content: some View {
        Group {
            switch model.phase {
            case .loading:
                VStack(spacing: Theme.Space.m) {
                    BrandConnectingAccent()
                    ProgressView("Connecting…")
                        .controlSize(.large)
                }

            case .onboarding:
                OnboardingView()

            case .ready:
                readyTabs
                // Attached **here**, to the one view in the tree that a resize
                // never rebuilds, rather than inside the four screens that own
                // these details. See `presentedDetail`.
                //
                // The lifecycle controllers are injected before `.sheet` because
                // a presented view inherits the environment at the modifier site.
                // Attaching the sheet outside those injections would leave its
                // content without the required lifecycle controllers.
                .sheet(item: presentedDetail) { DetailSheetView(presented: $0) }
                .onAppear {
                    restorePushedTab()
                    // Cold launch: a quick action or a URL that started the app
                    // arrived before this body existed, so it is waiting rather
                    // than lost.
                    routePendingLinks()
                    #if DEBUG
                    // Last, not first. Both mailboxes above can navigate, and
                    // they are drained from storage shared with the widgets and
                    // the intent extension — so a target left over from an
                    // earlier run used to arrive *after* `GETHOG_TAB` had been
                    // honoured and quietly overrule it. An explicitly requested
                    // launch destination is the most specific instruction the
                    // process has; it now wins.
                    //
                    // Applied once: `@SceneStorage` would otherwise fight a user who
                    // switched tabs after launch.
                    if !hasAppliedDebugTab {
                        hasAppliedDebugTab = true
                        if let raw = DebugLaunch.initialTab {
                            if let area = AppArea(rawValue: raw), area != .today {
                                select(area)
                            } else if let tab = AppTab(rawValue: raw) {
                                open(tab)
                            }
                        }
                    }
                    #endif
                }
                .onReceive(NotificationCenter.default.publisher(for: LinkInbox.didChangeNotification)) { _ in
                    routePendingLinks()
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: IntentNavigationTarget.didChangeNotification
                    )
                ) { _ in
                    routePendingLinks()
                }
                // The notification above only ever arrives from inside this
                // process. An intent runs in one the system picked, so its
                // hand-off is a write to shared defaults and nothing more — the
                // only moment the app can notice is coming forward.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { routePendingLinks() }
                }
                .alert(
                    linkNotice?.title ?? "",
                    isPresented: Binding(
                        get: { linkNotice != nil },
                        set: { if !$0 { linkNotice = nil } }
                    ),
                    presenting: linkNotice
                ) { notice in
                    if let url = notice.webURL {
                        Button("Open in PostHog") { openURL(url) }
                    }
                    Button("OK", role: .cancel) {}
                } message: { notice in
                    Text(notice.message)
                }
                // Attached beside the link notice for the same reason it is: a
                // failed organization switch has no screen of its own to report
                // on, and the switcher that started it is a menu that has already
                // dismissed itself by the time the request comes back. Nothing
                // moved when this fires — the projects, the project and the
                // subtitle are all still the organization the user was in — so
                // the alert is the whole of the feedback and has to carry the
                // reason.
                .alert(
                    "Couldn't switch organization",
                    isPresented: Binding(
                        get: { model.organizationError != nil },
                        set: { if !$0 { model.organizationError = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.organizationError ?? "")
                }
                // A Max-size iPhone in landscape and an iPad in narrow
                // multitasking both cross the size-class boundary while running,
                // which moves a destination between the sidebar and the index.
                .onChange(of: usesAreaTabs) { _, _ in restorePushedTab() }
                .onChange(of: searchPath.isEmpty) { _, isEmpty in
                    if isEmpty { searchPushedScreen = nil }
                }
                .task(id: model.authSessionID) { await settleFourthTab() }
                // **Outermost, and that is load-bearing.** Both the tab tree and
                // the `.sheet` above have to see these, and only a modifier that
                // encloses the sheet supplies it — see the note on `.sheet`, which
                // records the crash that established this. Placing them here means
                // the survey list and the survey sheet read one object, so a
                // survey stopped in the sheet cannot leave the row behind it
                // reading "Running".
                .environment(surveyLifecycle)
                .environment(experimentLifecycle)
            }
        }
        .onChange(of: model.flagWriteScope) { previousScope, currentScope in
            // This observer must outlive the ready subtree: sign-out clears the
            // authenticated scope and replaces that subtree in one actor turn.
            // Keeping it above the phase switch guarantees authentication-bound
            // detail stores are invalidated even when no ready screen remains.
            IOSOpenDetailsAuthority.applyChange(
                from: previousScope,
                to: currentScope,
                openDetails: openDetails
            )
        }
        .onChange(of: model.authSessionID) { previous, current in
            // Sign-out: the next sign-in chooses its fourth tab again.
            if previous != nil, current == nil { nav.reset() }
        }
        .onChange(of: model.projectID) { _, id in
            // The dynamic quick actions name objects in one project, so they
            // have to be rebuilt whenever that project changes.
            QuickActions.refresh(projectID: id)
        }
    }


    // MARK: - Structure

    /// One `TabView` across both widths.
    ///
    /// Compact width has the five area tabs. Regular width has what iPadOS
    /// draws as both the top bar and the sidebar: Today, then each group of
    /// screens, then Search. The groups for Metrics, Users and the fourth set
    /// are the three middle items across the top, so the top bar reads the
    /// same five; the other set and Data and tools wait in the sidebar.
    /// Today and Search are the same tab at both widths, so they keep their
    /// state when a window crosses the boundary; each group's screen is kept
    /// by `NavPreferences` and restored on the other side.
    private var tabs: some View {
        TabView(selection: tabSelection) {
            if usesAreaTabs {
                ForEach(nav.barAreas, id: \.self) { area in
                    areaTab(area)
                }
            } else {
                areaTab(.today)
                ForEach(ScreenIndexSections.orderedSections(fourth: nav.fourth)) { section in
                    TabSection(section.title) {
                        screenTabs(section.tabs)
                    }
                    .customizationID("section.\(section.title)")
                    .defaultVisibility(
                        nav.barAreas.contains { $0.title == section.title } ? .automatic : .hidden,
                        for: .tabBar
                    )
                }
                areaTab(.search)
                ForEach(AppTab.utility, id: \.self) { tab in
                    Tab(tab.title, systemImage: tab.systemImage, value: RootSelection.screen(tab)) {
                        screenHost(tab)
                    }
                    .customizationID(tab.rawValue)
                    .defaultVisibility(.hidden, for: .tabBar)
                }
            }
        }
    }

    private func areaTab(_ area: AppArea) -> some TabContent<RootSelection> {
        Tab(area.title, systemImage: area.systemImage, value: RootSelection.area(area)) {
            areaHost(area)
        }
        .customizationID("area.\(area.rawValue)")
    }

    @TabContentBuilder<RootSelection>
    private func screenTabs(_ tabs: [AppTab]) -> some TabContent<RootSelection> {
        ForEach(tabs, id: \.self) { tab in
            Tab(tab.title, systemImage: tab.systemImage, value: RootSelection.screen(tab)) {
                screenHost(tab)
            }
            .customizationID(tab.rawValue)
        }
    }

    /// A sidebar screen in regular width. Its group's other screens are in
    /// the title menu as well as the sidebar, so the top bar alone reaches
    /// them.
    @ViewBuilder
    private func screenHost(_ tab: AppTab) -> some View {
        if let area = AppArea.home(of: tab) {
            container(for: tab)
                .environment(\.areaScreenMenu, AreaScreenMenu(area: area, current: tab))
                .environment(\.showAreaScreen) { next in
                    nav.show(next, in: area)
                    selection = .screen(next)
                }
        } else {
            container(for: tab)
        }
    }

    /// An area's tab: the screen it last showed, in its own navigation, with
    /// the area's other screens in the title menu.
    @ViewBuilder
    private func areaHost(_ area: AppArea) -> some View {
        if area == .search {
            searchStack
        } else {
            let screen = nav.screen(in: area)
            container(for: screen)
                .id(screen)
                .environment(\.areaScreenMenu, AreaScreenMenu(area: area, current: screen))
                .environment(\.showAreaScreen) { tab in nav.show(tab, in: area) }
        }
    }

    private var searchStack: some View {
        NavigationStack(path: $searchPath) {
            ProjectSearchView()
                .navigationDestination(for: AppTab.self) { tab in
                    TabRootView(tab: tab)
                        .onAppear { searchPushedScreen = tab }
                }
                // Where a link lands. Registered on this stack rather than a
                // stack of its own because a link and a search result open
                // the same objects, and two stacks would mean two back
                // buttons that behave differently for the same dashboard.
                .navigationDestination(for: PostHogLink.self) { LinkDestinationView(link: $0) }
        }
        .environment(\.openIndexedScreen) { tab in open(tab) }
        .environment(\.usesAreaTabs, usesAreaTabs)
    }

    /// The stack a screen navigates in.
    ///
    /// Ownership sits here rather than in the roots because a root that carried
    /// its own stack would draw a redundant navigation bar when content pushed.
    /// A root that owns a split in regular width applies the title menu inside
    /// it; here it goes on the stack's root.
    private func container(for tab: AppTab) -> some View {
        // The environment's default is the area tabs, and only the Search
        // stack used to say otherwise. Dashboards decides from it whether the
        // stack it sits in is the area's or its own: left at the default on
        // an iPad's grouped sidebar it drew in no stack at all.
        hostedScreen(for: tab)
            .environment(\.usesAreaTabs, usesAreaTabs)
    }

    @ViewBuilder
    private func hostedScreen(for tab: AppTab) -> some View {
        // Dashboards' regular-width layout is a plain stack, so in the area
        // tabs it shares the area's stack instead of swapping to its own. The
        // swap is what lost an open dashboard when an iPhone Duo unfolded:
        // tearing down the compact stack wrote nil into its selection.
        if tab.ownsNavigationContainer(compact: sizeClass == .compact),
           !(tab == .dashboards && usesAreaTabs) {
            TabRootView(tab: tab)
                // A split's detail column states the empty or failed outcome;
                // its list column must not say it a second time. Each detail
                // pane turns this back off for itself.
                .environment(\.suppressesFullStates, tab.ownsRegularNestedSplit)
                // iPadOS insets a split below the floating tab bar and paints
                // nothing in the gap, so the window's white showed there.
                .background(Theme.pageBackground)
        } else {
            NavigationStack {
                TabRootView(tab: tab)
                    .areaTitleMenu()
            }
        }
    }

    // MARK: - Sheet details

    /// The sheet the showing screen has open, if that screen shows sheets.
    ///
    /// **Why this is here and not in the four screens.** Everything else a
    /// secondary screen opens is a *push*, and a push can be driven from inside
    /// the screen: `navigationDestination(item:)` reads `OpenDetails`, and when
    /// the size class swaps hosts the destination is simply rebuilt from the
    /// value on the other side. A sheet cannot be driven that way, and two
    /// nested presentation would clear its state when the host sheet is
    /// dismissed during a size-class transition.
    ///
    /// Both failures are the same fact — a sheet's teardown is indistinguishable
    /// from a user dismissing it, and the teardown happens on a beat the screen
    /// does not control. So the presentation moves to the one place a resize
    /// never tears down. `RootView` straddles the boundary; only the *content*
    /// of its `TabView` changes shape when the size class does. Nothing dismisses
    /// this sheet but a user, and a user's dismissal is the only `nil` it writes.
    ///
    /// Keyed on `selectedTab` because that is what names the showing screen at
    /// both widths — the sidebar selects it in regular width and the search
    /// stack's destination sets it in compact. Navigating away therefore closes
    /// the sheet without clearing it, and coming back re-presents it. That is
    /// the same promise every pushing screen makes — `OpenDetails` is what
    /// a screen *has open*, and a screen you return to is where you left it —
    /// and it is reachable only by a link arriving from outside, since a sheet
    /// covers the app and there is nothing else to tap while one is up.
    ///
    /// A read, and only a read: no `onChange` clears this. Every clearing path
    /// that ran off something other than the user's own dismissal is what broke
    /// the two attempts above.
    private var presentedDetail: Binding<PresentedDetail?> {
        Binding(
            get: {
                guard shownScreen.presentsDetailAsSheet,
                      let detail = openDetails[shownScreen]
                else { return nil }
                return PresentedDetail(tab: shownScreen, detail: detail)
            },
            set: { newValue in
                // `.sheet(item:)` only ever writes `nil` here, and it means the
                // user dismissed it. Cleared across all four rather than for
                // `selectedTab` alone: the write can land after the selection
                // has already moved on, and clearing the tab that happens to be
                // showing *then* would leave the dismissed screen's detail set
                // and reopen its sheet the moment it came back.
                guard newValue == nil else { return }
                for tab in AppTab.allCases where tab.presentsDetailAsSheet {
                    openDetails[tab] = nil
                }
            }
        )
    }

    // MARK: - Selection

    /// The screen on show, whichever tab or row holds it.
    private var shownScreen: AppTab {
        switch selection {
        case .area(.search): searchPushedScreen ?? .search
        case .area(let area): nav.screen(in: area)
        case .screen(let tab): tab
        }
    }

    /// Each width reads the selection in its own terms: compact has only the
    /// five tabs, so a sidebar screen reads as its area (or as Search when its
    /// area is not in the bar); regular has no area tabs for the groups, so
    /// an area reads as the screen it last showed.
    private var tabSelection: Binding<RootSelection> {
        Binding(
            get: {
                switch (usesAreaTabs, selection) {
                case (true, .screen(let tab)):
                    if let area = AppArea.home(of: tab), nav.barAreas.contains(area) { return .area(area) }
                    return .area(.search)
                case (false, .area(let area)) where area.hasScreenMenu:
                    return .screen(nav.screen(in: area))
                default:
                    return selection
                }
            },
            set: { newValue in
                if case .screen(let tab) = newValue, let area = AppArea.home(of: tab) {
                    nav.show(tab, in: area)
                }
                selection = newValue
            }
        )
    }

    /// ⌘F and ⌘R, the two an iPad keyboard user reaches for first. The Mac
    /// owns both through its menu bar, so they stay off it here.
    private var iPadKeyboardActions: [KeyboardAction] {
        #if os(iOS)
        var actions = [KeyboardAction(key: "f", title: "Search") { open(.search) }]
        if let screenRefresh {
            actions.append(KeyboardAction(key: "r", title: "Refresh") { Task { await screenRefresh() } })
        }
        return actions
        #else
        return []
        #endif
    }

    private func select(_ area: AppArea) {
        if area == .search { searchPath = NavigationPath() }
        selection = .area(area)
    }

    /// Goes to a screen: its area's tab when that area is in the bar, its
    /// sidebar row in regular width, and otherwise a push inside Search.
    private func open(_ tab: AppTab) {
        if tab == .search {
            select(.search)
            return
        }
        if let area = AppArea.home(of: tab), nav.barAreas.contains(area) {
            nav.show(tab, in: area)
            selection = .area(area)
        } else if !usesAreaTabs {
            selection = .screen(tab)
        } else {
            var path = NavigationPath()
            path.append(tab)
            searchPath = path
            searchPushedScreen = tab
            selection = .area(.search)
        }
    }

    /// The fourth tab, chosen once per sign-in: Releases when the project
    /// already ships behind a flag or an experiment, Issues otherwise.
    private func settleFourthTab() async {
        guard !nav.fourthIsSettled, let client = model.client, let projectID = model.projectID else { return }
        async let flags = Self.isEmpty(client, PostHogAPI.featureFlags(projectID: projectID, limit: 1), as: FeatureFlag.self)
        async let experiments = Self.isEmpty(client, PostHogAPI.experiments(projectID: projectID, limit: 1), as: Experiment.self)
        let (noFlags, noExperiments) = await (flags, experiments)
        guard let noFlags, let noExperiments, !Task.isCancelled else { return }
        nav.settleFourth(projectHasReleases: !noFlags || !noExperiments)
    }

    /// Whether a list is empty, or nil when PostHog could not say.
    nonisolated private static func isEmpty<T: Decodable & Sendable>(
        _ client: PostHogClient,
        _ endpoint: Endpoint,
        as _: T.Type
    ) async -> Bool? {
        guard let page: Page<T> = try? await client.send(endpoint) else { return nil }
        return page.results.isEmpty
    }

    // MARK: - Links

    /// Drains everything waiting to be navigated to.
    ///
    /// Both mailboxes, because an intent that opens the app and a tapped link
    /// are the same request as far as this view is concerned: go somewhere.
    private func routePendingLinks() {
        // The Control Center dashboard button writes this and, until now,
        // nothing read it. Its intent sets `openAppWhenRun`, so the app came to
        // the front and stopped — on whatever screen you happened to leave it.
        // Pressing a control labelled with a *metric* and landing on Settings is
        // the control silently failing at the only job it has.
        //
        // The landing is the dashboard the metric was read from, and it stays
        // that way now that `.insight` opens in the app.
        //
        // The old reasoning here was that this app had no screen for a lone
        // insight, so a dashboard was the deepest it could go. That reason is
        // gone — `InsightsRoot` and `SavedInsightDetailView` exist and
        // `PostHogLink.insight.opensInApp` is now true — but the destination is
        // unchanged, for a reason that was always the better one and was
        // previously hidden behind the limitation:
        //
        // `SharedSnapshot.Metric` records the *dashboard* id at write time
        // because that is what the widget's writer had in hand; it has never
        // carried an insight id, and it still doesn't. Routing to an insight
        // would mean inventing one from the metric's title, which is a guess.
        // A control labelled with a metric landing on the dashboard that
        // contains it is honest; landing on some other project object that
        // happens to share a name is not.
        //
        // Falls back to the dashboards home whenever the id is unknown — a
        // snapshot written by an older build, or a metric that has since left
        // the dashboard. Landing one level up is the correct degradation; a
        // guess would not be.
        //
        // Consumed either way, so a stale request cannot redirect a later launch
        // the user began somewhere else.
        if let pending = SharedSnapshotStore.shared.pendingOpen() {
            SharedSnapshotStore.shared.clearPendingOpen()
            let snapshot = SharedSnapshotStore.shared.loadOrNil()
            if let metricID = pending.metricID,
               let dashboardID = snapshot?.metric(id: metricID)?.dashboardID,
               let projectID = snapshot?.projectID {
                // Carried with its project: the snapshot names the project the
                // dashboard id was read in, and `open(_:)` refuses rather than
                // showing another project's dashboard under the same number.
                open(PostHogLinkTarget(projectID: projectID, link: .dashboard(id: dashboardID)))
            } else {
                open(.dashboards)
            }
        }

        if let target = IntentNavigationTarget.consume() {
            if let staged = target.stagedQuery {
                LinkInbox.stage(query: staged.term, for: staged.tab)
            }
            open(target.linkTarget)
        }
        if let url = LinkInbox.consume() {
            guard let target = PostHogLinkParser.parse(url) else {
                linkNotice = .unrecognised(url)
                return
            }
            open(target)
        }
    }

    /// Goes where a link points, or explains why it can't.
    ///
    /// The project is settled before the object, and a project this key cannot
    /// see stops the whole thing. Resolving an object ID against a different
    /// project would draw unrelated data, so the project switcher is available
    /// on every screen.
    ///
    /// A *successful* switch says nothing. The project's name is the navigation
    /// subtitle of every screen in this app, so an alert announcing it would
    /// interrupt the user to repeat what the screen behind the alert already
    /// says.
    private func open(_ target: PostHogLinkTarget) {
        if let projectID = target.projectID, case .inaccessible = model.selectProject(id: projectID) {
            linkNotice = .inaccessibleProject(id: projectID)
            return
        }

        switch target.link {
        case .screen(let tab):
            open(tab)
        default:
            guard target.link.opensInApp else {
                linkNotice = .noScreen(
                    link: target.link,
                    webURL: target.link.webPath.flatMap(model.webURL(path:))
                )
                return
            }
            selection = .area(.search)
            // Replaces rather than stacks, for the same reason `⌘,` does: a link
            // has to arrive at its destination from wherever the app was, not
            // behind whatever was already pushed.
            var path = NavigationPath()
            path.append(target.link)
            searchPath = path
        }
    }


    /// Carries the showing screen across a size-class change: a sidebar row
    /// becomes its area's tab or a push inside Search, and a screen pushed in
    /// Search becomes its sidebar row.
    private func restorePushedTab() {
        if usesAreaTabs {
            guard case .screen(let tab) = selection else { return }
            open(tab)
        } else if selection == .area(.search), let pushed = searchPushedScreen,
                  !nav.isInBar(pushed), searchPath.count == 1 {
            searchPath = NavigationPath()
            selection = .screen(pushed)
        }
    }
}

#if os(iOS)
/// Reports whether the scene this view sits in is a phone's, from the view's
/// own trait collection: the one question about a layout that only the device
/// class answers (see `RootView.usesAreaTabs`). Invisible and inert.
private struct PhoneSceneReader: UIViewRepresentable {
    @Binding var isPhone: Bool

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.report = { phone in
            if isPhone != phone { isPhone = phone }
        }
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {}

    final class ReaderView: UIView {
        var report: ((Bool) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            let phone = traitCollection.userInterfaceIdiom == .phone
            DispatchQueue.main.async { [weak self] in self?.report?(phone) }
        }
    }
}
#endif
