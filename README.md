<img src="assets/AppIcon.png" width="128" alt="Snatch Cam icon">

# Snatch Cam

A multi-source video recorder for macOS, for people who make videos and can't afford to lose a take.

- Record any number of displays, cameras, microphones and system audio at once. Each source goes to its own file, all on one clock, with a shared timecode.
- Choose which audio is embedded in which movie. Every mic also gets its own WAV.
- Files are playable at every moment, even after a crash or power cut (fragmented MOV). Audio drift is corrected onto the host clock.
- Projects and takes with ratings and markers; transcripts and summaries (ten providers, see below, or Apple on-device); search by what was said.
- Scriptable: the `snatch` CLI and an MCP server cover recording, takes, scenes, transcription and search. A few things are in one place only: markers are in the app and MCP (`add_marker`), camera-card import in the app and CLI (`snatch import`), and the projects folder in the app.
- Built for editing in DaVinci Resolve.

Requires macOS 26 or later, on Apple silicon. Status: early, works on the author's machine.

The repo has the engine (`SnatchCore`), the `snatch` CLI and MCP server, and the SwiftUI app (`SnatchCam`).

## The app

```sh
scripts/build-app.sh            # → dist/Snatch Cam.app (release; signed with your Apple Development or Developer ID identity, else ad hoc)
open "dist/Snatch Cam.app"        # first record asks for camera, mic, screen + system audio permission
```

**Main window:**
- Sources are listed on the left. Click the circle to arm one. Right-click an input to hide it; "+ N hidden" under a group shows them again. Hover an armed source and click **⋯** for its settings: name, codec, bitrate, fps, size, bit depth.
- Previews are live before you record. Record reuses the open devices, so a take starts in under a second. The camera tile has overlays: thirds, centre, title safe, and 16:9 or 9:16 crop frames (the outside is dimmed).
- A mic stays "not heard yet" until something reaches it at voice level (above −40 dBFS); after that, silence never triggers a warning. Its row says "Not heard yet: say something". If a take is 10 s in and the mic still hasn't heard anything (the wrong mic, or muted), a red banner says so.
- The footer has labelled meters, Record, a timer, the size of 10 minutes with the current outputs (hover for each file, and time left on the disk), and health. While recording it shows the disk time left at the real data rate.

**Shortcuts:**

| Shortcut | Action |
|---|---|
| ⌥⌘R | Record / stop (works system-wide) |
| ⌥⌘B | Stop and mark the take bad (it is not sent for transcription) |
| ⌥⌘M | Add a marker |
| ⌘P | Open a project in a new tab (type to filter; Return creates a new project) |
| (⌘P) “New project … in…” | Create the project in a folder you pick; Settings › Recording sets the default folder |
| ⌘1–⌘9 | Switch to project tab 1–9 |
| ⌘T | Show / hide the Takes drawer (pop it out into its own window from its header) |
| ⌘\\ | Hide all previews |

**Takes:**
- Filter by good, bad or unrated.
- Search what was said.
- Play the take and switch angles without losing your position.
- Read the summary and transcript; click a paragraph to seek.
- G / B rate the selected take. Trash moves it to the macOS Trash.

**Menu bar:** shows the elapsed time while recording, with Stop, Stop as Bad, Marker, project switching and Takes.

The app also hosts the MCP server (the plug icon in the header). `snatch mcp` relays to it whenever the app is running, so an agent and the window share one engine. A take an agent starts shows up live in the window.

`"Snatch Cam.app/Contents/MacOS/SnatchCam" --snapshot out.png [--takes | --settings] [--record N]` renders the real window, with live previews, to a PNG. Use it for headless UI checks.

## CLI

```sh
swift build -c release          # use release for real recordings (debug uses ~2× the CPU)
.build/release/snatch permissions --request   # once; grants go to the terminal app running it
```

The examples below write `snatch`: nothing installs it on your `PATH`, so either use `.build/release/snatch` or link it
once, e.g. `ln -s "$PWD/.build/release/snatch" /usr/local/bin/snatch`.

## Everyday use

```sh
snatch project new "Course Intro"                       # ~/Movies/Snatch Cam/Course Intro, becomes current
snatch scene set --display RD280U --camera "CAP 4K" --mic Volt --system
snatch record                                           # Ctrl-C to stop; live status line while recording
snatch takes                                            # ✓ good  ✗ bad  · unrated
snatch take rate 3 good --note "use this intro"
snatch take trash 2                                     # moves to the macOS Trash
snatch search '"screen capture"'                        # what you said, across all takes
snatch project use pod                                  # switch by unique prefix
```

