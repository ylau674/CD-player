# Architecture

CD Player is a thin SwiftUI/AppKit app over a Swift package, `CDKit`, which
contains all player logic. `CDKit` in turn sits on a small C library,
`CDAudioCore`, for the parts that Swift cannot or should not do: optical
`ioctl`s and the real-time Core Audio path. The app target has almost no logic of its own. Everything below the window is
testable offline with fake drives and engines.

```text
┌──────────────────────────── App (CDPlayer.app) ────────────────────────────┐
│ CDPlayerApp ─ scenes            PlayerCommands ─ menus/shortcuts            │
│ PlayerWindow ─ borderless, anchored resize   PlayerView ─ display + meters │
│ TransportButton ─ NSButton, click vs hold                                   │
└───────────────────────────────────┬────────────────────────────────────────┘
                                    │ @ObservedObject
┌───────────────────────────── CDKit (Swift) ────────────────────────────────┐
│ PlayerModel (@MainActor) ─ transport, display clock, meter model, policy    │
│   ├─ OpticalDriveService ← MacOpticalDriveService (IOKit + DiskArbitration)│
│   │     ├─ OpticalRegistry / CD and SACD TOC parsers ─ registry + raw data  │
│   │     └─ PlaybackMediaFacts ─ media ID and replacement generation         │
│   │     └─ DiskEjectRequest ─ unmount (no force), then eject                │
│   ├─ DiscSession / SACDDiscSession ─ host-owned open, checks, speed, reads  │
│   │     ├─ DiscReadRecovery ─ C2-aware single pass (default) or retry       │
│   │     └─ RawCDReader : CDSectorSource ─ read-only /dev/rdiskN             │
│   ├─ PlaybackSourceProvider ─ bundled CD / optional SACD source             │
│   ├─ PlaybackEngine ← CoreAudioPlaybackEngine (demo or contract PCM)       │
│   ├─ AudioLevelSource ← CoreAudioLevelSource ─ atomic source-peak reads    │
│   ├─ AudioLevelMeter ─ dBFS segments, fall and peak hold                   │
│   ├─ OutputRateControl ← CoreAudioOutputRateControl ─ source-rate switch   │
│   └─ SleepPreventing / SystemPowerMonitoring ─ stay awake, pause on sleep  │
└───────────────────────────────────┬────────────────────────────────────────┘
                                    │ C ABI
┌────────────────────────────── HDCD (C) ────────────────────────────────────┐
│ Pinned BSD-licensed libhdcd decoder, called only on the PCM producer       │
└───────────────────────────────────┬────────────────────────────────────────┘
┌──────────────────────────── CDAudioCore (C) ───────────────────────────────┐
│ CDDiscReader.c ─ CD ioctls + read-only 2,048-byte data-sector reads        │
│ AudioPlayback.c ─ output choice, rate set/restore, HDCD producer, IOProc   │
│ AudioLevels.c ─ atomic source peaks, outside the render callback           │
│ PCMBuffer.c ─ 15 s SPSC ring, 16- or 32-bit, pages returned when stopped   │
└────────────────────────────────────────────────────────────────────────────┘
```

## Modules

| Target | Kind | Purpose |
|---|---|---|
| `CDPlayer` (`App/`) | macOS app | The window, display, buttons and menus. It creates one `PlayerModel` with the real services, manages the optional extension store, and calls `shutdown()` before quitting. |
| `CDKit` | Swift library | The player model, drive discovery, host-owned CD and SACD sessions, CD read recovery, bounded SACD Master TOC identification, DVD/BD candidate classification, playback contract and host adapters, bundled CD playback provider, optional extension store, playback, wired-output discovery and selection, output-rate control, HDCD preference persistence and power handling. SACD area parsing and PCM conversion belong to an optional SACD extension, which is developed privately and not part of this repository. |
| `PlaybackSourceABI` | C library product | Versioned C contract (1.2) for native playback providers, including CD Audio host services and confirmed SACD media facts. |
| `HDCD` | C target | Pinned libhdcd decoder; source and BSD license are vendored under `Packages/CDKit/Sources/HDCD`. |
| `CDAudioCore` | C library | Read-only CD and 2,048-byte data-sector I/O, Core Audio, PCM ring, demo tones, source peaks and producer-side HDCD integration; an opt-in callback checksum supports audible validation without checksum work in ordinary playback; no Swift dependencies. |
| `AudioCheck` | executable | Read-only discovery, inspection and configuration snapshots; offline before/during/after comparison; a separately activated silent disc pipeline, optionally targeting a wired `--output-uid` or with HDCD decoding off (`--hdcd-off`), that reports each run's HDCD state, physical output depth and rendered checksum; and a developer-only, read-only PCM capture of one track to a WAV file (`--capture-pcm`). |
| `HDCDCheck` | developer executable | Converts interleaved S16LE PCM with the pinned libhdcd decoder for comparison with FFmpeg's `hdcd` filter, used by the temporary-sample check script; with `--seek-gaps`, measures how much audio passes between a decoder reset and the next HDCD packet. |
| `OpticalCheck` | executable | A hardware check: drive and TOC listing, notification watching, a read check, and a deliberate eject. |
| `CDKitTests` | Swift Testing | Offline tests using fake sector sources, drives, engines, recovery records, and injected power and output events. |
| `AudioCheckTests` | Swift Testing | Hardware-free snapshot, comparison, capture-consistency and CLI-isolation tests. |
| `CDPlayerUITests` | XCTest | Native view tests for layout, scrolling, menu, accessibility, audio-level window sizing and when the meters measure, with hardware-free fixtures; also checks the About-panel credits against the vendored libhdcd licence. |
| `Tools/cdprobe` | C tool | The original stand-alone, read-only probe for one disc, kept for reference. |
| `Tools/check-hdcd-ffmpeg.sh` | shell script | Downloads an FFmpeg FATE HDCD sample into a temporary directory, compares decoded PCM byte for byte, and removes the sample and outputs on exit. |

