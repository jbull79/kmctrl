# KMctrl 1.1 — more than two Macs, and macOS 12

Joe asked for multi-Mac support and the lowest macOS minimum that keeps every current feature.
Shipped in 1.1 (build 42), together with the listener hardening from the 1.0.2 security review
(LAN interfaces only, no all-addresses fallback).

## macOS minimum: 12.0

Xcode 27.2's macOS SDK refuses deployment targets below 12.0 (`SDKSettings.json`,
`MinimumDeploymentTarget`), so 12 Monterey is the floor with this toolchain. That covers
MacBook Pro / Air early 2015+, MacBook 2016+, iMac late 2015+, Mac mini 2014+, Mac Pro 2013+.
The release build is already universal (x86_64 + arm64), so Intel Macs need nothing else.

The 13-only APIs in use are replaced or put behind `#available`:

- `MenuBarExtra`, `windowResizability` and `menuBarExtraStyle` are scene modifiers, and
  `SceneBuilder` can't branch on availability. A `@main` launcher picks one of two `App`
  types at start: the current one on 13+, and on 12 the same windows plus an AppKit status
  item (`NSStatusItem` + `NSPopover`) hosting the same `MenuBarView`.
- `openWindow` (13): the menu's Open KMctrl uses the main window kept by `AppModel`; on 12,
  without one, it asks AppKit for a new window.
- `LabeledContent`, `formStyle(.grouped)` and `Font.system(_:design:weight:)` get 12-safe
  equivalents.

## More than two Macs

Each controlled Mac still has its own one-to-one session, so **nothing changes on the
controlled side and the protocol stays v7**: a 1.0.x Mac can be one of several.

- **`ControlHub`** (new) owns one `ControlHost` per controlled Mac, keyed by peer name. It
  makes capture exclusive (starting one ends any other), shares one "capturing" flag so no
  edge watcher fires while any Mac is being driven, and routes the hotkey, logs, clipboard and
  mouse speed.
- **Placement per Mac.** `AppSettings.placements[name]` holds each Mac's edge, monitor,
  offset and last-known screen. The old single placement becomes the first Mac's, so the
  existing setup carries over. A Mac with no placement yet gets a free spot that doesn't
  overlap the others.
- **Hops between Macs.** When two controlled Macs' screens touch in the arrangement, each one's
  return zones (already generic, up to 32) gain a zone on the side facing the other. A return
  through that zone makes the controller end capture on the first Mac and start it on the
  second at the matching place, without the pointer coming back first. `HandoffLayout`
  computes these as `hops`; their zones come after the portal zones, so `returnPortal(zone:)`
  is unchanged for the rest.
- **Arrangement editor.** Settings draws every placed Mac; each tile is dragged on its own.
  A drop onto another Mac's tile slides along the edge until clear (refused if there's no
  room), and one within 15 mm of another snaps flush so a hop forms
  (`PeerPlacement.snapped`). Click a tile to see its edges; right-click forgets a Mac's place.
  A Mac placed while its screen size was still a guess is moved clear when the real size
  arrives and would overlap.
- **Hops in edge mode.** Every session's event tap shares the "capturing" flag, so an idle tap
  never switches while another Mac is driven; and the Mac left on a hop still warps the pointer
  off its edge, so it can't switch straight back.
- **Controlled Mac's picture.** `ArrangementSnapshot.others` (optional) names the other
  controlled Macs' tiles; older Macs ignore it.
- **Clipboard.** Follows the keyboard across hops: the Mac left hands its clipboard back
  (accepted for a short grace even after another session became active), and it is passed on to
  the Mac now being driven.

## Not in this batch

Screens stacked off another controlled Mac's far side (only side by side along the
controller's monitors), and Windows/Linux.