Every take is a folder: `takes/007 2026-12-08 14.22.10/` holding one file per armed source:
- **`SCREEN.mov`**, **`SCREEN 2.mov`**…: one per display, HEVC 10-bit.
- **`TALKING HEAD.mov`**, **`CAMERA 2.mov`**…: one per camera.
- **`MIC.wav`**, **`MIC 2.wav`**…, **`SYSTEM.wav`**: 24-bit Broadcast WAV, always written.
- **`take.json`**: sources, device fingerprints, health report, rating.
- **`transcript.json/.srt/.txt`** and **`summary.md`**.

All files start at the same instant and carry the same start timecode, so Resolve can sync them by timecode.

### Several of a kind, and which audio goes in which movie

Arm as many displays, cameras and mics as you like; each becomes its own file. Rename an output in its ⋯ settings.

Each movie can also carry audio tracks, in sync with its picture, so it plays and edits on its own. By default every
movie gets every audio source. Under each armed display or camera in the sidebar is a row of audio toggles (lit = in
that movie); the ⋯ settings have the same as checkboxes, and each tile shows "♪ MIC + SYSTEM" or "no audio".

```sh
snatch scene set --display "RD280U,RD320UA" --camera "CAP 4K" --mic Volt --system
snatch scene set --audio-in "SCREEN=MIC" --audio-in "SCREEN 2=" --audio-in "TALKING HEAD=MIC,SYSTEM"
```

MCP: `update_scene` with `"display": ["RD280U", "RD320UA"]` and `"audio_in_video": {"SCREEN 2": []}`.

**Encoder limit.** The footer's chip icon shows the estimated video encoder load. On the M1 Max, two
3840-wide screens with a 4K camera is too much (frames queue up and motion stutters); one screen at 3840 plus one at
2560 plus the 4K camera ran clean (≈93%). A display added past the limit starts at 2560. ProRes screens use separate
engines and always keep up; at 3840×2160 30 fps expect about 80 GB/h each for ProRes Proxy and 185 GB/h for ProRes LT (the app's own estimate, from Apple's published ProRes rates).

Defaults:
- **Screen:** 30 fps, scaled so its long edge is ≤ 3840 (a portrait display is limited by its height) (`--screen-size native` for full 5K, which may stutter on M1 Max alongside a 4K camera).
- **Camera:** HEVC 45 Mb/s.
- **Audio:** 48 kHz 24-bit.

## Transcripts and summaries

After each take (`--no-post` to skip), the mic is transcribed with word-level timings, and a short title (3–7 words) is written to `summary.md` and shown in the take list.

Choose the services in **Settings (⌘,)**, with `snatch config`, or over MCP (`update_transcription_settings`):

| Provider | Transcription | Titles | Notes |
|---|---|---|---|
| Apple (on-device) | ✓ | ✓ (Apple Intelligence) | No key, nothing leaves the Mac |
| xAI (Grok) | ✓ | ✓ | |
| OpenAI | ✓ `whisper-1` | ✓ | 10-minute chunks (25 MB limit) |
| Groq | ✓ `whisper-large-v3-turbo` | ✓ | |
| Deepgram | ✓ `nova-3` | | |
| AssemblyAI | ✓ `universal` | | |
| ElevenLabs Scribe | ✓ | | |
| Google Cloud Speech | ✓ `latest_long` | | API key with Speech-to-Text enabled; 4-minute chunks |
| Anthropic (Claude) | | ✓ | |
| Custom | ✓ | ✓ | Any OpenAI-compatible base URL (self-hosted Whisper, proxies) |

- **Automatic** (the default) uses the first provider with a key, else Apple on-device.
- Keys live in the login Keychain, one item per provider, readable by the app and the CLI (a key saved by a `snatch` built somewhere else, such as `.build/release/snatch`, can make the bundled app ask for Keychain access once). A key saved or removed by one is seen by the other without a relaunch. Environment variables override them (`XAI_API_KEY`, `OPENAI_API_KEY`, `DEEPGRAM_API_KEY`, …).
- Every model can be overridden per provider.
- **Language:** this Mac's language by default; pick another, or "Detect automatically", in Settings › Transcription (`snatch config language fr|auto|default`).
- Uploads are streamed from disk, and a rate limit, server error or dropped connection is retried three times before a take fails.