## Playback source boundary

The `PlaybackSourceABI` product defines a C-only provider table and opaque
source handles, with version and structure-size checks. Its contract fixes the
media-generation token, host-owned read-only sector callback, source-rate PCM
layout, contiguous transport timeline, bounded reads, cancellation and
close-after-failure semantics. The corresponding Swift values and protocols
in `CDKit` let host code and fakes exercise the contract without crossing the
binary boundary with Swift objects.

Version 1.1 added a host-owned read request on each source read, per-read
track/concealment/unverified status, typed refused/gone/medium errors, and
optional CD Audio host services: the verified table of contents, and recovered
reads of 1–33 sectors inside one audio track. Version 1.2 adds confirmed-SACD
media facts, sector count and the host-selected PCM output rate needed by the
SACD provider.
See [Playback source contract](PLAYBACK_SOURCE_ABI.md) for the rules.

The optical host attaches a stable playback media ID and replacement
generation to registry metadata, then maps it to the contract's coarse media
kind without reading sectors. DVD/Blu-ray metadata alone cannot identify an
SACD. After explicit Play, `SACDDiscSession` performs a bounded Master TOC
signature probe; an installed SACD extension validates the stereo-area TOC
and owns the playback timeline. Extensions are installed per user from
single-file `.cdplayerext` packages or bundle folders; a confirmed SACD
without an enabled extension reports
`EXTENSION REQUIRED`.

## CD playback plug-in

CD playback goes through the playback-source contract, with the provider
shipped as `Contents/PlugIns/CDAudioProvider.bundle`:

- `CDAudioProvider` is a thin C provider (`Sources/CDAudioProvider`) with no
  Swift or CDKit code. It exports only `cdplayer_source_provider_v1`, builds
  the timeline from the host's verified table of contents and maps frames to
  whole-sector reads of at most 33 sectors through the `read_cd_audio` host
  service. It never sees `DiscSession` or the device.
- `PlaybackPlugIns.bundledCDProvider()` (`PlaybackPlugIn.swift`) loads it the
  first time Play needs it. `PlaybackPlugInLoader` refuses a bundle or
  executable that resolves outside `PlugIns`, then checks with Security that
  the plug-in's signature is valid, that the app's own signature (including
  nested code) still seals it, and that both have the same team (both ad hoc
  locally). Only then does it `dlopen` and validate the descriptor. A loaded
  provider stays mapped. `CPlaybackSourceProvider`, `CPlaybackSource` and
  `CHostBridge` wrap the C table, serialize calls and give the provider the
  host services as C callbacks.
- `DiscSessionPlaybackHost` supplies the host services from the open
  `DiscSession`: media validation, the table and recovered audio through
  `readForProducer`. Read recovery, retry policy, C2 concealment, drive speed
  and the raw device stay in the host. Raw sector reads are refused.
- `PlaybackSourcePCMAdapter` presents the contract source to the C producer as
  a `PCMSource`, carrying the producer's read context and mapping typed
  failures back to the existing `CDReadError` kinds and messages.
  `DiscPCMSource` wraps the three for the engine. Four-channel discs skip the
  provider and are refused by C as before.

There is no built-in fallback: if the plug-in is missing, altered or cannot
load, Play fails with a short error ("The CD playback plug-in is missing.",
"…is not signed with this app." or "…cannot be loaded.") and the detail is
logged under the `PlugIns` category. The app keeps the hardened runtime but has
`com.apple.security.cs.disable-library-validation`
(`App/CDPlayer.entitlements`). The CD provider is sealed into the app; the
optional provider path uses a separate strict signature and trust check.

