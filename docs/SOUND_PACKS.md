# Sound packs

Clacktile ships with synthesised switches, but real recordings sound the most
real. Drop a pack folder into

    ~/Library/Application Support/Clacktile/Packs/<folder>/

(menu → *Custom Sounds → Open Sounds Folder…*); it appears the next time you
open *Custom Sounds*, and picking the active pack again reloads it from disk. The folder name is the
pack's identity (`pack:<folder>`), so renaming the folder makes it a new pack.
Two formats are understood: Clacktile's own folder format and Mechvibes packs.
If a zip unpacked into `Pack/Pack/…`, that is fine: a folder holding exactly
one pack subfolder (and no audio of its own) is followed one level down.

## Audio handling (both formats)

* Formats: WAV, AIFF, CAF, MP3, M4A/AAC, FLAC, Ogg Vorbis/Opus.
* **Ogg/Opus**: if ffmpeg is installed (`brew install ffmpeg`, found at
  `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg`), Ogg files are
  converted once into `~/Library/Caches/Clacktile/` and the cached copy is used
  from then on (the cache entry is keyed by path, size and modification time,
  and a stale entry is deleted when the file changes; entries unused for 30
  days, for example from a deleted or renamed pack, are deleted too). Without ffmpeg Clacktile
  tries macOS's own decoder, and if that fails too, it asks you to install
  ffmpeg or convert the files to WAV/FLAC. ffmpeg is preferred even where
  macOS can decode Vorbis, because macOS's decoder shifts the timeline by
  128 frames, which would clip the start of every slice in a Mechvibes pack.
* Every sound is mixed to mono (channel average) and resampled to the output
  device's rate with a 64-tap Kaiser-windowed sinc filter.
* Leading silence (anything below −50 dBFS) is trimmed so the click starts
  within 0.3 ms of the key press. Each sound is capped at 1.0 s, its quiet tail
  (below −60 dBFS) is trimmed, and it gets a short fade-in/out so it can never
  click at its edges.
* The pack gain is applied, then the whole pack is scaled down (never up) so
  its loudest sample peaks at 0.95. One factor for the whole pack keeps the
  recorded balance between press and release sounds.
* **Size limit:** the decoded audio of one pack may not exceed 64 MB (about
  350 one-second sounds at 48 kHz; real packs use 1-10 MB). Larger packs are
  refused with a message rather than loaded, so the app's memory stays flat.

## Clacktile folder format

```
My Switches/
├── pack.json            (optional)
├── down-standard-1.wav  ┐
├── down-standard-2.wav  ├─ variants for ordinary key presses
├── down-standard-3.wav  ┘
├── up-standard-1.wav       release sound for ordinary keys
├── down-space.wav
├── up-space.wav
├── down-enter.wav
├── down-backspace.wav
└── down-modifier.wav
```

`pack.json` (optional):

```json
{ "name": "My Switches", "gain": 1.0 }
```

* `name`: menu title (default: the folder name).
* `gain`: linear gain 0…4 (default 1.0), applied before the 0.95 peak ceiling.

### File names

`<direction>[separator]<class>[anything].<ext>`, case-insensitive:

| Part | Values |
|------|--------|
| direction | `down` or `press` (key press), `up` or `release` (key release) |
| separator | `-`, `_`, space or `.` |
| class | `standard`, `modifier`, `backspace`, `enter`, `space` |

Accepted class synonyms: `std`, `normal`, `regular`, `alpha`, `key` →
standard; `mod`, `shift`, `ctrl`, `control`, `alt`, `option`, `cmd`, `command`
→ modifier; `delete`, `del`, `bksp` → backspace; `return` → enter;
`spacebar` → space.

If the class is missing or unknown, the file counts as **standard**:
`down.wav`, `down1.wav`, `down-3.wav`, `press-a.wav`, `release_02.flac`.
A name must break after the direction word, so `download.wav` or `update.mp3`
are ignored, as are files that are not audio.

### Which classes keys use

| Class | Keys |
|-------|------|
| standard | letters, digits, punctuation, F-keys, arrows |
| modifier | shift, control, option, command, fn, caps lock, tab, escape |
| backspace | delete/backspace, forward delete |
| enter | return, keypad enter |
| space | spacebar |

### Variants and fallbacks

* Several files in one slot are **variants**. Each press picks one at random
  and then varies pitch and volume slightly, so fast typing never sounds like a
  machine gun. Three to eight variants per slot sound the most natural.
* At least one `down` (standard) file is required.
* An empty **down** slot falls back to the standard press sounds.
* An empty **up** slot means that key class makes no release sound.

## Mechvibes packs

Any folder with a `config.json` is treated as a [Mechvibes](https://mechvibes.com)
pack, which gives you access to its large community library. Unzip a pack into
the Packs folder as it is.

Supported:

* **Mechvibes 1/2 format** (`"defines"`, the most common online): `"single"`
  packs (one `"sound"` file sliced by `[start ms, duration ms]` per key) and
  `"multi"` packs (one file per key). Keys are libuiohook key codes and are
  translated to Mac keys, including the alternative codes some recordings
  use for arrows, Home/End/Page keys and the numpad. `null` entries are
  skipped. A zero-padded code (`"030"`) is that key's release sound, and
  Mechvibes++ `"compatibility": true` packs (`"030"` press, `"0030"` release)
  work too.
* **Current Mechvibes format** (`"definitions"`/`"defs"` with W3C key names
  such as `"KeyA"`, `"ShiftLeft"`): `"single"` and `"multi"`. One timing
  segment is a press. Two segments are a press and a release. Keys with more
  than two segments play nothing, as in Mechvibes.
* Comments and trailing commas in `config.json` are tolerated.

How a Mechvibes pack is mapped:

* Every key the pack defines plays its own recording on that Mac key.
* Keys the pack does not define use class defaults built from it. Standard
  keys use up to 8 different letter sounds as variants, space uses the space
  sound, enter uses return, backspace uses backspace, and modifiers use
  shift/control/option/command.
* Identical slices are stored once.
* In a `"multi"` pack, a missing or unreadable file only silences the keys that
  use it. In a `"single"` pack, a missing sound file is an error.
* Mouse sounds, the numpad keys Macs lack, and keys like Print Screen are
  ignored. `options.recommended_volume` and `random_pitch` are ignored too,
  because Clacktile has its own volume and per-press variation.