```sh
snatch config                                   # what's chosen, which keys are set
snatch config key deepgram --stdin              # asks for the key (or pipe it in: pbpaste | snatch config key deepgram --stdin); --clear removes it
snatch config transcription deepgram            # or auto
snatch config summary anthropic
snatch config model openai gpt-4o-transcribe    # --summary for the summary model
snatch config custom-url http://localhost:8000/v1
snatch transcribe 7                             # re-run one take (--provider ID)
snatch transcribe --missing                     # every take without a transcript (--all for every take)
```

In the app:
- Above the take list: **Transcribe N takes without a transcript**, and **Re-transcribe N with <provider>** after you add a key or switch provider.
- Takes shows each take's transcription status: queued, transcribing, done (by which provider), no speech, failed, or interrupted.
- **Transcribe / Re-transcribe** is in the side panel and the right-click menu. Takes without a transcript can be queued in one click.
- Takes run one at a time. Takes cut off by quitting are marked *interrupted*, with Retry.

### Takes inside a take

A recording often holds several attempts. After the title, the transcript is split into segments:
- **Good:** the last clean attempt at a line.
- **Earlier attempt / flub:** false starts and broken endings.
- **Chatter:** setup talk, "let me do that again".
- **No dialogue:** long silences.

The title provider does this from the word timings. Without a model, a heuristic uses pauses, repeated openings and restart phrases. Nothing is cut: `segments.json` sits next to the files.

In Takes:
- A filmstrip of frames from the take sits under the player (24 thumbnails, about half a second to make); click to jump.
- ⊞ plays all angles at once: the selected one has sound and controls, the others follow it (click one to hear it).
- A colored strip under the player shows the segments: green, amber, grey, and faint for no dialogue. Hover for the label; click to jump.
- `[` / `]` step between segments, and `⇧]` jumps to the next good one.
- Editor keys: ←/→ one frame, ⇧←/⇧→ one second, J/K/L reverse, pause and forward (press again for faster).
- The side panel lists them.

`snatch segments N [--redo]` prints them; MCP has `segment_take`, and `get_transcript` includes them.

## Footage from other cameras (Insta360 and other cards)

