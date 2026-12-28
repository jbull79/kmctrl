# KMctrl — remote windows (design notes)

Date: 2026-11-10, revised 2026-12-23. Status: phases 1 and 2 (view one window, then
mouse and keyboard) **built, awaiting a hardware test**, on top of 1.1.3. The link precondition below is met: 1.1.1–1.1.3 run
reliably on Joe's pair.

## Switch

The whole feature sits behind **Settings → General → Experimental → Remote windows**
(`kmctrl.feature.remoteWindows`), off by default. While it is off:

- the main window shows no Windows… button and no sharing controls;
- a window request from another Mac is refused with "Remote windows is turned off on …",
  before anything about this Mac's windows is read or sent;
- nothing is captured, encoded or injected, and control, clipboard, logs and updates work
  exactly as before.

Turning it off while windows are open closes them on the viewer and stops every share on the
source. Sharing (`kmctrl.shareWindows`) is a second switch inside it, also off by default.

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

## Speed (2026-12-23)

Joe wants it as fast as possible. TailRemote (LewisOrton/tailremote, AGPL-3.0) is the fastest
open remote desktop for the Mac, so its media path was studied. Only ideas were taken; no code
is copied or linked, because AGPL code would put KMctrl under the AGPL.

What makes it fast, and what KMctrl does with each idea:

| TailRemote | KMctrl |
|---|---|
| ScreenCaptureKit delivers NV12 (`420v`) IOSurface frames, which go straight into the encoder: no colour conversion, no copy | Same |
| `minimumFrameInterval` a little under the frame period, so a frame that lands early is not skipped | Same, 0.85 of the period |
| Frames with status *idle* are dropped: an unchanged window sends nothing | Same |
| After motion stops, the last frame is encoded again a few times (28–120 ms apart), so the low-latency rate control can sharpen a picture it blurred while things moved | Same: 3 repeats at 50, 120 and 250 ms |
| H.264 with VideoToolbox's low-latency rate control (HEVC can't use it), hardware only, real time, no frame reordering, no frame delay, speed over quality, keyframes only on request | Same, Constrained High profile |
| Its own UDP stack (RTP, NACK, retransmit, keyframe requests, congestion estimate, pacer) | Not now. Over Ethernet on one LAN, loss is close to zero, and TCP with a short send queue is as fast. A UDP path stays an option if Wi-Fi proves poor |
| Viewer: no jitter buffer, playout delay 0 | Viewer feeds compressed frames to `AVSampleBufferDisplayLayer` with *display immediately*: hardware decode, no queue |
| Cursor sent as a shape name, drawn by the viewer | Same |

What keeps a slow link from adding delay:

- **Short kernel queue**: `TCP_NOTSENT_LOWAT` at 64 KB. KMctrl waits for the socket to take
  more before handing it the next frame, so frames wait in KMctrl, where old ones can be
  dropped, not in the kernel, where they can't.
- **Drop, then recover**: at most 2 frames wait to be sent. A newer frame that finds the queue
  full is dropped, and the encoder is asked for a keyframe; frames are dropped until it
  arrives, so the picture never decodes from a missing frame.
- **Interactive video class** on the socket (`NET_SERVICE_TYPE_VI`), so Wi-Fi power saving
  doesn't batch it.

The viewer's window subtitle shows frames per second, megabits per second, and an estimate of
the delay: time on the source from screen to socket, plus half the round trip.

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

- **Own connection**: each shared window uses its own TCP connection, with a new session
  kind (`SessionKind.window`) on the existing signed handshake. It never shares the control
  link, because a large video frame must not delay control input. The window's own input
  travels the other way on the same connection; TCP's two directions don't block each other.
- **Trust**: only Macs already trusted for control can view windows. There is no new prompt.
- **Encryption**: each frame is sealed with AES-GCM under the session key, like every other
  link today. Window contents never travel in clear text.
- **Framing**: a length prefix, then a sealed payload whose first byte says what it is:
  JSON (window list, input, cursor shape, ping) or a video frame. A frame is a binary header
  (keyframe flag, number, time spent on the source, pixel and point size, and on keyframes the
  H.264 parameter sets) followed by the encoded picture.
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
- **Focus first**: before replaying a click, the source brings the app to the front. Input
  goes to screen positions (`CGEvent` on `.cghidEventTap`, as `ControlInjector` does), so the
  window has to be on top.
  - KMctrl is sandboxed, and the sandbox doesn't let it raise one particular window of another
    app through AX. If another window of the same app covers the shared one on the source, a
    click lands on the covering window. The first click on an uncovered window raises it as
    usual.
- **Typing**: keyboard input reuses the existing layout-independent typing path.
- **Input scope**: a viewer reaches the shared window's app and nothing else, even when
  control is off on the source.
  - Keys and modifier changes go to that process only (`CGEventPostToPid`), so system shortcuts
    such as ⌘Tab, ⌘Space or Mission Control never fire. Flags are masked to modifier bits.
  - A press or scroll goes through only when the frontmost visible window at that point belongs
    to the app (system overlays are looked through). A covered press first brings the app
    forward and re-checks for up to 200 ms, then is dropped.
  - Drags and releases go through only for a press that went through.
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

- KMctrl runs on macOS 12.0 and later. Sharing a window needs macOS 12.3, where
  ScreenCaptureKit arrived; on 12.0–12.2 the source says so. Viewing needs nothing new.
- The app stays sandboxed. ScreenCaptureKit and VideoToolbox both work in the sandbox; the
  Screen Recording grant is a TCC permission, not an entitlement.