`PlaybackExtensionStore` installs extensions as bundles in the user's
`~/Library/Application Support/CDPlayer/Extensions/` directory. A package is
either a single `.cdplayerext` file, an Apple Archive of the signed bundle
that `PlaybackExtensionArchive` expands into a hidden staging bundle, or a
bundle folder, which is verified and then copied there. Expansion creates only
directories and regular files under `Contents/`, with modes 0755 or 0644, and
enforces size, entry and path limits; links, owners, flags and extended
attributes are never applied. The staged bundle's manifest, paths, notices,
ABI and signature are validated before it is moved into place, and again
before loading. The default trust policy requires the same nonempty Team ID.
`review(from:)` verifies a package and reports the installed package it would
replace; `install(_:)` re-stages it, refuses it if its manifest or signature
changed since the review, and swaps it with the installed bundle using
`renamex_np(RENAME_SWAP)`. `install(from:)` never replaces. Identifiers and
package names that match an installed package only when case is ignored are
refused, because the Extensions folder is normally on a case-insensitive
volume where they name the same path. The store
persists enablement and requires a restart after install, replacement,
disable or removal. Loaded libraries remain mapped for the process lifetime;
replacement, removal or disable never hot-unloads code.
`PlaybackExtensionManager` supplies the open panel, drag and drop, the
confirmation for ad-hoc or replacing packages, and the enable/disable and
removal UI. The app's `Info.plist` exports the
`io.github.ylau674.cdplayer.playback-extension` type for the `cdplayerext`
extension. Provider retrieval awaits the store's serial
utility queue, so filesystem, signature and `dlopen` work do not block the main
actor. A pending restart prevents the current process from loading a changed
extension; Play then reports `PlaybackExtensionStoreError.restartRequired`
("Restart CD Player to apply extension changes.").

Since 1.7.0, both Release and Debug apps explicitly opt into locally signed
extensions. The store defaults this policy off for other callers; its
`allowAdHocDevelopmentExtensions` API name and existing approval preferences
are retained for compatibility. Both host and extension must have valid
ad-hoc signatures with no Team ID. Installation requires explicit per-build
approval; the store compares the
source and staged signatures and persists the approved code-directory hash.
Listing, enabling and first loading reject an unapproved or re-signed build.
Removing the package revokes its approval, including invalid packages.
Ad-hoc signatures establish integrity, not publisher identity. These pins are
user-writable preferences, not protection against someone who can
replace both the package and preferences.

An extension written in Swift must not load a second copy of the host's
Swift modules under their original names, or both binaries register duplicate
Swift/Objective-C runtime classes. An extension that reuses `CDKit` code builds
it in a separate package graph with SwiftPM module aliases. Only the C ABI
crosses the boundary; the source handle owns its exported track table until
close.

**Signing deviation:** the app retains
`com.apple.security.cs.disable-library-validation` and enforces strict
signature checks in the host, rather than keeping library validation enabled.
A Team-ID-signed host requires extensions with the same nonempty Team ID;
an ad-hoc host has the approval-and-pin policy above in both configurations.
Neither host-side policy is equivalent to
kernel library validation, and validation followed by loading still has a
check-to-load window. `AudioCheck` and the tests link the same C provider statically and
reach it through `PlaybackPlugIns.linkedProvider`, so they cross the same C
boundary.

The `AudioCheck` executable has a thin `AudioCheckCommand` entry-point target
and a separate, testable `AudioCheck` implementation target. Tests do not link
the command's async main, avoiding a generated entry-point symbol collision
in optimized binaries built by SwiftPM's native build system.

`AudioCheck --capture-output-state` uses an isolated Core Audio property reader,
not the playback engine or preferences adapter. Two matching reads are required
before writing a versioned JSON snapshot. Its HAL and file I/O use a dedicated
serial worker queue rather than the main actor or cooperative executor.
`--verify-output-state` only reads
snapshot files: it checks complete virtual/physical ASBDs, rates, ownership,
running state, protected controls, default routes and other captured wired
devices. It uses the production pure stereo-format selector to predict the
UID-targeted route, without calling any setter. These modes reject playback
and disc arguments before doing work; they do not change the existing silent
pipeline's activation policy.
`--recover-output-rates` is the exception: it reads the saved
`ChangedOutputRates` records and calls the same `CoreAudioOutputRateControl`
recovery that the app runs at launch, so it may write device rates and stream
formats. It is used only for approved crash-recovery tests.

## Playback data flow

1. **Detection.** `MacOpticalDriveService` registers IOKit arrival and removal
   notifications and Disk Arbitration media notifications. It publishes an
   `OpticalSnapshot`: CD media gets a `CDTableOfContents` from registry
   metadata; nonblank DVD and Blu-ray media are labeled possible SACD
   candidates from registry type and size. Detection does not read sectors.
   The Play control is available for a candidate, but track navigation stays
   disabled until Play. Discovery never opens the device or mounts.