Plug in a camera or its card. A banner names the camera (an Insta360 card says which model) and how many clips match takes in this project. **Review…** opens the import sheet:
- Clips recorded during a take are pre-checked. They are copied into the take (`external/<camera>/`) and become another angle in Takes, lined up by the clips' clocks.
- Other new clips are grouped by day. If checked, they go into `<project>/external/<camera>/`.
- Every clip shows a thumbnail (from the camera's proxy). Select one and press **Space** to preview it in Quick Look.
- Each clip's type (**talking head**, **second angle** or **b-roll**) is guessed from faces in a few frames, and can be changed in the sheet. Clips are filed in `external/<camera>/<type>/`.
- **Sync:**
  - The cameras' clocks only get within a second or two.
  - Clips in a take are lined up to the take's mic by sound: a coarse loudness match, then a sample-accurate refine, searching ±15 s around the clock guess.
  - `take.json` records the offset and whether it came from `audio` or the `clock`; an unclear match keeps the clock offset.
- Clips outside a take are transcribed in the background (`<clip>.transcript.json` / `.txt`) with the provider from Settings.
- Copies are verified with SHA-256 and the camera's `.lrv` proxy comes along.
- **The card is only read**: nothing on it is renamed, marked or deleted. What's been imported is remembered in the library.

`snatch import` lists the newest 12 clips on each card (`--all` for every clip); `snatch import --matched` copies the ones that match takes, and `snatch import NAME…` copies named clips.

## MCP (Claude Code and other agents)

```sh
claude mcp add snatch-cam -- /path/to/snatch-cam/.build/release/snatch mcp
```

Tools:
- **Sources and projects:** `list_sources`, `list_projects`, `create_project`, `switch_project`, `get_scene`, `update_scene`.
- **Recording:** `start_recording` (with `max_seconds` as a safety stop), `stop_recording`, `get_status`, `add_marker`, `get_preview_frame` (a JPEG of the screen or camera).
- **Takes:** `list_takes`, `get_take`, `rate_take`, `trash_take`.
- **Transcripts:** `transcribe_take`, `transcribe_takes`, `get_transcript` (with title and segments), `segment_take`, `search_transcripts`, `get_transcription_settings`, `update_transcription_settings`.
- **Maintenance:** `rescan_project`, `recover_takes`.

Interrupted takes are recovered automatically when the server starts.

When Snatch Cam.app is running, `snatch mcp` relays to it over 127.0.0.1. The endpoint and token are in `~/Library/Application Support/Snatch Cam/mcp-endpoint.json` (mode 0600). Otherwise `snatch mcp` runs its own engine, and permissions then belong to whatever launched it (the terminal, or Claude Code).

## Reliability

| What | How |
|---|---|
| One clock | Everything is timestamped on the host clock. t0 is set 0.5 s in the future, after every source is delivering, so every file starts at exactly 0. |
| Audio drift | Each audio device is resampled onto the host clock (`DriftCorrector`). The Volt 1 runs at −68 ppm, which would otherwise slip ~245 ms per hour. |
| Constant frame rate | Screen frames are paced onto exact 1/fps slots. When the screen is idle, the last frame is repeated. |
| Crash safety | Movies are fragmented every 2 s and WAV headers are patched every second. `snatch recover` (automatic in the app and in MCP, in the background) finishes interrupted takes; one it cannot finish stays interrupted, says why, and is retried. |
| Frame rate match | If the camera runs at 29.97 or 59.94, the screen is paced at the same NTSC rate, and timecode tracks carry the matching frame duration. One rate per take means Resolve never drops or repeats frames. |
| Sleep | While recording, the Mac and its displays are kept awake. Sleeping displays are woken before a take, because a sleeping display disappears from the display list. A forced sleep (lid closed, Apple menu › Sleep) during a take is marked in it, in the app and `snatch record` alike: the files have a cut there. |
| System audio timing | Tap timestamps are shifted by the output device's latency (28 ms on MacBook speakers), so SYSTEM.wav lines up with when sound is heard. Measured mic vs. system: 0.3 ms. |
| Health | `snatch record` shows each source's fps, encoder backlog, peaks and disk time left, with warnings. They are saved into the take's `problems`. |

## Dev tools

- `snatch selftest-drift [--clicks] [--ppm -68] [--jitter-ms 0.3] [--no-dropout]`: runs the resampler against a simulated drifting device; prints PASS or FAIL and exits 1 outside its limits.
- `snatch tap-probe`: counts system-audio callbacks per 250 ms.
- `scripts/verify-take.sh DIR`: checks per-file duration, frames, gaps and timecode.
- `scripts/crash-test.sh DIR SECS -- …`: runs a take and `kill -9`s it after SECS seconds, then verifies it.
- `scripts/unique-frames.sh FILE`: counts frames whose content actually changed (true content fps).
- `scripts/make-avsync.sh OUT.mov`: writes a 20 s test video with a white flash and a beep at every whole second.
- `scripts/avsync-test.sh DIR OUT.mov -- …`: records while that video plays and has `scripts/av-sync.py` measure how
  far each recorded beep lands from its flash. `scripts/frame-counter.html` is a page that shows a running frame
  number, to record and count.

The scripts use the release build of `snatch` if there is one, else the debug build. They need `ffmpeg` (with
libx264), `ffprobe` and `ffplay`, plus `python3` with `numpy` for `av-sync.py`. `crash-test.sh` and `avsync-test.sh`
reuse DIR: they delete it first, but only if it holds a `take.json` and nothing but a take's files.
- `SNATCH_HOME=/tmp/x snatch …`: uses a throwaway library. API keys still come from the login Keychain, read-only: such a run cannot replace or remove a saved key (set the provider's environment variable to use another).

## Error reporting (Sentry)

The app reports crashes, app hangs, and every error shown in the bottom message bar (`Sources/SnatchCam/Telemetry.swift`). Where they go depends on the build:
- **With a DSN:** put your Sentry project's DSN in a `.sentry-dsn` file (git-ignored; `#` comment lines are fine) or in `SNATCH_SENTRY_DSN` before running `scripts/build-app.sh`. The DSN is written into the app's Info.plist, the script prints where it came from, and the app reports there. A plain `SENTRY_DSN` is ignored at build time, since it may belong to another project.
- **Without one:** the app reports only to Sentry Local on this Mac (`sentry local serve --open`, localhost:8969), and nothing leaves the machine.

```
open "dist/Snatch Cam.app" --args --sentry-test   # send a test error
```

Before anything is sent, home-folder paths, volume and device names, the user and computer name and anything key-shaped are removed from the text; errors that are the app working as intended (a project name already taken, a missing key or permission) are not reported; network breadcrumbs are off. **Settings › Privacy › Send crash and error reports** switches all reporting off.

`SENTRY_DSN` in the environment overrides the built-in DSN (an empty value counts as not set); `SENTRY_SPOTLIGHT` is honoured only for a localhost URL; `SENTRY_DEBUG=1` shows SDK logs. The message bar's copy button copies the error with the app and macOS versions.

## License

MIT, see [LICENSE](LICENSE).
