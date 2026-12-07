# CLAUDE.md — Backdrop

## What this is

Backdrop turns a Google Calendar into a **live Mac desktop wallpaper**: the
months are drawn behind the desktop icons, update within ~1 minute of any
change in Google Calendar, and a menu-bar slider picks how many months show
(1–12). Lives in `ai-slop/` (shared repo, public on GitHub Pages).

## How it works

- **Data:** Google's "Secret address in iCal format" (.ics link) — no OAuth,
  no Google Cloud project. The link is pasted into the app's
  *Set Google Calendar link…* dialog and stored in the **macOS Keychain**
  (generic password, service `local.backdrop.calendar`, account
  `calendarURLs`), **never in this folder** — the repo is public and that
  link grants read access to the calendar. Links saved by the first version
  in UserDefaults are migrated to the Keychain and wiped on launch. Other
  settings (theme, months, colour picks, hidden) are in UserDefaults. Last
  good download is cached at
  `~/Library/Application Support/Backdrop/last-calendar.json` (plain text).
- **Read-only by design:** the .ics link can't write. "+ Add event" (day
  popover) and the menu item open Google Calendar's
  `render?action=TEMPLATE&dates=…` page in the browser; the app then polls
  every 15 s for 5 min so the new event shows up fast. The app only opens
  `https://calendar.google.com` URLs sent from the page.
- **Hide:** ⌃⌥H system-wide (Carbon `RegisterEventHotKey` — no
  Accessibility permission needed) or the menu item; orders the windows out
  so the real wallpaper shows. Hidden state persists across restarts.
- **Themes:** auto, midnight, sunset, ocean, forest, graphite, paper, blush —
  token sets in `calendar.css` (`:root[data-theme=…]`), each with its own
  `--pal-1…6` calendar colours. The .ics feed carries no Google colours, so
  colours come from the theme unless overridden per calendar (click the
  legend dot in Interact mode → native colour picker; saved by calendar name).
  Browser demo accepts `?theme=sunset`.
- **App (`app/Backdrop.m`):** Objective-C menu-bar app (no Dock icon). One
  borderless window per screen at `kCGDesktopWindowLevel` (the wallpaper's
  layer), each holding a WKWebView that loads the bundled `index.html`.
  Polls the .ics links every 60 s + on wake; only pushes to the page when the
  SHA-256 of the downloaded text changes. "Interact" mode raises the windows
  just above the desktop-icon layer so clicks reach the page; it drops back
  when another app is activated, Done/Esc is pressed, or the menu toggles it.
- **Page (`index.html`, `calendar.css`, `calendar.js`):** draws the months.
  Parses .ics with ical.js 1.5.0 from jsDelivr (needs internet), expands
  repeating events only for the visible range, handles moved/cancelled
  occurrences, EXDATEs, multi-day all-day events and timezones. Small cells
  switch to coloured dots ("compact" mode). App → page API:
  `window.Backdrop.setData/setStatus/setView/setInteractive/setInsets`.
  Page → app messages via `webkit.messageHandlers.backdrop`
  (`ready`, `view`, `done`). Opened in a normal browser (e.g. GitHub Pages)
  it runs as a demo with sample events — that's what the Quagmire tile links to.

- **Visitor guide (`guide.html`):** standalone how-to page for people
  arriving from GitHub Pages (linked from the demo's banner). Visitors get
  the app by cloning the repo and running `build.sh` (needs Xcode Command
  Line Tools; a locally built app isn't quarantined, so no Gatekeeper
  warning). It quotes menu-item labels and the hide shortcut verbatim from
  `app/Backdrop.m`: **if you rename a menu item, change a setting, or move
  where data is stored, update the guide too.**

## Build / run

```
./build.sh                      # → build/Backdrop.app (build/ is gitignored)
open build/Backdrop.app
```

Testing without touching the real desktop:
`build/Backdrop.app/Contents/MacOS/Backdrop --snapshot out.png [--months N] [--interactive] [--ics file.ics] [--theme NAME]`
renders the page off-screen to a PNG and exits.

## Gotchas

- **Why Objective-C, not Swift:** this Mac's Command Line Tools have a
  duplicate `SwiftBridging` modulemap and a Swift build that doesn't match
  the installed SDKs, so `swiftc` can't import Cocoa. `clang` builds
  Objective-C fine. Don't switch to Swift unless the CLT has been reinstalled.
- "Open at login" uses `SMAppService.mainApp`, tied to the app's current
  path — moving `Backdrop.app` afterwards means re-ticking it.
- The build is ad-hoc signed, so after each rebuild macOS may ask once
  whether Backdrop may read its Keychain item — "Always Allow" is fine.
- Google's secret .ics feed can lag Google Calendar itself by a few minutes;
  that's Google's side, not the 60 s poll.