2. **Identification and timeline.** For a possible SACD, Play opens the
   host-owned `SACDDiscSession` and performs a bounded Master TOC signature
   probe. A non-SACD candidate is rejected as `NOT AUDIO CD`. Once confirmed,
   the optional provider validates the stereo-area TOC against host media
   facts and builds its timeline. Without an injected provider, the player
   reports `EXTENSION REQUIRED` and does not negotiate output or play.
   `Disc` maps CD audio tracks or provider-validated SACD tracks to a frame
   timeline, skipping data tracks and session gaps. CD format is
   44.1 kHz, 16-bit stereo (588 frames per sector); SACD format is 24-bit PCM
   at 88.2 kHz when the selected output supports it, otherwise 44.1 kHz.
   Previous, Next, ±10 s and elapsed time use the source's frame rate.
3. **Host session.** For a CD, `PlayerModel` opens a `DiscSession` after
   checking the selected media. For an SACD candidate, it opens a
   `SACDDiscSession` on its serial executor. The host checks media identity
   and bounds the Master TOC signature probe; the extension parses the
   stereo-area layout. The session:
   - opens `/dev/rdiskN` read-only;
   - revalidates the CD TOC, or validates the SACD candidate and bounded
     Master TOC signature;
   - for CDs, probes C2 support and requests the minimum audio speed;
   - for SACD, requests the reported minimum data-disc speed before extension
     sector reads.

   The session is kept while paused. It is closed, and the speed restored and
   verified, on Stop, Eject, sleep, quit, a drive change, or when the disc is
   removed or replaced.
4. **Production.** For CDs, `CoreAudioPlaybackEngine` wraps the session in a
   `DiscPCMSource`, which opens the bundled CD provider through the playback
   contract and hands it to `AudioPlayback.c` as a `CDPCMSource` callback.
   An injected SACD provider uses the same contract and shared producer;
   `SACDSessionPlaybackHost` exposes only confirmed, bounded host sector reads.
   The extension's source produces signed 24-bit PCM on the producer thread,
   outside the HAL callback. The callback
   only consumes the preallocated ring. For CD sources it scans HDCD packets. With Playback > Decode HDCD enabled
   and a physical route of at least 20 bits, it holds the existing 2-second
   startup window before deciding whether effectful packets justify decoding.
   With the preference off, or a narrower/unknown output, detection continues
   without the hold or decoding. Non-effectual and ordinary PCM is shifted
   exactly into Int32; active decoding starts at the next track boundary if
   discovered later. The engine records the first decoded frame, and its
   snapshot reports decoding only once the playing position reaches it,
   because the producer runs up to a buffer ahead of playback. The producer
   writes to a fixed ring of 661,500 stereo frames: 15 seconds at 44.1 kHz
   and 7.5 seconds at 88.2 kHz. When the ring is above
   its low-water mark, the producer waits on a condition variable for the
   predicted drain interval (capped at 100 ms); stop broadcasts to wake it
   promptly. Each start chooses
   the ring's sample width: Int32 only when HDCD decoding could begin in that
   run, and otherwise the CD's own Int16 samples, which render to exactly the
   same Float32 values and checksum. Decoding could begin whenever it is on
   and the output carries 20 bits or more, on any audio CD, because detection
   continues during play and can start decoding at a later track. Source peak measurement still uses the
   original Int16 values. A 24-bit source always uses the Int32 ring: its
   `readWide` callback returns sign-extended samples, which the producer
   range-checks and left-justifies. Its prefill, low-water mark and 10 ms
   meter slots are counted in its own frames. Pacing follows consumption, so a quiet drive is not
   kept spinning at full speed.
5. **Output.** A Core Audio IOProc, the HAL render callback, converts Int32 to
   Float32 with the exact factor 2⁻³¹. It does no allocation, takes no lock,
   does no I/O and makes no Swift call. Startup and recovery after an underrun
   wait for 2 seconds of buffered audio. An underrun outputs silence and shows
   `BUFFERING`. Sources that do not tolerate long read stalls stop with an
   error after 10 seconds without progress; a source that declares
   long-read-stall tolerance, such as an SACD extension, keeps buffering until
   its kernel read returns. With System Default selected, when the default device
   cannot take 44.1 kHz stereo on a single stream, an AUHAL output unit's
   render callback does the same conversion under the same rules and
   macOS converts the rate and channels (`CDDeviceInfo.converts`). The
   conversion is exact for a sample with at most 24 significant bits, which
   covers every undecoded or no-effect sample (at most 16). libhdcd's
   gain-adjusted results can carry more, so they are rounded to Float32's 24
   bits, an error far below one 20-bit step.
   Short Previous/Next clicks while playing request a quiet cutoff before
   restarting. The callback tracks each channel's last output sample, finds
   its next zero/sign crossing and keeps the nearer original sample before
   emitting silence. It adds no fade, gain or interpolation. The source-frame
   budget is `floor(sampleRate * 25 / 1000)`; a following silent callback
   acknowledges the crossing buffer's handoff. The audio worker waits only
   until that acknowledgement or the request's original 25 ms monotonic
   deadline, then performs the existing teardown and exact-frame restart.
   Repeated requests do not extend the deadline. If no crossing is found
   before the limit, the cutoff is forced. This is a best-effort transport
   boundary, not a guarantee of inaudible switching. Source checksums still
   describe consumed source PCM, before transport silence is applied.
