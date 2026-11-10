# KMctrl — remote windows (design notes)

Date: 2026-11-10. Status: **parked**. Documentation only; no implementation on this branch yet.

## Idea

Show one app's window from one Mac on the other Mac's screen, as if it were a local window.
All processing stays on the Mac that runs the app; the other Mac only displays a video of the
window and sends mouse and keyboard input back.

Terms used below:

- **Source**: the Mac that runs the app. It captures the window, encodes video and replays
  input.
- **Viewer**: the Mac that shows the window. It decodes video and captures input inside its
  own window, the same way window mode does today.

## Direction and permissions

The design is **symmetric**. The same code runs on both Macs, and neither side has a
hard-coded role. Which directions work depends only on which Mac can grant the source-side
permissions.

| Role   | Needs                        | Why                                                        |
|--------|------------------------------|------------------------------------------------------------|
| Source | Screen Recording             | ScreenCaptureKit window capture                            |
| Source | Accessibility                | Replay input; raise, focus, resize and read the app via AX |
| Viewer | Nothing                      | Decodes video; captures input only inside its own window   |

On Joe's pair:

- **Home → work** (home app shown on the work Mac) works. The source is the personal Mac,
  where Joe grants the permissions. The viewer is the MDM-managed work Mac, which needs no
  permissions, just like window mode.
- **Work → home** (work app shown on the home Mac) is not available. The work Mac would be
  the source, and its Screen Recording and Accessibility permissions are controlled by the
  organisation's MDM.

On two unmanaged Macs, both directions work with the same code.

**Rules**:

- KMctrl never tries to work around a missing permission. If the source can't grant Screen
  Recording or Accessibility, the feature is unavailable on that Mac, and the UI says why.
- A Mac shares windows only when its user has turned on **Allow this Mac to share windows**.
  It is off by default and separate from *Allow this Mac to be controlled*.
- Even where the reverse direction works technically, showing work content on a personal
  device can breach company policy. That is the user's decision, not the app's. The source
  shows a clear indicator while any window is being shared.

## How it works

### Capture and encode (source)

- **Capture**: ScreenCaptureKit (`SCStream`) captures the shared window.
  - For a single window, use `SCContentFilter(desktopIndependentWindow:)`. It captures even
    when other windows cover the shared one, but not when it is minimised.
  - `minimumFrameInterval` is 1/60 s and `queueDepth` is small. `showsCursor = false`
    because the viewer draws its own cursor.
- **Encode**: VideoToolbox HEVC, with H.264 as fallback.
  - Use real-time mode and the low-latency rate controller.
  - Cap the bitrate at roughly 30 Mbps, and send keyframes only on request (new viewer,
    loss).
  - An unchanged window produces almost no frames, so idle cost is close to zero.
- **Backpressure**: keep only the newest frame. Never queue stale video behind a slow link.

### Transport

- **Own connection**: video uses its own TCP connection, with a new session kind
  (`SessionKind.window`) on the existing signed handshake. It never shares the control link,
  because a large video frame must not delay input (head-of-line blocking).
- **Encryption**: each frame is sealed with AES-GCM under the session key, like every other
  link today. Window contents never travel in clear text.
- **Framing**: a length prefix, then a sealed payload: a small header (window id, frame
  number, size, keyframe flag) followed by the NAL units.
- **Reconnect**: same rules as the control link from 0.8.22. A lost stream comes back on its
  own, and the viewer asks for a keyframe on reconnect.

### Display (viewer)

- **Decode**: `VTDecompressionSession` → `AVSampleBufferDisplayLayer` in a plain `NSWindow`.
- **Window**: it carries the source app's name and window title, and is marked as remote
  (a badge or tint) so it is never mistaken for a local window.
- **Retina**: the frame's pixel size and the source's backing scale factor travel with each
  keyframe, so the viewer can show the window at its true point size.

### Input (viewer → source)

- **Capture**: mouse, scroll and key events inside the remote window are captured locally,
  as window mode does now. No permissions are needed on the viewer.
- **Mapping**: viewer points are mapped to the source window's global position using
  `source point = window origin + viewer point × scale`. This is a pure function and gets
  unit tests for Retina, multiple displays and windows partly off-screen.
