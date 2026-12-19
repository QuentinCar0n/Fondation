# What's New: reference patterns (2026-12-19)

How well-regarded apps present release notes, and what the Fondation sheet takes from them.
Research by web search and page reading only; no branding, names or images were copied. Where a
source could not be reached, that is said.

## Observed patterns

**Claude (claude.com/changelog, Claude Code weekly digest).** The web release notes moved to a
changelog page: entries grouped by date, newest first, each with a linked title, a one or two
sentence summary, small colored chips (Beta / GA, product, surface) and sometimes one screenshot.
An entry page has the screenshot as a hero, two short paragraphs and related links, no big call to
action. The weekly Claude Code digest is the most polished: a week title with a one-line summary,
three to five cards (title, version badge, one paragraph, a "learn more" link), one muted looping
video for the main change, then a dense "other wins" list. No reliable description of an in-app
announcement modal was found.
Sources: https://claude.com/changelog, https://claude.com/changelog/claude-for-ios-design-refresh,
https://code.claude.com/docs/en/whats-new/2026-w27

**Bevel (iOS health app).** Indexed screenshots show a dark "What's new" modal for a point release
(home customization) and a separate changelog screen with dated cards per version; buttons are
Continue / Get started / Done (descriptions of screenshots, images not seen). App Store notes for
big releases open with a short hook, list "This release includes:" (feature name plus one line),
mention a gradual rollout, then "Other fixes and improvements". Almost no emoji. No design write-up
of the sheet was found.
Sources: https://screensdesign.com/apps/bevel-health-performance/, https://releasebot.io/updates/bevel-health

**Apple.** The Human Interface Guidelines ask onboarding to be fast and optional, prefer tips in
context, never repeat a skipped flow at later launches, and keep it findable in a help, account or
settings area. The HIG has no dedicated "What's New" section. Journal introduces its key features
at first launch and ends on Continue. No source describing the Freeform or iWork welcome screens
was reachable; Apple does publish a "What's new in Keynote" page per version. The common open
source model of the Apple pattern (title, rows of image + title + subtitle, one primary action,
optional secondary action) remembers shown versions and falls back to the nearest declared version
for a patch release.
Sources: https://developer.apple.com/design/human-interface-guidelines/onboarding,
https://support.apple.com/guide/keynote/whats-new-in-keynote-141-tan700f60676/14.1/mac/1.0,
https://github.com/SvenTiigi/WhatsNewKit

**Others.** Raycast keeps a changelog inside its manual and a What's New entry in the app, written
around the user benefit. Linear uses compact entries with a header image and Feature / Improvement /
Fix labels. Nothing found for Things.

## What the Fondation sheet takes

1. Once per edition, after an update, never on a fresh install (onboarding introduces the app), and
   a patch release keeps the notes of its feature release (nearest edition at or below the version).
2. Big serif title with the version as a small indigo eyebrow, one-sentence subtitle, then one
   highlight with a picture, then rows grouped New / Improved / Fixed: icon left, bold title, one
   sentence in secondary color. Kind is shown by tile fill (solid, soft, neutral) rather than by
   more colors.
3. One primary Continue pinned at the bottom, a quiet close button; closing any way marks the
   edition seen. No rating or purchase asks inside.
4. Always reachable again: Settings > About on both platforms, Help > What's New on the Mac.
5. Plain user language from CHANGELOG.md; CI, packaging and license items stay out.
6. Accessibility: full Dynamic Type with scrolling (rows stack vertically at accessibility sizes,
   the hero shrinks and its text moves below), decorative art hidden from VoiceOver, each row read
   as one element with its deep link as an action, everything at once with Reduce Motion.