6. **Meter.** `CoreAudioLevelSource` reads the current run's atomic table
   directly, without entering the audio worker. `PlayerModel` samples the
   slots at the latency-adjusted display position and applies the meter's
   segment thresholds, fall and peak hold. The meter reports the hold only
   at or above the bar's top segment, and the view draws it in the power
   button's red. Playback snapshots distinguish intentional HDMI/DisplayPort
   lead-in silence from advancing source audio.
   Once fully shown, the meters read on a plain 10 Hz main-run-loop timer
   only while playing and while the player window is visible (not hidden,
   miniaturized, fully occluded or off-screen); the 200 ms status poll does not
   touch the meter. `AudioLevelMeterDriver` runs that timer and hands on a
   reading only when a lit or held segment changes. AppKit's
   `AudioLevelBarsView` then recolours only the segments that changed. Each
   segment is its own rounded Core Animation layer with implicit animations
   off, so the app draws nothing as the levels move, and the SwiftUI player
   view is not updated: a SwiftUI `TimelineView` had re-rendered and laid out
   the whole view on every frame. Any other player change reads once and stops the timer
   when the meters are no longer live. Hiding the window clears the meter, and
   showing it again starts with a fresh reading. The meters sit inside the
   player panel, below the transport buttons.
   `PlayerWindow` alone sets the window height to show or hide them, with
   absolute heights and its top edge fixed. The SwiftUI content reports only
   its minimum size, and the panel fills whatever height the window has.
   `PlayerWindow` tells `PlayerModel` the meters are fully shown when the
   latest show's resize, or with Reduce Motion its fade-in, ends. Hiding them
   clears that at once, so nothing is read while the window extends, shrinks
   or is closed. It also tracks AppKit occlusion, window movement across
   screens, miniaturization, ordering and app hide/unhide notifications;
   `PlayerModel` reads only when the window is both fully shown and visible.
   The borderless window validates the native Minimize menu action and
   handles `performMiniaturize` by calling `miniaturize` directly: the
   standard implementation expects a title-bar button. Native Dock
   minimization/restoration and their visibility notifications are preserved.
   The window is non-opaque with a clear background. Its content view is an
   `NSGlassEffectView` (clear style, 16 pt corners) whose `contentView` is the
   hosting view, resized by its autoresizing mask. CDKit's `PanelTransparency`
   holds a 0–90% transparency setting, initially 15% when no preference is
   saved, persisted as `BackgroundTransparency` in the app's defaults. The app
   delegate shares that model with the window and View menu. `PlayerWindow`
   subscribes to it and sets the glass `tintColor` to `windowBackgroundColor`
   with its opacity scaled by 1 − percentage/100, through a dynamic colour so
   the tint follows Light and Dark Mode. SwiftUI command menus cannot host
   sliders, so
   `PanelTransparencyMenuController` lazily creates the AppKit slider view
   the first time the submenu opens, then appends it with a separator after
   SwiftUI's Reset to 15% item. This avoids the slider's memory cost in
   sessions that never open the submenu. SwiftUI empties
   and refills that submenu when the View menu first opens, so the controller
   re-places the item whenever the submenu's items change, not only when
   tracking begins. `MenuTrackingSlider` tracks its own drag until mouse-up,
   because recent macOS routes `NSSlider` events to an internal view that can
   stay stuck after a release outside the menu. The slider updates the glass
   tint while the menu stays open, and VoiceOver can step it with the
   slider's increment and decrement actions.
   Text, buttons and meters retain their opacity. `PlayerPanelBackground`
   draws nothing over the glass, or under Reduce transparency a solid
   window-background rounded rectangle; Reduce transparency also disables
   adjustments without overwriting the saved level. Resize steps still
   invalidate the window shadow.
   `PlayerPalette` (`App/PlayerPalette.swift`) is built once, because the
   views skip updates with equal colours and dynamic colours are equal only
   to themselves. It uses `labelColor`, `secondaryLabelColor` and
   `systemRed`; dimmed variants scale opacity with a dynamic provider, since
   `withAlphaComponent` would fix a system colour to one appearance. Core
   Animation layers in `AudioLevelBarsView` and `OutputStatusLine` cannot
   follow dynamic colours, so they resolve them on creation, when moved to a
   window and when the effective appearance changes. They resolve label
   colours in the window's appearance (`layerColorAppearance`): on glass,
   SwiftUI gives hosted AppKit views a vibrant appearance whose label colours
   rely on vibrancy blending, which layers do not do. The red needs no
   blending, so `AudioLevelBarsView` resolves the peak hold in its own vibrant
   appearance, matching the power symbol AppKit draws there.
   View > Appearance offers Follow System, Light and Dark. CDKit's
   `PanelAppearance` stores the selection under `PanelAppearance` in
   defaults, initially `system`; invalid saved values are logged and
   repaired. The app delegate shares it with the command menu and window.
   The window subscribes to its published selection, setting only its own
   `NSWindow.appearance` to Aqua or Dark Aqua, or `nil` to resume
   inheritance from macOS. This also updates the glass tint, SwiftUI colours
   and AppKit layers. Application appearance, transparency, audio and window
   size are untouched; Reduce transparency still uses a solid fill in the
   selected appearance.
