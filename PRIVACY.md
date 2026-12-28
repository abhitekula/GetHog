# GetHog privacy policy

**Effective: December 24, 2026**

GetHog is a native client for PostHog on Apple devices, published by
Automorphism, LLC. It is an independent community project and is not
affiliated with, endorsed by, or maintained by PostHog. This policy describes
what the app does with data, which is short to describe because the app is
built not to have any of it.

## What GetHog collects

Nothing. GetHog has no backend, no analytics, no telemetry, no crash
reporting, no advertising, and no tracking of any kind. Automorphism, LLC
receives no data from the app — not your sign-in, not your API key, not your
analytics data, not even the fact that you installed it. The one web page
involved in signing in is described under "Signing in" below.

## Where your data goes

When you connect your own PostHog account, the app talks directly from your
device to the PostHog instance you chose — PostHog Cloud US, PostHog Cloud EU,
or your self-hosted deployment — over HTTPS. Nothing passes through anyone
else. What PostHog does with your account and its data is governed by your
agreement with PostHog, described in the
[PostHog privacy policy](https://posthog.com/privacy).

## Signing in

You can connect in one of two ways:

- **Sign in with PostHog Cloud.** The app opens PostHog's own sign-in page in
  a private browser window. You enter your password there, not in GetHog, and
  you choose which permissions to allow. PostHog then gives the app an access
  token.
- **A personal API key** that you create in PostHog and paste into the app.
  Self-hosted PostHog uses this way only.

The token or key is stored in your device's Keychain and is sent only to the
PostHog host you connected to. The one exception is yours to choose: "Send API
key to Apple Watch" in Settings copies a key from your iPhone to GetHog on your
own watch, through Apple's device-to-device connection, and the watch keeps it
in its Keychain. Revealing a stored API key in Settings can be
gated behind Face ID; the Face ID check happens entirely on the device, as it
always does. Signing out deletes the token or key from the Keychain along with
every cache the app has written.

PostHog Cloud sign-in ends by returning you to the app through a web address
at automorphism.app, the publisher's website. Your device normally hands that
address straight to GetHog without loading it. If it cannot, a plain "Return
to GetHog" page opens in the browser window instead. That page is hosted by
Cloudflare, which counts page visits for the website as a whole. The address
carries a one-time code from PostHog, which cannot be used without a matching
secret that GetHog keeps on your device and sends only to PostHog.

## Data kept on the device

To make screens fast and to render widgets, the app caches responses from
your PostHog instance on the device, including a small shared snapshot that
home screen widgets read. These caches exist only on your device, are
readable only by GetHog, and are deleted when you sign out.

## Demo mode

"Explore the demo" runs the app on fictional, hand-authored data bundled with
it. Demo mode makes no network requests and stores no credential.

## Children

GetHog is a professional tool for inspecting product analytics and is not
directed at children.

## Changes

If a future version of the app changes what this policy describes, the policy
will change with it in the same repository, where its full history is
public: <https://github.com/abhitekula/GetHog>.

## Contact

Questions about this policy can be raised as an issue at
<https://github.com/abhitekula/GetHog/issues>, or sent to
<support@automorphism.app>.
