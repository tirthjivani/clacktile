# Clacktile

A native macOS menu-bar app that plays mechanical-keyboard switch sounds while
you type, in the spirit of [Klack](https://tryklack.com/). Three goals shape the
whole design:

- **Instant.** The sound should start as fast as the hardware allows, so it
  feels like the keyboard itself.
- **Flat memory.** Once a sound loads, memory stays the same however long or
  fast you type.
- **Simple.** A short menu: on/off, volume, nine sounds, three feature toggles, your own packs.

It is AppKit only (no SwiftUI, Combine or WebKit), with a real-time C mixer at
its core. It needs macOS 13 or later and is built and tested on Apple Silicon.

## Install

Download `Clacktile-<version>.zip` from the
[latest release](https://github.com/tirthjivani/clacktile/releases/latest),
unzip it and move **Clacktile.app** to Applications (or `~/Applications`), then
open it. Clacktile lives in the menu bar; there is no Dock icon. After that it
keeps itself up to date (see [Updates](#updates)).

## Build and run

You only need the Command Line Tools (`xcode-select --install`). Xcode is not
required.

```sh
scripts/build-app.sh            # builds build/Clacktile.app
scripts/build-app.sh --run      # ...and launches it
scripts/build-app.sh --install  # ...and copies it to /Applications (or ~/Applications)
scripts/build-app.sh --universal --install --run   # arm64 + x86_64
```

The script runs `swift build -c release`, puts together the `.app`, writes the
version (from the `VERSION` file) and build number (`git rev-list --count
HEAD`) into its Info.plist, renders the icon if it is missing, writes a dSYM,
strips local symbols, signs the app and checks the signature. At the end it
prints the app's path, version, signer and binary size.

For development, `swift run Clacktile` starts the bare binary. Launch at Login
and updates only work from the `.app`.

### Signing

`build-app.sh` picks the signing identity by itself, in this order:

1. `CLACKTILE_SIGN_IDENTITY`, if set (a name or SHA-1 hash from
   `security find-identity -v -p codesigning`; `-` forces ad-hoc);
2. a **Developer ID Application** certificate (paid Apple Developer Program);
3. an **Apple Development** certificate (free with any Apple ID);
4. the self-signed **Clacktile Code Signing** certificate in the login
   keychain (free, no Apple account; releases are signed with it);
5. otherwise **ad-hoc**, with a loud warning.

What each one means for you:

- **Ad-hoc** (no certificate): runs on the Mac that built it. macOS ties the
  Input Monitoring permission to the code signature, and an ad-hoc signature
  changes with every build, so after each rebuild *or update* you have to
  turn Clacktile on again in System Settings (if it is listed but not working,
  remove it with "–" and add it again).
- **Apple Development** (free): install Xcode, add your Apple ID in
  Xcode → Settings → Accounts, click *Manage Certificates…* → *+* →
  *Apple Development*, then rebuild. The identity stays the same across
  builds and updates, so the permission sticks. Good for your own Macs; other
  Macs see an app from an "unidentified developer".
- **Clacktile Code Signing** (free, self-signed): the identity official
  releases use. Like Apple Development, it stays the same across builds and
  updates, so the permission sticks. Gatekeeper treats it like ad-hoc on
  other Macs. How to create or restore it: [docs/RELEASING.md](docs/RELEASING.md).
- **Developer ID + notarization** (paid program, $99/year): needed for
  "verified for other Macs" (no Gatekeeper warning when friends download it).
  No code changes needed; see [docs/RELEASING.md](docs/RELEASING.md).

## Permissions

Clacktile only **listens** to key events. It uses a listen-only event tap, so it
never changes or blocks your input. macOS requires **Input Monitoring**
permission for this:

1. The first time Clacktile launches, macOS asks for permission (only then;
   it does not ask again on every launch). If you dismissed that prompt,
   choose **Grant Input Monitoring…** in the menu.
2. Turn on Clacktile in System Settings → Privacy & Security → Input Monitoring.
3. While permission is missing, the menu-bar icon shows a "!" badge and
   Clacktile checks again every 1.5 s, and also whenever you open the menu or
   come back to it. It usually starts working without a relaunch. If it does
   not, choose **Relaunch Clacktile**.

Clacktile does not record, store or send anything you type. It only uses each
key's code to pick a sound, and only while the event is being handled.

The only request Clacktile makes over the network is the daily update check
(see [Updates](#updates)). It also listens on **127.0.0.1** (port 41917, or
41918/41919 if that one is taken). That address only exists inside your Mac,
so nothing on the network can ever reach it. It is there so the
[Clacktile website](https://clacktile.tirthjivani.in) can ask the app to stay
quiet while the site is open and in focus (it plays the same sounds itself);
otherwise every key would sound twice. It answers only that website (and `localhost` previews), it
can only be asked for silence of at most 5 seconds at a time (renewed each
second while the page is open and focused), and it never receives what you
type. To turn it off:
`defaults write dev.clacktile.Clacktile webBridge -bool false`, then quit and
reopen Clacktile.

## Using Clacktile

Click the keyboard icon in the menu bar. The menu has only what you need:

- **Clacktile · On · Creamy**: the header shows whether sounds are on and
  which sound is playing. While the Clacktile website is open and in focus
  it reads *On · Quiet while the website plays* (the page makes the sound;
  the app picks up again within 2.5 s of the page closing or losing focus).
- **Sounds On** (⌘E): when off, the audio unit and the keyboard tap both stop,
  so Clacktile uses no CPU.
- **Volume**: drag to change it live. When you let go, it plays one test
  keystroke.
- **The sounds** (Creamy, Thocky, Clacky, Clicky, Poppy, Marbly, Silent,
  Plastic-y, Typewriter), each with a colour swatch: pick one and it plays a
  short three-key preview. Hover over a sound for a one-line description.
  Typewriter is made from a real recording of a 1940 Erika 5 (credits in
  `Resources/Sounds/typewriter/CREDITS.md` and the About panel).
- **Custom Sounds**: your own packs, plus *Open Sounds Folder…*. Drop
  Mechvibes packs or folders of WAV files into that folder; the list
  refreshes the next time you open the submenu. Picking the active pack again
  reloads it from disk.
- **Spatial Audio**, **Key-Up Sounds**, **Randomize Pitch**: on by default.
  Spatial Audio places each key left-to-right by its position on the
  keyboard; Key-Up Sounds adds the release sound; Randomize Pitch varies every
  press slightly. Toggling one plays a short preview.
- **Launch at Login**: uses `SMAppService`. If macOS asks for approval, the
  menu takes you to Login Items settings.
- **Check for Updates…**: see [Updates](#updates).
- **Quit Clacktile** (⌘Q).

Two items only appear when they matter: **Grant Input Monitoring…** (and
**Relaunch Clacktile**) while macOS has not given Clacktile keyboard access,
and a **Bluetooth output adds ~150 ms delay** note while the sound goes to a
Bluetooth device.

Everything else (how wide the stereo is, how much pitch and volume vary,
key-repeat clicks, the audio buffer) is tuned once and built in. Power users
can still change it, see [Hidden settings](#hidden-settings).

### Updates

Clacktile checks for a new version 20 seconds after it starts and then once a
day, silently. When one is available the menu-bar icon gets a small dot and
the menu item becomes **Install Update 1.0.1 & Relaunch**. Clicking it shows
what the update brings and asks once more; nothing is installed until you
say so, so Clacktile never restarts while you are typing.
*Check for Updates…* checks right away and tells you the result.

**Get Beta Updates** (in the menu, off by default) also offers test versions
before they are released. Leave it off to get stable releases only.

Installing downloads the new zip, checks it, swaps the app in place (wherever
you keep it, as long as that folder is writable) and reopens it, in a few
seconds. Every update is verified before anything is replaced:

- the download must be signed with Clacktile's release key (Ed25519; the
  public key is built into the app) and match the size and SHA-256 published
  with it;
- the app inside must be Clacktile (`dev.clacktile.Clacktile`) with exactly the
  advertised version, have a valid code signature, and - when your copy is
  signed with a real certificate - be signed by the same developer;
- older or equal builds are refused, and only HTTPS is used.

The check is a single small download done by a short-lived `curl` process, so
Clacktile's memory does not grow with update checks. If the app runs from a
disk image or a translocated (quarantined) location, Clacktile asks you to move
it to Applications first. A log of installs is kept in
`~/Library/Caches/Clacktile/Updates/install.log`.

To test updates against your own feed:
`defaults write dev.clacktile.Clacktile UpdateFeedURL <url>` (also accepts
`file://` and `http://127.0.0.1` URLs; signatures are still required).
`defaults delete dev.clacktile.Clacktile UpdateFeedURL` goes back to normal.

### Hidden settings

These are read at launch; quit and reopen Clacktile after changing them.
`defaults delete dev.clacktile.Clacktile <key>` restores the built-in value.

| Key | Built-in | Meaning |
|-----|---------:|---------|
| `voicing.stereoWidth` | 0.5 | 0 = mono, 1 = keys panned hard by their position on the keyboard |
| `voicing.pitchVariation` | 0.5 | 0…1 → up to ±4 % pitch change per keystroke |
| `voicing.volumeVariation` | 0.5 | 0…1 → up to ±2.5 dB level change per keystroke |
| `voicing.keyUpSounds` | true | play the softer release sound when a key comes up |
| `playOnRepeat` | false | click for every auto-repeat while a key is held |
| `bufferFrames` | 64 | audio buffer: 64, 128, 256 or 512 frames (64 ≈ 1.3 ms at 48 kHz) |
| `webBridge` | true | listen on 127.0.0.1 so the Clacktile website can keep the app quiet while its own keyboard plays; false = never listen |

```sh
defaults write dev.clacktile.Clacktile voicing.stereoWidth -float 0.8
defaults write dev.clacktile.Clacktile playOnRepeat -bool true
defaults write dev.clacktile.Clacktile webBridge -bool false
```

### Built-in sounds

The sounds are synthesised from physical models (keycap, stem, housing,
case), not taken from recordings. So they are free to ship, and every key
press is slightly different. There are eight sound characters, each tuned by
measuring real keyboards recorded by the same typist with the same microphone
(spectral balance, attack, decay and relative loudness) and matching the
synth to them. The menu lists them in this order;
hover over one to see its description.

| Sound | Type | Character |
|-------|------|-----------|
| Creamy (default) | Linear | Smooth lubed linear: a soft, rounded clack with a short, airy ring |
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

Put pack folders in `~/Library/Application Support/Clacktile/Packs` (use
*Custom Sounds → Open Sounds Folder…*); they show up the next time you open
the submenu. Mechvibes packs work as-is.
The native Clacktile pack layout and the supported audio formats are described
in [docs/SOUND_PACKS.md](docs/SOUND_PACKS.md). If a pack cannot be loaded, the
menu shows why and Clacktile switches back to the default sound.

Packs are treated as untrusted files. In a Mechvibes "multi" pack, a missing
or broken file (including a corrupt `.ogg` that ffmpeg cannot convert) only
silences the keys that use it. Files with impossible sample rates or garbage
sample values are rejected instead of being allowed to eat memory or mute the
rest of the pack, and symlinks that lead out of the pack folder are ignored.
Ogg/Opus files are converted once with ffmpeg (if installed) into
`~/Library/Caches/Clacktile`; that cache cleans up after itself (conversions
unused for 30 days and leftovers from interrupted conversions are deleted).

## Latency

The path from a key press to sound:

```
key press → event tap (listen-only, own high-priority thread)
          → lock-free queue → CoreAudio render callback → speaker
```

- The audio unit runs **all the time** while sounds are on. Starting audio on
  each key press would add tens of milliseconds.
- New sounds start at the beginning of the next audio buffer. The **buffer
  size** (64 frames built in; `bufferFrames` hidden setting) sets how long
  that wait can be:

  | Buffer | At 48 kHz | Notes |
  |-------:|----------:|-------|
  | 64     | ≈ 1.3 ms  | default, lowest latency |
  | 128    | ≈ 2.7 ms  | |
  | 256    | ≈ 5.3 ms  | |
  | 512    | ≈ 10.7 ms | fewest wake-ups, saves power |

  `clacktile-bench --latency` prints the total estimate for your output
  device: two buffers plus the device's own latency, safety offset and
  stream latency.
  Measured on a MacBook Air's built-in speakers at 48 kHz with a 64-frame
  buffer: a keystroke is picked up by the next render cycle 0–1.33 ms after
  it is queued (median 0.67 ms), and the speakers add 15.2 ms on top, most of
  it (11.6 ms) the built-in speakers' own signal processing, which no app can
  shorten. Wired or USB headphones usually report far less.
- **Bluetooth adds about 100–200 ms**, and no app can remove it (the delay is
  in the Bluetooth codec). The menu says so when the output is Bluetooth.
  For an instant feel, use built-in speakers or wired/USB audio.
- Clacktile follows changes to the default output device and sample rate, and
  restarts audio after sleep.

## Memory design

- Only the **active** sound is kept in memory: one contiguous block of mono
  Float32 samples at the device's sample rate, about 0.9 MB for a built-in
  sound at 48 kHz. The block is mapped directly from the kernel, so when a
  sound is replaced its memory goes back to the system at once instead of
  lingering in the allocator's cache.
- The mixer's voices, trigger queues and lookup tables are all allocated once,
  at startup.
- Everything a key press touches (the sound's samples, the mixer's voices and
  queues, the lookup table) is locked in RAM with `mlock`, so macOS cannot
  compress or swap it out while you pause. The first key after a long break
  is as fast as the rest, and the footprint does not change (those pages are
  resident anyway).
- On every key press, nothing allocates: not the keyboard thread, not the
  audio thread, not the mixer. Typing for hours does not change the memory
  footprint.
- To switch sounds, Clacktile builds the new set in the background, swaps it in
  atomically, and frees the old one once the audio thread has let go of it. So
  memory goes back to the same level after each switch.
- The menu is built once and only updated in place when it opens.
- Measured: 1,000,000 keystrokes change the footprint by 0 KB; 2,000,000
  keystrokes with 300 sound switches mixed in never rise above the warmed-up
  level (`clacktile-bench --memory` fails above +256 KB). Update checks run in
  a short-lived `curl` process, so 40 checks change it by 0 KB. The running
  app sits at about 16.5 MB, most of it AppKit itself.

## Self-test and benchmark

```sh
swift run -c release clacktile-bench               # self-test + benchmarks + memory + latency
swift run -c release clacktile-bench --selftest
swift run -c release clacktile-bench --bench       # render cost per preset / mixer throughput
swift run -c release clacktile-bench --memory      # checks the footprint stays flat under heavy typing
swift run -c release clacktile-bench --latency     # output device latency report
swift run -c release clacktile-bench --previews ~/Desktop/clacktile-previews   # write WAV previews of every preset
swift run -c release clacktile-bench --update-test # self-updater end to end (temp files only)
```

It exits with a non-zero status if any check fails. The self-test also feeds
the pack loader deliberately broken packs (absurd sample rates, garbage
samples, symlinks out of the folder, huge slice times, a corrupt `.ogg`) and
checks the mixer never plays a key press against the wrong sound after a
sound switch. It also drives the website quiet bridge with every kind of
request it must accept or refuse (foreign origins, DNS-rebinding Host
headers, oversized or malformed requests, every partial-input cut point) and
then talks to a real loopback server over plain sockets, including a
connection flood that must not grow its memory.

`--update-test` builds throwaway app bundles, signs them with a key pair made
on the spot, and runs the real updater against them over `file://` and a
local `python3 -m http.server`: bad signatures, wrong checksums, wrong bundle
ids, tampered code signatures and downgrades must all be refused, and the
install helper must swap a fake installed app while a stand-in process plays
the running Clacktile.

## Releasing

```sh
scripts/release.sh 1.0.1 --notes "What changed" --dry-run   # rehearse, changes nothing
scripts/release.sh 1.0.1 --notes "What changed"             # tag, build, sign, publish
```

See [docs/RELEASING.md](docs/RELEASING.md) for the details, backing up the
update-signing key, and moving to a paid Developer ID with notarization.

## Project layout

```
Sources/ClacktileDSP     C real-time mixer (lock-free queues, voices, limiter)
Sources/ClacktileCore    audio engine, sound synth, packs, keyboard input, settings,
                        Update/ (feed, Ed25519 verification, bundle swap),
                        Web/ (127.0.0.1 listener: the website's "stay quiet" requests)
Sources/Clacktile        the menu-bar app (AppKit)
Sources/clacktile-bench  self-test and benchmark tool
Resources/Info.plist    bundle metadata (LSUIElement menu-bar app)
VERSION                 marketing version (build number = git commit count)
scripts/                build-app.sh, release.sh, sign-update.swift,
                        generate-update-key.sh, export-update-key.sh, make-icon.swift
docs/                   ARCHITECTURE.md, SOUND_PACKS.md, RELEASING.md
site/                   the website (static; Vercel deploys it): index.html, brand.html,
                        assets/js (iso.js projection, keyboard.js drawing, audio.js, bridge.js),
                        build-sounds.sh, tools/ (brand assets and share image, not deployed)
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design in detail.