7. **Status.** `PlayerModel` polls the engine snapshot every 200 ms for the
   current frame, buffering, end of disc and concealed sectors, and derives
   every string the view shows (`trackText`, `timeText`, `statusText`,
   `formatText`). The separate `PlayerClock` notifies only when the displayed
   track or whole second changes; the AppKit `PlayerReadout` listens directly
   and redraws only changed text lines, without invalidating the SwiftUI panel.

## Concurrency model

The project uses the Swift 6 language mode with strict concurrency.

| Context | What runs there |
|---|---|
| Main actor | `PlayerModel`, all UI, `MacOpticalDriveService` callbacks, `OpticalDriveService` and `SleepPreventing`. |
| `io.github.ylau674.CDPlayer.disc-session` | A `DiscSession` actor with a custom serial executor (`DispatchSerialQueue`). Every drive `ioctl` runs here, never on the main or cooperative threads. |
| `io.github.ylau674.CDPlayer.audio-worker` | Blocking Core Audio setup, status, stop, worker joins and handle destruction. The last engine reference is released here too. |
| Producer pthread (C) | Blocking PCM reads into the ring. It can be cancelled through `cd_playback_read_cancelled`. |
| HAL IOProc or AUHAL render callback (C) | Real-time rendering only, including the bounded track-change cutoff. An atomic output gate still mutes it immediately on hard stop. |
| `io.github.ylau674.CDPlayer.output-rate`, `io.github.ylau674.CDPlayer.output-changes` | Output-rate changes and Core Audio property listeners. |
| `io.github.ylau674.CDPlayer.system-power` | IOKit system power notifications (`IORegisterForSystemPower`). |

Rules that keep this safe:

- No blocking call on the main actor or the cooperative pool.
- Stop, pause, cancellation and errors mute first, then wait for workers.
  Playing track changes alone allow the bounded quiet cutoff; its wait runs
  on the audio worker, never in the callback or on the main actor.
- Superseded or cancelled starts cannot re-enable output.
- Rapid seeks are coalesced: the restart happens 300 ms after the last seek.

## Key design decisions

- **Registry metadata for detection, the raw device only for playback.**
  This makes the app work on Macs where policy blocks mounting optical
  discs. It also lets the app avoid touching the drive until the user
  presses Play.
- **Read-only, unprivileged, no workarounds.** The app never mounts, uses
  SCSI pass-through, elevates or force-ejects. A policy refusal is shown as
  `[ERR] Access denied` and is not retried.
- **Single pass by default** (`DiscRetryPolicy.singlePass`). Each block is
  read once.
  - C2-flagged samples are interpolated, and failed blocks are split into
    single-sector reads to isolate the bad sector.
  - This keeps the drive quiet and slow, like a hardware player.
  - The hybrid `.retry` policy, which re-reads flagged blocks when the buffer
    has time to spare, remains available for testing (`AudioCheck --retry`).
  - Without C2, reads stay unverified rather than being re-read.
- **Shared, not exclusive, output.** The app does not use hog mode, so the
  volume keys work. It refuses to play only if another app has exclusive use
  of the output.
- **Playback memory only while playing.** The ring and the HDCD start-up
  buffers are anonymous mappings, sized once when the engine is created.
  Each start claims only the pages it needs (`madvise(MADV_FREE_REUSE)`);
  Pause and Stop, after the workers have joined, return them to macOS
  (`MADV_FREE_REUSABLE`), so they leave the app's footprint at once. The
  HDCD start-up pages are returned as soon as detection decides. A sanitized
  build poisons unclaimed bytes, so a write outside the claim fails the
  tests. Output inspection is a static Core Audio query and creates no
  playback engine or ring.
- **Source format from the disc.** A CD stores no sample-rate or bit-depth
  field. Each TOC track's control bits only mark it as audio or data, two- or
  four-channel, and with or without pre-emphasis. The Red Book fixes audio
  at 44.1 kHz and 16 bits, so `CDTableOfContents.audioFormat` is Red Book
  audio with the declared channel count. `PlayerModel.sourceFormat` passes
  it to output inspection, discovery and the rate switch, and
  `CDPCMSource.format` passes it to C. The C pipeline declares what it can
  carry unchanged: `cd_source_format_supported` accepts 44.1 kHz, 16-bit
  stereo, and 24-bit stereo PCM at 44.1 or 88.2 kHz for sources that declare
  it. `cd_playback_create_source` refuses anything else with
  `CD_FORMAT_UNAVAILABLE` before touching an output.
  An SACD extension's source produces PCM at the host-selected rate; the
  host does not resample it. The output rate, the
  format checks and the labels all follow the source rate. Pre-emphasis is
  detected but still played as recorded. HDCD and MQA-CD discs are Red Book
  containers, so they are detected as 44.1 kHz, 16-bit sources. Once a
  playback run finds HDCD, `PlayerModel` keeps that for the loaded disc until
  it is ejected or changed; the status line then reads `HDCD …`, and the
  source text names the depth played, 16-bit or 20-bit once the audio being
  played is decoded.
