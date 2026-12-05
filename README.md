# Keyclack

A native macOS menu-bar app that plays mechanical-keyboard switch sounds while
you type, in the spirit of [Klack](https://tryklack.com/). Two goals shape the
whole design:

- **Instant.** The sound should start as fast as the hardware allows, so it
  feels like the keyboard itself.
- **Flat memory.** Once a sound loads, memory stays the same however long or
  fast you type.

It is AppKit only (no SwiftUI, Combine or WebKit), with a real-time C mixer at
its core. It needs macOS 13 or later and is built and tested on Apple Silicon.

## Build and run

You only need the Command Line Tools (`xcode-select --install`). Xcode is not
required.

```sh
scripts/build-app.sh            # builds build/Keyclack.app
scripts/build-app.sh --run      # ...and launches it
scripts/build-app.sh --install  # ...and copies it to /Applications (or ~/Applications)
scripts/build-app.sh --universal --install --run   # arm64 + x86_64
```

The script runs `swift build -c release`, puts together the `.app`, renders the
icon (`swift scripts/make-icon.swift build`) if it is missing, writes a dSYM,
strips local symbols, signs the app with the hardened runtime and checks the
signature. At the end it prints the app's path and the binary size.

For development, `swift run Keyclack` starts the bare binary. Launch at Login
only works from the `.app`.

### Signing, and why your permission may "disappear"

By default the app gets an **ad-hoc** signature. macOS ties the Input
Monitoring permission to the app's code signature, and an ad-hoc signature
changes on every rebuild. So after a rebuild, macOS may treat Keyclack as a new
app, and you have to turn it on again in System Settings. If it is still listed
but has stopped working, remove it with the "–" button and add it again.

To avoid this, sign with a stable identity. For example, create a self-signed
"Code Signing" certificate named `Keyclack Dev` in Keychain Access
(Certificate Assistant → Create a Certificate…), then run:

```sh
KEYCLACK_SIGN_IDENTITY="Keyclack Dev" scripts/build-app.sh --install
```

## Permissions

Keyclack only **listens** to key events. It uses a listen-only event tap, so it
never changes or blocks your input. macOS requires **Input Monitoring**
permission for this:

1. When Keyclack first launches, macOS asks for permission. If you dismissed
   that prompt, choose **Grant Input Monitoring…** in the menu.
2. Turn on Keyclack in System Settings → Privacy & Security → Input Monitoring.
3. While permission is missing, the menu-bar icon shows a "!" badge and
   Keyclack checks again every 1.5 s. It usually starts working without a
   relaunch. If it does not, choose **Relaunch Keyclack**.

Keyclack does not record, store or send anything you type. It only uses each
key's code to pick a sound, and only while the event is being handled.

## Using it

Click the keyboard icon in the menu bar:

- **Enable Sounds** (⌘E): when sounds are off, the audio unit and the keyboard
  tap both stop, so Keyclack uses no CPU.
- **Volume**: drag to change it live. When you let go, it plays one test
  keystroke.
- **Switches**: the eight built-in sounds. Each one shows its switch type
  (Linear, Tactile, Clicky or Silent), and hovering shows a description.
  Choosing one plays a three-key preview.
- **Custom Packs**: your own packs (see below), plus *Open Packs Folder…*,
  *Reload Packs* and *How to Add Packs…*.
- **Sound**: stereo width (Off / Narrow / Wide / Full; keys are panned by
  where they sit on the keyboard), pitch and volume variation per keystroke
  (Off / Subtle / Natural / Loose, so repeated keys never sound
  machine-gunned), key-up sounds, and whether held-key auto-repeat clicks.
- **Latency**: the audio buffer size, plus the current output device, sample
  rate and estimated latency.
- **Launch at Login**: uses `SMAppService`. If macOS asks for approval, the
  menu takes you to Login Items settings.

### Built-in switches

The sounds are synthesised from physical models (keycap, stem, housing,
case), not taken from recordings. So they are free to ship, and every key
press is slightly different. There are eight sound characters, each tuned by
measuring real keyboards recorded by the same typist with the same microphone
(spectral balance, attack, decay and relative loudness) and matching the
synth to them. The menu's **Switches** section lists them in this order;
hover over one to see its description.

| Sound | Type | Character |
|-------|------|-----------|
| Creamy (default) | Linear | Smooth lubed linear: muted, warm and soft, short buttery decay |
| Thocky | Linear | Deep, low thock: lubed linears, PBT caps, foamed case |
| Clacky | Linear | Bright, sharp clack: ABS caps on an unlubed linear in a metal case |
| Clicky | Clicky | Click jacket: crisp click on the way down, a softer one on release |
| Poppy | Tactile | Punchy, pitched pop with a snappy top-out on release |
| Marbly | Linear | Clean and glassy, like marbles clacking: a clear ring over a deep base |
| Silent | Silent | Dampened silent switch: a soft, muffled thud, about 10 dB quieter on purpose |
| Plastic-y | Linear | Hollow plastic case with ABS caps: tinny, ringy, a little rattly |

The others are loudness-matched to within about 3.5 dB of each other, keeping
the recordings' order (Clicky loudest, Poppy quietest), so switching sounds
does not jump in volume. Each one is rendered at the output device's sample rate in
about 5–8 ms (48 kHz) and takes about 0.9 MB.

### Custom sound packs

Put pack folders in `~/Library/Application Support/Keyclack/Packs` (use
*Open Packs Folder…*), then choose *Reload Packs*. Mechvibes packs work as-is.
The native Keyclack pack layout and the supported audio formats are described
in [docs/SOUND_PACKS.md](docs/SOUND_PACKS.md). If a pack cannot be loaded, the
menu shows why and Keyclack switches back to the default switch.

## Latency

The path from a key press to sound:

```
key press → event tap (listen-only, own high-priority thread)
          → lock-free queue → CoreAudio render callback → speaker
```

- The audio unit runs **all the time** while sounds are on. Starting audio on
  each key press would add tens of milliseconds.
- New sounds start at the beginning of the next audio buffer. The **buffer
  size** (Latency menu) sets how long that wait can be:

  | Buffer | At 48 kHz | Notes |
  |-------:|----------:|-------|
  | 64     | ≈ 1.3 ms  | default, lowest latency |
  | 128    | ≈ 2.7 ms  | |
  | 256    | ≈ 5.3 ms  | |
  | 512    | ≈ 10.7 ms | fewest wake-ups, saves power |

  The Latency menu shows the total estimate for your output device: two
  buffers plus the device's own latency, safety offset and stream latency.
  Measured on a MacBook Air's built-in speakers at 48 kHz with a 64-frame
  buffer: a keystroke is picked up by the next render cycle 0–1.33 ms after
  it is queued (median 0.67 ms), and the speakers add 15.2 ms on top, most of
  it (11.6 ms) the built-in speakers' own signal processing, which no app can
  shorten. Wired or USB headphones usually report far less.
- **Bluetooth adds about 100–200 ms**, and no app can remove it (the delay is
  in the Bluetooth codec). Keyclack warns you when the output is Bluetooth.
  For an instant feel, use built-in speakers or wired/USB audio.
- Keyclack follows changes to the default output device and sample rate, and
  restarts audio after sleep.

## Memory design

- Only the **active** sound is kept in memory: one contiguous block of mono
  Float32 samples at the device's sample rate, about 0.9 MB for a built-in
  profile at 48 kHz. The block is mapped directly from the kernel, so when a
  sound is replaced its memory goes back to the system at once instead of
  lingering in the allocator's cache.
- The mixer's voices, trigger queues and lookup tables are all allocated once,
  at startup.
- On every key press, nothing allocates: not the keyboard thread, not the
  audio thread, not the mixer. Typing for hours does not change the memory
  footprint.
- To switch sounds, Keyclack builds the new set in the background, swaps it in
  atomically, and frees the old one once the audio thread has let go of it. So
  memory goes back to the same level after each switch.
- The menu is built once and only updated in place when it opens.
- Measured: 1,000,000 keystrokes change the footprint by 0 KB; 2,000,000
  keystrokes with 300 sound switches mixed in stay within 64 KB of the
  warmed-up level (`keyclack-bench --memory`). The running app sits at about
  16.5 MB, most of it AppKit itself.

## Self-test and benchmark

```sh
swift run -c release keyclack-bench               # self-test + benchmarks + memory + latency
swift run -c release keyclack-bench --selftest
swift run -c release keyclack-bench --bench       # render cost per profile / mixer throughput
swift run -c release keyclack-bench --memory      # checks the footprint stays flat under heavy typing
swift run -c release keyclack-bench --latency     # output device latency report
swift run -c release keyclack-bench --previews ~/Desktop/keyclack-previews   # write WAV previews of every profile
```

It exits with a non-zero status if any check fails.

## Project layout

```
Sources/KeyclackDSP     C real-time mixer (lock-free queues, voices, limiter)
Sources/KeyclackCore    audio engine, switch synth, packs, keyboard input, settings
Sources/Keyclack        the menu-bar app (AppKit)
Sources/keyclack-bench  self-test and benchmark tool
Resources/Info.plist    bundle metadata (LSUIElement menu-bar app)
scripts/                build-app.sh, make-icon.swift
docs/                   ARCHITECTURE.md, SOUND_PACKS.md
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design in detail.
