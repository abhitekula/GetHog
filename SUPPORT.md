# GetHog support

GetHog is a native client for checking PostHog on Apple devices: dashboards,
events, sessions and replay, errors, feature flags, and more. It is an
independent community project, not affiliated with or endorsed by PostHog.

## Getting help

- **Bugs and feature requests** — open an issue at
  <https://github.com/abhitekula/GetHog/issues>. Please include what you
  expected, what happened, and your device and system version. **Never include
  your PostHog API key**, and check screenshots for real project data before
  attaching them.
- **Questions about the app** — the [README](README.md) covers what the app
  does and how to connect; [DEVELOPMENT.md](DEVELOPMENT.md) covers building it
  yourself.
- **Email** — <support@automorphism.app>, for anything that does not fit a
  public issue.

## Common questions

**How do I connect my PostHog account?**
With PostHog Cloud in the US or EU, choose "Sign in with PostHog" and approve
the permissions on PostHog's own page. A personal API key works too, and
self-hosted PostHog always uses one. Apple TV and builds from source also use a
key.

**Where do I get an API key?**
Create a PostHog [personal API key](https://posthog.com/docs/api/personal-api-keys)
with the scopes listed in the app's onboarding. GetHog stores it in your
device's Keychain and talks only to the PostHog host you choose.

**Can I try the app without a PostHog account?**
Yes — "Explore the demo" on the welcome screen runs the whole app on bundled
fictional data, with no account and no network requests.

**A screen says it is missing a scope.**
The screen names the scope it needs. If you use a personal API key, add the
scope to it in PostHog's settings, then pull to refresh. If you signed in with
PostHog Cloud, choose "Grant full access" under Settings and allow it there.

**Something in PostHog isn't shown in the app.**
GetHog is deliberately narrow and honest about surfaces it does not yet
render; [ROADMAP.md](ROADMAP.md) tracks current limits and directions.

## Privacy

The app collects nothing and has no backend; see the
[privacy policy](PRIVACY.md).