- **Output rate and formats.** Play sets the chosen wired output to the
  source's native rate and a compatible PCM stream format, or requests the
  rate on the System Default device when it offers it. User Pause stops the
  workers and returns the read-ahead pages without releasing the configured
  output or restoring its rate and stream formats. Resume rechecks its device,
  rate, ownership, data source and format before reusing it. Stop, eject,
  end-of-disc, output changes and quit restore the saved configuration,
  including a USB DAC's original physical bit depth. An explicitly kept rate
  retains the existing output-rate switch behavior.
  - Before changing the rate, the original is saved in CFPreferences (domain
    `io.github.ylau674.CDPlayer`, key `ChangedOutputRates`).
  - After a crash, the next launch applies the existing recovery rules to the
    saved formats. If macOS holds a restore during sleep, it is retried after
    wake and Play waits until recovery finishes.
- **Power.** While playing, a user-initiated `ProcessInfo` activity prevents
  idle sleep. On a forced sleep, the player pauses and closes the session
  before acknowledging. After wake, the paused position is kept if the same
  TOC reappears.
  - Once sleep begins, macOS can hold an output change until wake, so the
    pause uses `cd_playback_stop_before_sleep`. A rate or format restore that
    does not finish marks the output's record for recovery instead of
    failing. At wake the same recovery as at launch finishes it; Play waits
    for it.
- **Vendored-code exception.** The only third-party code is pinned,
  BSD-licensed libhdcd under `Packages/CDKit/Sources/HDCD`; it has no runtime
  package-manager dependency. Its licence requires its notices in binary
  distributions, so `App/Credits.rtf` carries them into the standard About
  panel, and `CDPlayerUITests` checks they match the vendored `LICENSE`. The
  app otherwise uses Apple frameworks: SwiftUI, AppKit, IOKit,
  DiskArbitration, CoreAudio, AudioToolbox and OSLog.

## Logging

Logs use the unified log subsystem `io.github.ylau674.CDPlayer`, with the
categories `Player`, `Disc`, `DiscRead`, `Audio`, `Optical`, `Power` and
`Lifecycle`. The display shows only short errors; the technical detail goes to
the log:

```sh
log stream --level info --predicate 'subsystem == "io.github.ylau674.CDPlayer"'
```

The following are logged:

- Slow (≥ 0.5 s) or failed raw reads.
- `BUFFERING` changes.
- Per-run totals (underrun frames, concealed sectors) whenever playback
  stops.

## Where to change what

M6.1 moves the source format beside the power button. Row 2 contains
`OutputStatusLine`, an AppKit view with separate status and output-selector
accessibility elements. `OutputLineLayout` computes fit, scrolling and
Reduce Motion truncation; the selected output menu lists the wired Core
Audio entries, identified by UID and labelled by transport, then System
Default.
`CoreAudioOutputRateControl` discovers live wired, wireless and virtual
outputs; `PlayerModel` filters the list to the supported wired transports,
shows unsupported 44.1 kHz/stereo devices disabled with a reason, and
remembers the selected UID. M6.3b routes external wired entries by that UID.

M6.3a adds `OutputTarget`, passed from `PlayerModel` through
`PlaybackEngine` and `OutputRateControl` to `CDOutputTarget` in C:
`.builtIn` is the 1.0.0 rule and `.systemDefault` the macOS default output.
The menu ends with a separator and the System Default entry
(`OutputChoice.systemDefault`), saved as `SelectedAudioOutputIsSystemDefault`.
`PlayerModel.moveOutput` restarts playback at the same frame when the
target changes while playing, and `followDefaultOutputChange` moves
playback to a default the user chose, or pauses with "OUTPUT LOST" when the
previous default disappeared. `OutputTransport.symbol(usesSpeakers:)` maps
each connection type to the SF Symbol used by the menu and the rate icon.

M6.3b adds `.device(uid:)` through the same engine and rate-control
interfaces. C resolves the UID again at inspection and playback start,
validates that the device is live, wired and able to provide 44.1 kHz stereo,
then shares it without hog mode. Rate changes are recorded and restored for
that UID. Multi-stream outputs use AUHAL, whose channel map sends stereo to
the device's preferred output channels and leaves the rest silent. On the
IOProc path, a selected wired output may expose a wider Float32 stream at
44.1 kHz; the physical stream must be PCM with at least 16 bits and enough
channels. The pure `cd_audio_format_supports_native_playback` predicate is
shared by runtime validation and offline format tests. The mapped renderer
(`cd_ring_render_mapped`) preserves PCM checksums and silences unused channels
and EOF tails in both interleaved and planar tests. Silent CD checks pass on the PRO X, WALKMAN and a Samsung HDMI output with
one 8-channel stream. The owner confirmed distinct left/right playback on
the wired PRO X and through the HDMI receiver. Actual multistream AUHAL
layouts remain unvalidated. For a chosen single-stream output, C applies
the first advertised stereo Float32 virtual format with a stereo integer
physical format at the source rate, after saving both originals in the rate
record. `OutputRateRecovery.c` writes the physical format first and the
virtual format only when it is still wrong, then writes back a physical
format that the virtual write replaced. On a USB DAC, a virtual write
re-picked the physical bit depth.

