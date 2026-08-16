# ArcCap

A native macOS screen-to-GIF recorder in the spirit of [LICEcap](https://www.cockos.com/licecap/):
position a resizable window with a transparent hole over what you want to record,
hit **Record…**, and get an animated GIF.

Built with Swift + AppKit + ScreenCaptureKit. No dependencies.

![Demo recording made by ArcCap](test-recording.gif)

*(That GIF was recorded by ArcCap itself: 73 frames, 5s, 135 KB — including the
click highlights.)*

## Features

- **Transparent capture window** — the hole is a real cut-out: clicks pass through
  to the app you're recording, and the window frame is excluded from capture.
- **Direct-to-GIF streaming encoder** (LICEcap-style, written from scratch):
  - frames stream to disk as they're captured — no post-processing step
  - identical frames are dropped and their display time folded into the previous
    frame's delay (a static screen costs almost nothing)
  - each written frame is cropped to the rectangle that actually changed
  - per-frame 256-color median-cut palettes + LZW compression
  - infinite loop via NETSCAPE2.0 extension
- **Click highlights** — an amber ring ripples out where you click and follows
  the cursor while a button is held, composited into the frames themselves.
  Uses NSEvent mouse monitors, which need no extra permission.
- **Pan while recording** — drag the window mid-capture and the recorded region
  follows it (same display only).
- **Pause / resume** — paused time is collapsed out of the GIF.
- Adjustable size (exact W×H fields), max FPS (1–60, default 12), cursor on/off,
  click highlights on/off.
- Elapsed time and frame count live in the title bar.

## Build & run

```sh
make run        # builds ArcCap.app and opens it
```

or step by step:

```sh
swift build -c release   # plain binary at .build/release/ArcCap
make app                 # wraps it into ArcCap.app (ad-hoc signed)
```

Requires macOS 13+ and Xcode command-line tools.

## First launch

The first time you press **Record…**, macOS will ask for **Screen Recording**
permission (System Settings → Privacy & Security → Screen Recording). Grant it
and relaunch the app — that's a one-time TCC requirement for any capture app.

### Keeping the permission across rebuilds

macOS ties a Screen Recording grant to the app's code signature. With ad-hoc
signing (`codesign -s -`) the signature changes on every build, so the grant
silently goes stale and capture fails with SCK error `-3801` even though the
toggle still looks enabled.

The Makefile therefore signs with a named identity (`IDENTITY = ArcCap Dev`,
falling back to ad-hoc if it doesn't exist). To create one locally:

```sh
# Keychain Access → Certificate Assistant → Create a Certificate…
#   Name: ArcCap Dev   Identity Type: Self Signed Root
#   Certificate Type: Code Signing
```

Then `make app` signs with it and the grant survives rebuilds. If a grant does
go stale, clear it and re-grant:

```sh
tccutil reset ScreenCapture dev.andrewsolomon.arccap
```

## Usage

1. Resize/move the window so the transparent hole covers what you want
   (or type exact dimensions into the Size fields and press Return).
2. Set FPS and whether to include the mouse cursor.
3. **Record…** → choose where to save the .gif → recording starts immediately.
4. Drag the window to pan; **Pause** to skip boring parts; **Stop** to finish.

Capture is at 1× (points, not Retina pixels), which keeps GIFs small — the same
behavior as LICEcap.

## Headless test hooks

```sh
.build/release/ArcCap --selftest /tmp/test.gif
```

writes a synthetic animation (including click-highlight rings) through the GIF
encoder with no screen access needed — a smoke test for `GIFEncoder.swift` and
`ClickOverlay.swift`.

```sh
ArcCap.app/Contents/MacOS/ArcCap --autorecord /tmp/out.gif 5 [x y w h] [--simclicks]
```

records a display region for N seconds and writes the outcome to
`/tmp/out.gif.status`. `--simclicks` warps the cursor and posts synthetic clicks
at known points so the highlight path can be verified without a human clicking.
