---
name: GetHog website
description: A small railway station where you check PostHog before your train comes
colors:
  enamel: "#06616f"
  deep: "#043f49"
  night: "#06272d"
  sky: "#9fdad4"
  coral: "#f0532a"
  ember: "#b93a1c"
  outline: "#15181c"
  page: "#ffffff"
  ink: "#0c2328"
  soft: "#43595e"
  tint: "#e3f3f0"
typography:
  board:
    fontFamily: "Board, Arial Narrow, sans-serif"
    fontWeight: 800
  headline:
    fontFamily: "Overpass, Helvetica Neue, Arial, sans-serif"
    fontSize: "clamp(34px, 4.6vw, 60px)"
    fontWeight: 800
    lineHeight: 1.04
    letterSpacing: "-0.02em"
  lead:
    fontFamily: "Overpass, Helvetica Neue, Arial, sans-serif"
    fontSize: "clamp(20px, 1.9vw, 25px)"
    lineHeight: 1.42
  body:
    fontFamily: "Overpass, Helvetica Neue, Arial, sans-serif"
    fontSize: "18px"
    fontWeight: 400
    lineHeight: 1.55
rounded:
  control: "8px"
  sign: "10px"
  ticket: "14px"
components:
  button:
    backgroundColor: "{colors.coral}"
    textColor: "{colors.outline}"
    rounded: "{rounded.control}"
    padding: "15px 24px 12px"
  sign:
    backgroundColor: "{colors.enamel}"
    textColor: "{colors.page}"
    rounded: "{rounded.sign}"
---

# Design System: GetHog website

This covers the website in `docs/`. The app has its own `Theme` and
`SeriesPalette`.

## Overview

**The station.** The app is for the two minutes before your train comes, so the
site is a platform. Each part of a station says something true about the app:

- The split-flap board carries the headline and counts down two minutes.
- The train's windows show app screens, each with the time of day it suits.
- The direct line with no stops is the privacy promise: no GetHog server.
- Numbered platforms list the devices.
- The ticket is the last call to download. The route map is the footer.

Add something only if it is a thing you would find in a station and it says
something about the app.

## Colors

- Enamel, deep and night teal hold signs, dark bands and table headings.
- Sky is the calm background behind artwork.
- Coral is for things to press, route lines, trains and the platform edge. It
  never fills a whole section, because GetHog must not look like PostHog's own.
- Ember is for a status that is waiting, such as "In review".
- Text on coral is the dark outline color, not white, so it stays readable.
- Dark mode changes the page, text and rule colors. The artwork, signs and train
  keep theirs.

## Typography

Overpass descends from highway signs and sets everything except the flaps.
Sofia Sans Condensed appears only on the board and the train times, always in
the heaviest weight. Its file holds only capitals and digits.

Keep body text under about 640px wide. Labels above headings are not used.

## Layout

Content lines up with `--gutter`, up to 1280px wide. Guide pages use ruled rows
with the heading on the left and the text on the right.

- At 1000px the hero stacks and the navigation takes two rows.
- At 820px the other two-column sections stack.
- At 640px the board changes from 22 columns to 11.

## Elevation & Depth

Nothing casts a shadow. Depth comes from overlap: the board hangs in front of
the train, and the suitcase stands in front of the kiosk.

## Shapes

Objects have an even dark outline, 3 or 4px, like the drawings. Signs hang from
rods that must reach the canopy at every width.

## Components

- **Board:** letters are drawn with `data-l`, so the heading stays one plain
  sentence for search engines and screen readers.
- **Train:** scrolls sideways, with buttons for people who don't drag. The nose
  and the cars share one height, so their colored bands line up.
- **Tables:** scroll inside their own frame on phones.
- **Motion:** the flaps flip once on load, and again when the count changes. The
  train rolls in as you scroll. All of it stops with reduced motion.

## Do's and Don'ts

- Do keep app screens synthetic, from the demo project.
- Do say where GetHog falls short, as the comparison and "Where this line ends"
  do.
- Do reuse the hedgehog drawings, with the same outline and flat shading.
- Don't use PostHog's logo or its hedgehogs.
- Don't add gradients, glows, glass, or grids of identical cards.
- Don't put text over the drawn parts of a scene.