M6.4 handles output loss and volume-key behavior. If a selected output
disappears, the player pauses, selects the next fallback and shows `OUTPUT
LOST`; reconnecting does not resume playback. A saved output missing at launch
is named the same way. While a saved wired output is missing, a successful
Play on the shown fallback saves the fallback (`PlayerModel.adoptFallbackOutput`),
so later launches don't repeat the notice; choosing the ticked fallback saves it
too. A saved System Default, or a saved output that is listed but disabled,
is never replaced this way. While playing on a directly
selected non-default output, `VolumeMirror` copies volume and mute changes
between that device and the macOS default when both expose host controls.
Starting the mirror aligns the default's level to the playing output, but
does not align mute; the resulting level is not restored when playback stops.
The mirror does not alter CD samples.

HDMI and DisplayPort starts include a one-second silent lead-in for receiver
rate lock. It does not consume source frames or count as an underrun. A
sleep-specific stop preserves the paused position and attempts restoration
before sleep; if macOS defers a format change, the saved record is recovered
after wake and playback stays gated until recovery completes. Display sleep
is different from system sleep: the Samsung TV can become silent while macOS
continues to report its HDMI output, so the app cannot detect that condition.

M6.5 acceptance passed on the available hardware: built-in wired output,
PRO X, Sony WALKMAN, N-50 USB, Samsung HDMI, WH-1000XM3 Bluetooth and AirPlay
to another Mac. The PRO X microphone remained idle and its input and sidetone
controls stayed unchanged through playback. DisplayPort and Thunderbolt were
not available to test; actual multistream AUHAL layouts also remain
unvalidated.

The name's space is never wider than `maximumNameWidth`, which `PlayerView`
sets to half of the whole 390 pt row (`PlayerView.rowWidth`), whether or not
the rate icon is shown. When the output name overflows the space between
the status and the menu indicator, or that maximum, Core Animation moves two copies of the name inside a clipping
layer, without a per-frame app timer. The status, the indicator and the rate
button are outside the moving layer and never move. The selector's click
target is the whole fixed name space plus the indicator, so it does not
follow the name. Status changes only move the start of the name space and
keep the scroll phase; a new name, fitting text, Reduce Motion and window
occlusion restart or stop the animation.

The same Core Audio change monitor refreshes the output catalog when devices,
default output, rates, streams or transport properties change. A
`UserDefaultsOutputSelectionStore` persists only the preferred UID. If it is
absent, the model selects the wired default, then built-in, then the first
supported wired output; reconnection restores the saved selection while
stopped or paused.

| Change | Start in |
|---|---|
| Layout, colours, buttons, audio-level meters | `App/PlayerView.swift`, `App/PlayerPalette.swift`, `App/TransportButton.swift`, `App/OutputStatusLine.swift`, `OutputLineLayout.swift` |
| Window, Liquid Glass host, panel preferences | `App/PlayerWindow.swift`, `App/PanelTransparencyMenu.swift`, `Sources/CDKit/PanelTransparency.swift`, `Sources/CDKit/PanelAppearance.swift` |
| Menus and shortcuts | `App/PlayerCommands.swift`, `App/CDPlayerApp.swift` |
| Transport rules, display strings, drive selection | `Sources/CDKit/PlayerModel.swift` |
| Drive or disc discovery, eject | `MacOpticalDriveService.swift`, `DiskEjectRequest.swift`, `CDTableOfContents.swift` |
| Source format detection, supported formats | `CDTableOfContents.swift`, `AudioSourceFormat.swift`, `cd_source_format_supported` in `AudioPlayback.c` |
| Read policy, C2, error concealment | `DiscReadRecovery.swift`, `DiscSession.swift` |
| Buffer size, prefill, pacing, render path | `Sources/CDAudioCore/AudioPlayback.c`, `include/CDAudioCore.h` |
| Source peak table | `Sources/CDAudioCore/AudioLevels.c`, `AudioPlayback.c` |
| Meter model and display position | `Sources/CDKit/AudioLevels.swift`, `PlayerModel.swift` |
| Output selection and rate switching | `AudioPlayback.c`, `CoreAudioOutputRateControl.swift` |
| Sleep and wake | `SystemPower.swift`, `PlayerModel.swift` |

The full behaviour specification for each area is in the
[development log](DEVELOPMENT_LOG.md).
