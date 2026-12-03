# Playback source contract

This is the host/provider boundary for modular playback. The current version is
1.2 (`0x00010002`). The CD Audio provider is sealed into the app at
`Contents/PlugIns`; the optional SACD provider is a separately installed
`.cdplayerext` package (see [Packaging](#packaging)).

## Discovery and open

`CDPMediaFactsV1` contains a host-generated 128-bit media ID, a generation
counter that changes on replacement, a broad media kind, mount/eject flags, a
metadata audio-track count and a sector count (zero when unavailable). ABI 1.2
adds `CDP_MEDIA_CONFIRMED_SACD`; that kind requires a nonzero sector count. The
structure contains no device path or Swift object. The host checks the media
ID and generation before handing a request to a provider and again before
source reads.

The optical host derives these facts from the existing registry snapshot. It
keeps the ID and generation stable across refreshes of the same media, changes
them when media is replaced or removed and reinserted, and reports uncertain
or still-loading contents as `unknown`. A DVD/Blu-ray registry classification
is only a broad media kind; it does not establish that the disc is an SACD.
Provider matching remains metadata-only and performs no sector reads. After
the user presses Play, the host-owned `SACDDiscSession` performs a bounded,
read-only Master TOC signature probe and sends confirmed media facts to the
provider. The provider never performs identification itself.

The host resolves the exported
`cdplayer_source_provider_v1` entry point, checks the ABI version and
descriptor size, and validates every required function pointer before calling
the provider. A provider identifier is stable and unique. `match` is
side-effect-free: it uses only the supplied facts and returns no match,
possible match or supported media plus capabilities. It must not open a
device, read sectors or perform I/O.
`CDP_CAPABILITY_TOLERATES_LONG_READ_STALLS` tells the host that a source may
remain blocked in a kernel read; the host keeps it buffering instead of
failing it at the normal no-progress watchdog. The SACD provider uses this
capability. It does not make an in-flight read cancellable. The host reads
capabilities only from the C `match` result, so a Swift provider behind a C
bridge must copy its full capability set into that result.

The host calls `open` only after the user presses Play. The provider receives
the host's read-only sector and cancellation services; it must not open an
optical device itself. The host owns the media handle, validates replacement,
and bounds every sector request.

## CD Audio host services

CD read recovery stays in the host. A CD provider receives two optional host
services; a host that does not offer them returns
`CDP_ERROR_UNSUPPORTED_SERVICE`.

- `get_cd_table_of_contents` fills `CDPCDTableOfContentsV1` with the table the
  host verified against the disc itself on open. It lists up to 99 entries in
  increasing track order, with session, start sector, sector count and audio,
  pre-emphasis and four-channel flags, plus the lead-out sector.
- `read_cd_audio` reads 1 to `CDP_CD_AUDIO_MAX_SECTORS_PER_READ` (33) whole
  sectors that lie inside one audio track. It returns 1,176 recovered stereo
  Int16 samples per sector, with the number of sectors it newly concealed and
  an unverified flag. The host applies its retry policy, C2 concealment, overlap
  reads, drive speed and sector bounds. It must receive the `CDPReadRequestV1`
  of the source read it serves.

The app's CD host refuses raw `read_sectors`, so its CD provider sees only
recovered audio. A source turns its timeline position into a track, sector and
offset from the host table, then trims the returned sectors to the frames
requested. Access refusals and media removal are final; sources report them
unchanged and never retry them.

## PCM and timeline

Version 1 accepts signed, little-endian, interleaved stereo PCM in either of
these representations:

| Source | Container | Valid bits | Alignment |
|---|---:|---:|---|
| CD Audio | 16 bits | 16 | Least-significant (identical to container) |
| Wide PCM | 32 bits | 24 | Most-significant (left-aligned; low 8 bits are zero) |

Channels are always left then right. A frame is one sample for each channel;
`sample_rate_hz` is the source rate. The host does not resample or reinterpret
source samples to satisfy an output device.

`CDPSourceInfoV1` supplies an immutable format and one zero-based, contiguous
transport timeline. The track-array pointer remains valid through
`get_source_info`; the host copies it before that call returns. Track entries
are in increasing track-number order, nonempty, contiguous from frame zero,
and their frame counts sum to `total_frames`. CD sectors, SACD areas and
physical track addresses are not transport positions.

`prepare` and `seek` accept source-timeline frame positions from zero through
`total_frames`, inclusive. Reads advance from the current position. A read
receives a host-owned `CDPReadRequestV1` with the buffered frame count and
buffering/begins-playback flags, a positive `max_frames`, and a host-owned
buffer sized for at most that many frames. `CDPReadResultV1` also reports the
timeline track of the returned frames (0 if unknown), source units newly
concealed by the read (CD sectors for CD) and an unverified flag. It may return a positive short read; that is progress, not
end-of-stream. End-of-stream is reported exactly when the cursor reaches
`total_frames`. A zero-frame read before that point, a buffer-size mismatch,
or a return larger than requested is a source error.

## Ownership, execution and errors

The host serializes provider/source calls for a handle on its source executor.
Blocking open, prepare, read, seek, stop and close never run on the main actor,
the cooperative executor or the HAL render callback. Provider matching uses
metadata only and must be bounded and nonblocking.

The provider owns provider context for the loaded module's lifetime. A
successful `open` transfers one source handle to the host; a failed `open`
returns no handle and cleans up its partial state. The host calls `stop` when
an active source is stopped, then calls `close` exactly once after success or
failure, cancellation or media replacement. `stop` is idempotent and a
stopped handle may be prepared again. `close` is terminal and reports cleanup
failure through `CDPErrorV1`.

The host's cancellation service is safe to query while a read is in progress.
Sources and host sector reads must poll cancellation during blocking work.
Before each source read, the host revalidates the media generation; a
replacement cancels the session and is reported as `CDP_ERROR_MEDIA_CHANGED`.
Every C operation returns an error status and fills the fixed-size,
UTF-8/NUL-terminated `CDPErrorV1` on failure. Read failures are typed as
`CDP_ERROR_ACCESS_REFUSED`, `CDP_ERROR_MEDIA_GONE`, `CDP_ERROR_MEDIUM_ERROR` or
a generic error, with the message and system code preserved. No Swift error, exception or
allocated message crosses the ABI.

ABI 1.2 adds `selected_output_rate_hz` to `CDPHostServicesV1`. The host sets it
to the selected SACD PCM rate (88,200 or 44,100 Hz) before provider `open`; it
is zero when no rate is selected. This lets the provider construct its PCM
source without choosing or changing the output device's rate.

The callback table and standalone input/output structures carry `struct_size`;
the fixed-size timeline entries are versioned through their parent source-info
structure. Version 1.2 requires the complete table and exact ABI version. The
host rejects older versions rather than interpreting a shorter structure as
the current layout. It must reject a missing callback, incompatible version,
malformed format or timeline, and any request/result that violates these
bounds before playback uses the source. PCM/timeline values use fixed-width
integers; in-process buffer capacities use the native `size_t`.

This C ABI is an interface, not a process or memory-safety sandbox. A loaded
provider runs with the app's privileges. The bundled CD provider must remain
sealed into the app; the optional extension is admitted only by the explicit
signature checks described in [Packaging](#packaging).

## Packaging

The CD provider is a C-only loadable bundle,
`Contents/PlugIns/CDAudioProvider.bundle`, built by the `CDAudioProvider`
target in `project.yml` and signed when Xcode embeds it. It exports only
`cdplayer_source_provider_v1`. On macOS 27.2.1 (26B131), a hardened-runtime,
ad-hoc-signed host cannot `dlopen` an ad-hoc-signed plug-in ("mapping process
and mapped file (non-platform) have different Team IDs"), so the app keeps the
hardened runtime and has `com.apple.security.cs.disable-library-validation`.

Because that turns off the kernel's check, the host performs its own before
`dlopen`, on first Play:

1. The bundle and its executable must resolve inside the app's `PlugIns`
   directory (symlinks are resolved first).
2. The plug-in's signature must pass strict validation.
3. The app's signature, validated strictly with nested code, must still seal
   the plug-in, so a replaced bundle is refused even if it is validly signed.
4. The plug-in and the app must have the same team identifier (none when ad
   hoc).
5. The descriptor must pass the ABI, callback and identifier checks above.

Any failure refuses playback; there is no built-in fallback provider. A
successful load is cached and never unloaded. The remaining gap is the short
window between the check and `dlopen`; it would need write access to the app
bundle, which already allows replacing the app itself.

An offline check on the Debug build (no disc access) confirmed: the genuine
plug-in loads in about 20 ms; without the entitlement `dlopen` is refused; a
plug-in modified after signing fails its own signature; a different, validly
re-signed plug-in fails the app's seal (`-67021`); a missing plug-in reports
"missing". `Tools/package-release.sh` refuses a release without the plug-in's
entry point or the entitlement, and verifies the signature with `--deep`.

Optional extensions are installed under
`~/Library/Application Support/CDPlayer/Extensions/`; they never modify the
app bundle. An extension is a bundle that carries its manifest, executable
and any notices its licence requires, and is signed as a whole. It is
distributed as a single `.cdplayerext` file: a compressed Apple Archive of the
bundle's contents, made with `aa archive -d Bundle.cdplayerext -o
Name.cdplayerext` after signing (and, for a notarized build, stapling). Entry
paths start with `Contents/`; only directories and regular files are allowed,
and the host applies modes 0755 or 0644 and no owners, flags or extended
attributes. The archive is limited to 64 MiB, 256 MiB expanded, 1,024 entries
and 1,024-byte paths. A bundle folder named `.cdplayerext` is also accepted
for development. The store installs the bundle as
`<identifier>.cdplayerext`. Before installing and before loading, the store
strictly validates signatures. A Team-ID-signed host requires matching
nonempty Team IDs. Since 1.7.0, both Release and Debug apps explicitly opt into
local packages when both host and package are ad-hoc signed, but installation
must be approved for each build and the package's
code-directory hash pinned. Changed/re-signed installed packages are refused
until another package is installed over them with fresh approval, or they are
removed. Installing a package whose identifier is already installed replaces
it after the user confirms the version change; an identifier that differs from
an installed one only in letter case is refused. Pins are
user-writable local preferences; ad-hoc signing does not
authenticate a publisher. The app retains
`com.apple.security.cs.disable-library-validation` so a separately signed
extension can load; the host-side checks are an explicit deviation from
library validation, not an equivalent security boundary. The store's
`allowAdHocDevelopmentExtensions` parameter still defaults to false; the app
opts in, and the existing API names and approval keys are kept for compatibility.
For a Team-ID-signed host, `Tools/package-release.sh` accepts a
`SIGNING_IDENTITY` with a Team ID.
Installs, replacements, toggles and removal set a restart-required flag. The running
process will not load changed extensions, and a loaded library is never
hot-unloaded.

An extension written in Swift should give its Swift modules names that cannot
collide with the host's (for example with a module alias), so the Objective-C
runtime never sees two classes with the same name; the C ABI is unaffected. A
source handle owns any track-entry buffer returned by `get_source_info` until
close; the pointer must remain valid after the callback returns.

## Swift contract and tests

`PlaybackSourceProvider`, `PlaybackSource`, the media facts, typed match,
format, timeline, position, block and error values in `CDKit` mirror the C
contract for host-side code and offline tests. They are not the binary plug-in
ABI; extensions use the C header in the `PlaybackSourceABI` product.

The contract tests cover ABI-version/size checks, valid CD and left-aligned
24-in-32 formats, invalid formats and timelines, frame-boundary and overflow
handling, bounded reads, short progress and exact EOF, seek, cancellation,
stale media, cleanup after failure and repeated start/stop. Host media
identification tests cover metadata classification and identity/generation
stability across refresh, replacement and reinsertion. The tests use fakes and
do not open a drive or start Core Audio.

The C `CDAudioProvider` implements the contract; `CPlaybackSourceProvider`
and `CPlaybackSource` present it to Swift, and `CHostBridge` exposes the host
services to it as C callbacks. `DiscSessionPlaybackHost` supplies those
services from the open `DiscSession`. `PlaybackSourcePCMAdapter` presents any contract source to the
shared C producer, which keeps buffering, pacing and HDCD. A parity test
compares the contract path with the previous session reader on twin fake discs
under both retry policies, including sample data, status, errors and the raw
read sequence, through the statically linked C provider. Loader tests cover
descriptor refusals, a missing `PlugIns` directory or bundle, symlink escapes,
a signature refusal that stops before `dlopen`, and an unsigned bundle refused
by the real check. Every error kind is round-tripped through `CDPErrorV1` with
its message and system code. ABI 1.2 struct layouts and constants are checked
against the Swift values.