- **Focus first**: before replaying input, the source activates the app and raises the
  window through AX (`kAXRaiseAction`). Input goes to screen positions (`CGEvent` on
  `.cghidEventTap`, as `ControlInjector` does), so the window has to be frontmost.
- **Typing**: keyboard input reuses the existing layout-independent typing path.
- **Cursor**: the source sends cursor-shape changes, and the viewer sets the matching
  `NSCursor`.

### Window management

- **Resize**: resizing the viewer window sets the source window's size through AX
  (`kAXSizeAttribute`). The next keyframe then carries the new size.
- **Close**: closing the viewer window stops sharing. It never closes the real window.
- **Picker**: the viewer lists the windows the source offers.
  - The list is sent only after the session is authenticated, because window titles can be
    sensitive.
  - KMctrl's own windows are never offered.
  - The source can exclude apps, such as password managers.

## Known hard parts

1. **Menu bar**: the app's menus live on the source's menu bar, not in its window.
   - Plan: read the app's `AXMenuBar`, send its structure, and rebuild it as the viewer's
     main menu while the remote window is key. Choosing an item invokes `AXPress` on the
     source.
   - Until then, only keyboard shortcuts work.
2. **Popups, sheets, menus and tooltips**: these are separate windows owned by the app.
   Single-window capture misses them. Options:
   - (a) Capture the whole app with `SCContentFilter(display:including:)` and crop to the
     window plus its popups.
   - (b) Stream each child window and place it as a child `NSWindow` on the viewer.

   Decide after the spike.
3. **Source must be usable**: input needs the real window frontmost. That is fine when
   nobody is at the source Mac, and it competes with anyone who is.
4. **Locked or asleep source**: capture shows nothing while the source is locked. The
   source must stay awake with a live display. KMctrl's keep-awake assertion helps, but a
   closed lid with no external display does not work.
5. **Smaller issues**: input methods, drag-and-drop, file dialogs (they show the source's
   files) and audio. Audio is out of scope at first.
6. **Clipboard**: reuse the existing clipboard hand-off on focus change, instead of building
   a new path.

## Precondition

The link must be reliable first. As of 2026-11-09, the work Mac still drops the link and
sometimes fails its first connect (0.8.22 fixes are installed on home, not yet on work).
Streaming video would make every drop obvious, so this waits until the reconnect work is
proven on hardware.

## Phases (when work starts)

0. **Spike**: loop back on one Mac. Capture → encode → decode → display in a second window,
   and measure latency, CPU and bitrate. Decide popup capture (a vs b).
1. **View only**: one window, home → work.
2. **Input**: mouse, scroll and keys; focus and raise; cursor shape.
3. **Window management**: resize, popups and sheets, several windows.
4. **Menu bar proxy**: plus clipboard on focus change.
5. **Reverse direction**: verify work → home on an unmanaged pair (a second personal Mac or
   a macOS VM), to prove the code has no hard-coded role.

## Budgets

- **Latency**: under 60 ms from source frame to viewer display, on wired LAN or good
  Wi-Fi.
- **Frame rate**: 60 fps while the window changes, close to 0 while it is idle.
- **Bandwidth**: 30 Mbps or less per busy window.
- **CPU**: hardware encode and decode only. Software codecs are not acceptable.

## Testing

- **Unit tests**:
  - frame header encode and decode
  - seal and open of frames
  - coordinate mapping
  - window-list filtering (own windows and excluded apps)
  - picking the newest frame under backpressure
- **Fakes**: the capture and the encoder sit behind small seams, like `openSocket` today, so
  the stream logic can be tested with fake frames and without Screen Recording.
- **Hardware**: tested on Joe's pair (home → work). Phase 5 covers the reverse direction on
  an unmanaged pair.

## Platform

- macOS 13 deployment target. ScreenCaptureKit window capture and VideoToolbox low-latency
  encoding are both available.
- The app stays sandboxed. ScreenCaptureKit and VideoToolbox both work in the sandbox; the
  Screen Recording grant is a TCC permission, not an entitlement.
