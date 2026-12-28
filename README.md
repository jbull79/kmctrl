# KMctrl

A tiny native macOS app to **control other Macs' keyboard and mouse over the local
network** — one Mac drives one or more others, no cloud, no accounts. Split out from
[NetCatch](https://github.com/jbull79/netcatch)'s KVM feature into a focused standalone app.

Built for the case NetCatch was: bridging a **locked-down / MDM work Mac** to a personal
one. **Window mode needs no permissions** (works on a managed Mac), so you can drive the
other machine without admin rights.

## Download

**[⬇ KMctrl 1.2 — download the app](https://github.com/jbull79/kmctrl/releases/download/v1.2/KMctrl-1.2.zip)** · [all releases](https://github.com/jbull79/kmctrl/releases)

Unsigned, ad-hoc, **macOS 12 Monterey or later, Apple Silicon and Intel** (one universal app).
macOS quarantines downloaded unsigned apps — clear it (no admin needed on your own files):

```bash
xattr -dr com.apple.quarantine ~/Applications/KMctrl.app && open ~/Applications/KMctrl.app
```

If it still won't open, your MDM enforces Gatekeeper — build locally in Xcode instead.

## How it works

- **Discovery** — Bonjour (`_kmctrl._tcp`); peers appear automatically. The link is a raw TCP
  socket with kernel routing, so it works with a VPN up.
- **Ethernet first** — each Mac announces which of its addresses are Ethernet and which Wi-Fi, and
  a link uses Ethernet whenever both Macs have it. On Wi-Fi the menu-bar icon, Dock icon and
  window say so, and the session moves to Ethernet by itself once it's available. Needs
  1.1.2 on both Macs.
- **Security** — signed Curve25519 ECDH handshake → AES-GCM session, trust-on-first-use
  fingerprints (same core as NetCatch).
- **Control** — the controlling Mac captures input and streams relative mouse/keyboard
  events; the controlled Mac injects them with `CGEvent`. Driving several Macs, the
  controlling Mac keeps one session per Mac and drives one at a time.
  - **Window mode** (default) — click the capture area to start; press **⌃⌥⌘** to release.
    No Accessibility/Input Monitoring needed → works on a locked-down MDM Mac.
  - **Edge switch** — rest the pointer on a monitor edge next to the other Mac to switch, and
    push back across on the other Mac to return (Settings → Control). No permissions, so it
    works on an MDM Mac.
  - **Edge mode** — the same at the edge, with input captured by an event tap. Needs
    Accessibility + Input Monitoring (admin-grantable), so it's for non-MDM Macs.

## Features

- **More than two Macs** — drive several Macs from one. Each gets its own place in the
  arrangement (Settings → Control), and connecting to one doesn't drop another. Place two Macs'
  screens side by side and the pointer goes straight from one to the other without coming back
  first; the clipboard follows the keyboard. Screens can't be dropped over each other, and close
  ones snap flush. The Macs being driven need nothing new: 1.0.x works as one of several.

- **Clipboard follows control** — when you start controlling, your clipboard (text or image)
  is handed to the other Mac; when you release, its clipboard comes back. No polling.
- **Layout-independent typing** — the controlled Mac types what *your* keyboard layout
  produced, even if its own layout differs. ⌘/⌃ shortcuts stay keycode-based.
- **Media keys** — volume, brightness, play/pause, next/previous are forwarded. (macOS also
  applies volume/brightness locally on the controlling Mac; only an event tap could stop
  that, and MDM blocks those.)
- **Mouse speed** slider (0.25×–3×) on the controlling Mac.
- **⌃⌥⌘K re-grab** — start controlling again from any app while a session is open. ⌃⌥⌘
  alone still releases. Carbon hotkey: no permissions, works on MDM Macs.
- **Wake screen** — the remote display is woken when you start controlling, or on demand.
- **Update check** — once a day against GitHub releases (toggle in Settings → General).
- **Swipe-safe capture** — a Magic Mouse / trackpad system swipe no longer drops control.
- **Every edge next to a controlled Mac hands off** — not just the one you dropped it on. With the
  other Mac's screen above one monitor and beside another, both edges switch, and coming back
  through either side lands on the matching monitor. Dropped on the seam between two monitors, it
  sits *between* them: crossing the seam switches. The controlled Mac is sent the arrangement and
  shows it in Settings.
- **Auto-reconnect** — a lost link comes back by itself, until you click Disconnect. Ending the
  session from the controlled Mac stays ended.
- **The arrangement stays put** — it's saved against the monitor itself, not the display number
  macOS can change after sleep or a reconnect. While that monitor is unplugged, the other Mac sits
  beside the main display, and the saved arrangement returns with the monitor.
- **Logs from both Macs** — Settings → Diagnostics → Save Logs (or `open -g -b com.kmctrl.KMctrl
  kmctrl://logs`) writes this Mac's log, and each other Mac's over its open session, to
  `~/Library/Logs/KMctrl`. KMctrl's own log only; keystrokes and clipboard contents are never logged.
- **Remote windows (experimental, off by default)** — show one window from another Mac here and
  use it with this Mac's keyboard and mouse. Turn on **Settings → General → Experimental → Remote
  windows** on both Macs; on the Mac whose window you want, also turn on **Share windows with
  trusted Macs** and allow Screen Recording (macOS 12.3 or later there). Only Macs already trusted
  for control can view, and their clicks and typing reach only the shared window's app. Hardware
  H.264, shown as soon as it's decoded; on a slow link it drops frames rather than falling behind.
  Off, it changes nothing else.
- **Log on disk** — while diagnostics logging is on, KMctrl also writes its log to
  `~/Library/Logs/KMctrl/KMctrl.log` as it happens, so a crash or restart doesn't lose it. Keeps
  the last 24 hours, at most 20 MB. On by default; Settings → Diagnostics turns it off and deletes it.

## Use

Install KMctrl on **both** Macs.

1. On the Mac you want to **be controlled**: toggle **Allow this Mac to be controlled** on.
2. On the **controlling** Mac: pick the other Mac under *Control a device* → **Control** →
   **Start controlling**. Drive it with your keyboard/mouse; **⌃⌥⌘** releases.
3. To drive more Macs, click **Control** on each one too. Each connected Mac gets its own card.
   In **Settings → Control → Edge hand-off arrangement**, drag each Mac to where its screen sits
   on your desk. Put two side by side and the pointer goes straight from one to the other.
   Click a Mac there to see its edges; right-click to forget its place.

On macOS 12 the menu-bar item is a classic status item (SwiftUI's menu-bar extra needs 13); it
shows the same panel.

## Build

```sh
xcodebuild -scheme KMctrl -configuration Release build
xcodebuild -scheme KMctrl test          # unit tests (KMctrlTests)
```

Requires macOS 12+ (Xcode's SDK won't target anything older). The app is ad-hoc/self-signed (not notarized) — a downloaded copy is
quarantined, so clear it once: `xattr -dr com.apple.quarantine /Applications/KMctrl.app`,
or **System Settings → Privacy & Security → Open Anyway**.

`scripts/sign-local.sh` signs with a stable self-signed cert so TCC permissions persist
across rebuilds (no Apple Developer account needed).

## Status

1.2. The networking/crypto core started out vendored from NetCatch; KMctrl's logic (protocol,
hand-off geometry, key/media-key mapping, clipboard, transport, logs) is covered by
`KMctrlTests`. Design notes live in `docs/superpowers/specs`.

**Versions:** every Mac needs KMctrl 1.0 or later (control protocol v7). A Mac on an older
version is refused with a message asking to update it, rather than run with features missing.
Driving several Macs needs 1.1 on the controlling Mac only; the Macs being driven can stay on
1.0.x (a 1.1 controlled Mac also shows the other Macs in its Settings).
