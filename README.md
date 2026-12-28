# GetHog

![GetHog](docs/images/gethog-social-preview.png)

The PostHog companion I wanted on my phone. I built it over a weekend, and then
it got a little out of hand.

<a href="https://apps.apple.com/us/app/gethog/id6798921061">
  <img src="https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg" alt="Download GetHog on the App Store" height="52">
</a>

Free on the App Store for iPhone, iPad, Apple Watch, Apple Vision Pro, and Apple
TV. On a Mac with Apple silicon, the store installs the iPad version. The native
Mac app isn't in the store yet, but you can
[build it from source](DEVELOPMENT.md#building-the-mac-app). Every version needs
a 26 release of its system, such as iOS 26.

<p>
  <img src="docs/images/screenshot-today.png" width="24%" alt="Today: alerts, outdated SDKs, errors, and ingestion warnings that need attention, above the numbers you picked">
  <img src="docs/images/screenshot-dashboard.png" width="24%" alt="A saved dashboard with native line charts and a date range picker">
  <img src="docs/images/screenshot-error.png" width="24%" alt="An error issue with user, session, and occurrence counts, and buttons to resolve, suppress, or assign it">
  <img src="docs/images/screenshot-flag.png" width="24%" alt="A feature flag with its rollout percentage, on and off switch, and release conditions">
</p>

Screenshots are from the built-in demo, so everything in them is fictional.

> GetHog is an independent community project. It is not affiliated with,
> endorsed by, or maintained by PostHog.

## Why this exists

I wanted to check a dashboard, inspect a replay, or sanity-check a flag without
opening a laptop. The sensible answer was probably “use the website.” The
weekend-project answer was “build the native app I want to use myself,” and here
we are.

**Warning:** side projects may expand when exposed to SwiftUI, analytics APIs,
and the dangerous thought, “replay parsing can’t be *that* much work.”

> **Hey, PostHog folks:** if you like what I’ve built, feel free to give me a
> job. I’d also happily accept some PostHog credits 🙃

## What it can do

GetHog is a native SwiftUI app for iPhone and iPad, with Mac, Vision, TV, and
Watch shells in the same repository. Right now it can:

- Open on Today: firing alerts, new errors, health problems, and the numbers
  you picked.
- Browse saved dashboards and their supported insights.
- Inspect events, people, and sessions, including web-session replay.
- Triage errors and alerts, and read logs and traces.
- Review feature flags and experiments, and change a flag only after
  confirmation.
- Show your last saved data when PostHog can't be reached, and say how old it is.
- Connect to PostHog US Cloud, EU Cloud, or a self-hosted instance.

## Try it without an API key

Demo mode is built in. Its data is fictional and written by hand. Every run
gets the same data, and the UI tests and screenshots use it too. You can poke
around or work on the interface without a PostHog account or credential.

## Getting started

Install Xcode 26 or newer and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 or newer, then
generate the project:

```bash
brew install xcodegen
xcodegen generate
open GetHog.xcodeproj
```

Choose the `GetHog` scheme and an iPhone simulator, then run. The simulator
needs no signing team.

If you want to connect your account, create a PostHog
[personal API key](https://posthog.com/docs/api/personal-api-keys) with the
scopes shown during onboarding. GetHog stores the key in the device Keychain.
There is no GetHog backend.

The App Store version can also sign in with a PostHog Cloud account. A build
from source hides that button, because signing in needs a web domain tied to
the app's signing team.
[OAuth.local.xcconfig.example](Config/OAuth.local.xcconfig.example) lists what
that domain has to serve if you want to set one up.

See [DEVELOPMENT.md](DEVELOPMENT.md) for builds, tests, demo mode, and
credential handling.

## Architecture

```text
GetHogKit/          UI-free Swift package: auth, networking, API models,
                    insight rendering, and replay parsing
GetHogUI/           Cross-platform presentation primitives (theme, charts)
GetHog/Sources/     SwiftUI application, organized by product surface
GetHogMac/          Native Mac shell over the shared screens
GetHogVision/       Spatial catalog over the shared screens
GetHogTV/           Curated read-mostly shell for the living room
GetHogWatch/        Glanceable metrics, flags, health, and activity client
GetHogWidgets/      WidgetKit extension over the shared cache
GetHog/Resources/   Deterministic demo resources and bundled replay player
```

`project.yml` is the source of truth and `GetHog.xcodeproj` is generated. The
app keeps networking and decoding in `GetHogKit`, where they can be tested
without the UI. Widgets draw from the shared cache. On iPhone, iPad, Mac, and
Vision Pro they can also refresh it from your PostHog host; the Watch widgets
and the TV Top Shelf only read it.

## Project status

GetHog is available on the App Store and still moving quickly. If the app finds
an insight type it cannot draw yet, it tells you instead of making up a chart.

This is not a replacement for the PostHog web app. Some API surfaces are still
missing. A replay can only show what the original recording captured. Plenty
of analytics work is still better done on a laptop. [ROADMAP.md](ROADMAP.md)
lists the current gaps and what I want to tackle next.

## Contributing

Contributions are welcome and encouraged. If you’ve found GetHog useful,
please star the repo. It helps other people find it.

If you want to send a change, read [CONTRIBUTING.md](CONTRIBUTING.md),
[DEVELOPMENT.md](DEVELOPMENT.md), and the [Code of Conduct](CODE_OF_CONDUCT.md)
before opening a change. Please keep every example, fixture, screenshot, and
attachment synthetic and privacy-safe.

## License

GetHog is available under the [MIT License](LICENSE). See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for bundled dependencies.
