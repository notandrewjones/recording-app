# Decisions log

Measurements are from an M2 Pro with 16 GB RAM and ffmpeg 8.0.1, using `tools/bench`, grainy synthetic
video, and no capture hardware. "Late" means more than one frame period late with no ring buffer.

## Transport: raw video and audio on separate Unix sockets, no NUT

| Transport | Max throughput |
|---|---|
| Named FIFO | 1.25 GB/s, below 2160p59.94 v210 at 1.33 GB/s |
| Anonymous pipe | 4.1 GB/s |
| Unix socket | 8 GB/s |

At 8 × 1080p59.94 sockets held 60.0 fps and stdin pipes 58.8 fps. Frame count acts as the timestamp, so
NUT would add a muxer to write without adding information. NUT was not benchmarked.

Constraints found in testing:

- Socket writes can return `ENOBUFS` under memory pressure. This must be retried. Treating it as fatal
  truncated a frame and corrupted the stream.
- `sun_path` is 104 bytes on macOS and long paths are silently truncated, so sockets need a short directory.
- Inputs need `-probesize 32 -analyzeduration 0`. Without them, ffmpeg took over 5 s to create the file.
- `-fflags +nobuffer` must not be used. It silently discards the first frame, confirmed by per-frame MD5,
  which would put every file one frame out against its index.
- ffmpeg paces on its slowest input, so audio and video writers must be independent.

## Capacity on the M2 Pro

Full recording path: 16-channel audio, ProRes HQ, grain-heavy synthetic frames, 16 GB of RAM with other
apps open. Runs were 25 s unless noted. Repeated frames are the ones that matter.

| 1080p59.94 inputs | Repeated | Peak ring | Peak CPU |
|---|---|---|---|
| 5, in the app with preview, 60 s | 0 | Load bars near empty | 60% at sample |
| 6 | 0 | 26% | 76% |
| 7 | 0 | 60% | 94% |
| 8 | 0 | 91% | 100% |

8 is the edge, not a working number. Plan on 5 or 6 until a soak test says otherwise.

Other codecs through the same path, all without UI load:

| Codec | Inputs | Repeated | Peak ring |
|---|---|---|---|
| ProRes LT | 5 | 0 | 8% |
| ProRes Proxy | 5 | 0 | 1% |
| HEVC hardware CBR 20 Mb/s | 5 | 0 | 83% |
| HEVC hardware ABR 20 Mb/s | 5 | 0 | 46% |
| HEVC hardware CBR 20 Mb/s | 6 | 2947 | 100% |
| H.264 hardware CBR 20 Mb/s | 3 | 0 | 1% |
| H.264 hardware CBR 20 Mb/s | 4 | 1749 | 100% |
| x264 veryfast CRF 23 | 2 | 0 | 1% |

CPU stayed near 50% in the failing hardware runs, so these limits belong to the media engine.
`EncoderCapacity` warns before recording when a plan exceeds them.

Raw transport benchmarks, without audio or the ring:

| Load | Result |
|---|---|
| ProRes HQ 2160p59.94 × 1 | Clean |
| × 2 | 104 of 958 late, startup not separated |
| HEVC 50 Mb/s 1080p59.94 × 4 | Clean |
| H.264 50 Mb/s 1080p59.94 × 4 | Failed, 1353 of 1916 late, later traced to the hardware limit above |
| `prores_ks` HQ 1080p59.94 × 1 | Failed, 414 of 479 late, about 11 cores |

Each ffmpeg holds about 450–950 MB, which is not its own frame queue, since shrinking that changed nothing.
The likely source is VideoToolbox. Memory pressure stayed at warning throughout.

## One decoder thread per ffmpeg

The default v210 frame threading was the difference between collapsing at 6 inputs and holding 8. At 5
inputs it took peak CPU from 79% to 49%. Shrinking `-thread_queue_size` to 2 made things worse, so it stays
at the default.

## Software ProRes is opt-in

`prores_ks` cannot hold one 1080p59.94 stream, so falling back silently would replace a clear error
with dropped frames.

## Crash safety: fragmented MOV with 0.5 s fragments

`kill -9` at about 7 s left 420 frames, readable in AVFoundation with 16-channel audio and timecode
tracks. The file is readable while growing, about 0.5 s behind live. Power loss is not yet tested.

## Finalize must restate timecode

A stream copy changed `01:02:03;04` to `01:01:59:20`. The frame count survives but the drop-frame flag
does not. Restating `-timecode` preserves it.

## Time-of-day timecode is per input and taken from the frame's arrival time

Each input either keeps its source's embedded timecode (time of day if there is none) or always generates
time of day, for cameras whose own timecode is free-running or wrong. The choice is saved per input ID and
locked while that input records, because a file keeps the timecode it started with. A recorder reused on
punch-in picks up a change made while the input was out.

The start is the first frame's host time mapped to the wall clock, not the moment the writer reads the
clock, which after a restart can be most of a second later. Drop-frame rates count at the real rate, which
tracks the clock. Non-drop rates count at the nominal rate: 23.976 counted at its real rate read about 43 s
slow at noon. A long 23.976 recording still falls behind the clock by 3.6 s an hour, as any 23.976 timecode
does, but each segment starts at the right time.

## Field order and colour are set with `setparams`

`prores_videotoolbox` ignores `-field_order` and `-colorspace`. Set on frames with `setparams`, field
order and colour reach the file. This is confirmed from `ffprobe` tags. Whether ProRes frames are
actually coded as interlaced is not yet verified.

## Audio is limited to 2, 8 or 16 channels

ffmpeg's demuxer rejects `32c` and `64c`, and no target card exceeds 16 embedded channels.

## Free-running sources, host time as the shared timeline

Current sources are not genlocked. The model does not assume they are, and needs no changes if they are.

## The engine is a separate library with a CLI

There is no capture hardware to test with yet. Keeping the engine free of the SDK means its tests cover
gap filling, format changes, signal loss, killed and hung ffmpeg, and app crashes against real ffmpeg.

## Frame count over timestamps, with repeats for gaps

File frame N must equal index record N, or the replay timeline falls apart. Repeating the previous frame
keeps that true through short drops at the cost of a visible hold, and the index flags every repeat.

## The ring survives a recorder crash

Reusing it means frames captured but not yet written carry into the next segment. Only what ffmpeg
held in memory at the crash is lost, which is bounded by its queue and the last fragment.

## Working files are deleted only after verification

A closed segment temporarily takes twice its size during the remux. The frame count of the result must
match the working file first. This matters on a small drive, so a segment with too little room for
the copy stays as a working file rather than risking the recording.

## Lost frames are measured per segment

A killed ffmpeg loses frames it had read but not flushed, which the ring cannot see. On finalize, each
segment compares index records with frames in the file, stores the difference as `lostFrames`, and trims
the index so frame N still equals record N. It should be 0 except after a crash.

## Recording stops itself before the drive fills

A completely full drive would fail every input at once, mid-fragment. Instead the session stops all
inputs at 2 GB free and warns when under 10 minutes remain. With too little room to finalize, working
files stay in place, and they are complete and playable. This is tested on a real, small disk image.

## Profile changes rebuild the input list

A Duo 2 profile change alters which connectors are inputs. One change notifies every sub-device, so
notifications are coalesced into one rebuild after 0.5 s. This is compiled but untested without hardware.

## The app never restores window state

After a crash or kill, macOS restoration brought the app back with no window. A recorder relaunched
mid-show has to show the multiview, so restoration is off and the app uses a single `Window` scene.

## ProRes LT is the default

HQ is more storage than this project can afford. LT stays intra-frame, so replay is unaffected, at about
half the data rate. It records 5 inputs with the ring at 8%.

## Encoder choices match OBS, with measured limits

All six OBS choices work here: Apple VideoToolbox hardware and software for H.264 and HEVC, plus x264 and
x265. x264 and x265 come from the Homebrew GPL ffmpeg, so a bundled LGPL build would lose them.

| Encoder | Single 1080p59.94 stream | Rate modes |
|---|---|---|
| Apple HEVC hardware | Real time, 5 streams | CBR, ABR, VBR, constant quality |
| Apple H.264 hardware | Real time, 3 streams | CBR, ABR, VBR, constant quality |
| x264 veryfast | About 100–150 fps, 2 streams | CBR, ABR, VBR, CRF |
| Apple H.264 software | About 80 fps | ABR only, constant quality is rejected |
| x265 ultrafast | 38–54 fps, not real time | CBR, ABR, VBR, CRF |
| Apple HEVC software | 3–7 fps on grain, not real time | ABR, constant quality |

## CRF is x264 and x265 only

Apple's encoders have no CRF. Their equivalent is constant quality, 1 to 100 with higher meaning better,
the reverse of CRF. The UI labels each correctly. Uncapped constant quality reached 824 Mb/s on grain at
q=75, so the UI offers a bitrate cap and warns without one. There is no storage estimate when uncapped.

## `-prio_speed 1` on VideoToolbox long-GOP encoders

Without it, five HEVC streams at CBR repeated frames. With it, they recorded clean. The cost in compression
efficiency has not been measured. B-frames are off, so frame order matches capture order for replay.

## Exports are placed by host time

Free-running sources can carry unrelated timecode, so position on the timeline comes from host time and
each clip keeps its own source timecode. The most common format sets the sequence, and other rates are
scaled to it. Segments that could not be finalized point at their working file.

## A multicam in FCPXML, aligned tracks in FCP7 XML

FCPXML can express a real multicam, and output is validated against Apple's own 1.11 DTD. FCP7 XML has no
dependable multicam form, so Premiere gets aligned tracks. A CMX EDL has one video track, hence one per input.

## The control API is local HTTP, and opens to the network only with a token

Companion's generic HTTP module can drive it with no custom module. A local server is reachable from any web
page, so it refuses `Origin` headers and, from this Mac, non-local `Host` values. WebSocket and OSC can be
added later without changing the commands.

Companion usually runs on another computer, so the API can also listen on the network. That is opt-in, and
other computers must then send a bearer token. Whether a request comes from this Mac is decided by the
connection's address, never by `Host`, which any client other than a browser can set to `127.0.0.1`. The
token protects against other machines and pages, not against software already on this Mac, which could use
the API anyway, so it is kept in UserDefaults rather than the Keychain. It is sent as plain HTTP, which is
acceptable on a production network and not on an untrusted one.

The dedicated module in `companion-module/` polls `GET /status` four times a second rather than holding a
push connection open. It survives app restarts with no reconnect logic, and on a local network it costs
nothing. Every command replies with the full status, so buttons update without waiting for the next poll.

The module is built against `@companion-module/base` 2.0, the newest version that Companion 4.3 still
loads. Companion's tooling requires module source to be MIT licensed, so `companion-module/` is MIT whatever
the app's licence is.

## Arming during a recording punches an input in or out

Disarming a recording input stops just that input, and arming joins the running session. This is the same
from the multiview and from the API. Each tile has an arm button, ⌘1–⌘9 arm by position, and clicks on the
picture do nothing, so a stray click can't drop an angle. The multiview asks before stopping a recording
input. The API doesn't ask.

An input that is punched back in starts a new segment, and exports place it at its real time on the
timeline. A clean stop is not a failure, so the session report doesn't count the gap. An input that is
punched out, unplugged and plugged back in stays out until it is armed again.

This exposed a bug that could have overwritten footage. `RecorderWatchdog` didn't advance the segment number
on a stop, so recording an input again in the same session reopened its last segment's files. Recording again
after giving up on a failing recorder did the same. Both now move on to a new number.

## Soak result so far: 77 clean minutes, then a crash that is now fixed

Five synthetic HEVC inputs at 4 Mb/s ran for 79 minutes of a planned 121, on battery by mistake.

- 0 repeated frames for the first 77 minutes, and app memory stayed flat at about 1.7 GB.
- At 77 minutes, with the battery near 5%, all five encoders slowed together and rings stayed full for
  two minutes. Low battery is the likely cause, but this is not proven. A one-sample blip to 92% at
  45 minutes has no explanation yet.
- At 79 minutes the process trapped: a frame arrived between `monitorTick` reading the clock and taking
  the lock, so `now - lastIngestUptime` went negative. This could happen in any recording, at any time.
  Time differences now go through `HostTime.seconds`, which cannot trap.
- Recovery restored all five inputs, 1,405,296 frames, in 86 seconds. Clock drift at the last real frame
  was 0.32 frames or less on every input.

The report showed drift of up to 372 frames because the crash stopped partway through runs of repeats,
which carry the time of the frame that ended the gap. It now measures to the last real frame.

The two-hour run still has to be repeated on mains power.

## First live recording: 90 stall restarts on an 8 GB M1

On 2026-11-08, two DeckLink inputs ran for 98 minutes at 1080p59.94 into H.264 hardware on an 8 GB M1.
Every part ended with the 5-second "output stalled" kill: 47 on Program and 43 on Multiview.

- The first 27 minutes were clean: ring empty, CPU about 25%, no repeats.
- After that both inputs degraded together. Rings filled at the same moment and the first drops matched
  frame for frame on both inputs. Some kills landed in the same millisecond.
- Memory pressure was at warning from the first sample, with 6.4 to 6.8 GB in use. Around stalls the
  app's resident memory fell from about 900 MB to as little as 320 MB, which means its rings were being
  compressed or swapped.
- About 8% of frames per input were repeats, and 19 parts per input were left as `.part.mov`.

The five-input soak's slowdown at 77 minutes looked the same, so low battery may not explain it either.

Changes made in response:

- **Capture 8-bit for H.264.** The card was always asked for v210, but H.264 here is 8-bit 4:2:0. Inputs
  now capture UYVY when their codec is H.264, which cuts the ring and the socket traffic by a quarter and
  drops a 10-bit unpack in ffmpeg. ProRes, HEVC and x265 keep v210. Settings are locked while recording,
  so the capture format only changes between recordings.
- **Rings are wired with `mlock`.** A ring that the pager can take turns every frame copy into a page
  fault. Wiring is capped at a quarter of RAM across all rings, so several 2160p inputs cannot pin most
  of the machine. A ring over the cap still works, unlocked. Each ring logs a `ring_memory` event saying
  which it got.
- **Rings were leaking.** Each `SegmentRecorder` kept itself alive through its own callbacks, so every
  session kept its rings, about 340 MB per 1080p v210 input, until the app quit. The callbacks are now
  dropped when the segment ends.

- **ffmpeg is replaced only when it is stuck, not slow.** The 5-second "no output" kill lost each
  recorder's unwritten fragment and started a new ffmpeg, about 300 MB, when memory was shortest.
  `StallDetector` now watches output growth, frames ffmpeg accepts, and its CPU time. While any of
  them moves, ffmpeg is left alone and the ring drops frames until it catches up, logging
  `output_slow` and `output_resumed`. It is replaced after 10 seconds with no sign of life, or
  30 seconds with no output whatever else it is doing (`output_stuck`). A truly hung ffmpeg now costs
  up to 10 seconds instead of 5.
- **Crashed parts failed to finalize because of a parsing bug.** ffprobe's stderr shared a pipe with its
  answer, and after a kill it warns about the cut-off last frame before printing the count. The
  warning was parsed as the frame count, so finalizing gave up on files that were fine. 14 of 24
  random kills of a live ffmpeg hit this, against about 40% of the M1's killed parts. stderr is now
  separate. A file cut inside a fragment header, which ffprobe really cannot open, is finalized from a
  clone cut back to its last complete fragment. A part that still fails says why in `finalizeError`.
  Recovery at launch retries unfinished parts, so earlier sessions are repaired by the new build.

None of this is proven against the original failure until a long recording passes on the 8 GB M1.

## 8-bit capture is off again, and an empty session can no longer look like a recording

On 2026-11-15 the first service on v0.6.0-rc2 recorded nothing. The session ran 5 h 32 min with no
segments, no ffmpeg and no events, while both tiles showed REC. On 2026-11-22 the same Mac showed
"WAITING FOR INPUT" on both inputs with a signal plainly connected. That overlay means not one frame
reached the frame handler. The only capture change since the last session that delivered frames was 8-bit
capture for H.264.

- **The card is asked for 10-bit for every codec again,** as on 2026-11-08. ffmpeg converts for H.264.
  `-captureEightBit YES` brings back 8-bit for H.264, for testing only. A suspect, unconfirmed: the
  format-change callback re-enables the input in the requested pixel format on every event, and the
  SDK reports the detected bit depth. If a 10-bit signal raises an event against an 8-bit input each
  time, the input would be reset forever without delivering a frame.
- **Capture is now visible in the session file.** The bridge counts frame callbacks, unreadable frames
  and format changes with the last detected mode and flags. The capture source counts frames it
  passed on and frames it rejected for the wrong size. The app writes all of it as a `capture` event,
  or `capture_error` if capture did not start, when recording starts, when an input stops writing, and
  at stop. Each recorder logs `first_frame` with its format.
- **REC means a file is being written.** An input waiting for signal, starting or retrying used to
  count as recording on its tile, in the input count and in the control API. Now it shows STARTING
  for the first few seconds. After 5 seconds with nothing written it shows NOT RECORDING with the
  reason, a red banner appears, the alert sound plays once, the Dock icon bounces, and the session
  file gets `not_writing`, then `writing_resumed` when it recovers. The API's per-input `recording`
  is the tally (API version 3), and `problem` gives the reason.
- **The report fails a session with nothing recorded** and says why where the file can tell: capture
  failed, no video arrived, or never any signal. Sessions from before this change still get "No video
  arrived from the capture card", because the first frame always logged a signal event.

## DeckLink headers are vendored and library validation is off in release builds

CI has no SDK download, and GitHub secrets are too small to hold it. The headers' own licence allows
redistribution and the SDK EULA's clause 0 exempts them, so `Mac/include` lives in `Vendor/DeckLinkSDK`.

Hardened runtime refuses a framework signed by another team, and Desktop Video installs
`DeckLinkAPI.framework` under Blackmagic's. `build_release.sh` fails if the entitlement is missing, because
the app would still launch but find no cards. A notarized 0.4.0 build loaded the framework and recorded two
synthetic inputs through Homebrew ffmpeg. It has not been tried with a capture card.

## Sparkle updates served from GitHub Pages

Sparkle 2 with an appcast on the `gh-pages` branch, enclosures pointing at GitHub Release assets. The repo is public so no credential ships in the app. `releases/latest` was rejected because v0.x releases are prereleases, which it skips. Relaunch is postponed while segments are open so an update never cuts a recording.

## The 8-bit storm, proven, and what an input that keeps restarting does now

The 8-bit suspicion above turned out to be right about the mechanism. The "WAITING FOR INPUT" of 2026-11-22
cleared when the DeckLink enclosure was power-cycled. With `captureEightBit` turned on, the next session
(`2026-11-22_082733`) recorded 69 one-frame files per input in 10 seconds. Its `capture` events showed
1,166 frame callbacks and 1,166 format changes, the last "colorspace changed; YCbCr 4:2:2 10-bit". The card
reports the 10-bit signal as a format change after every frame while the input is enabled as 8-bit.

- **The bridge only reconfigures the input for a new display mode or field order.** It used to pause,
  re-enable, flush and restart on every format change, about 19 times a second per input here. The card
  converts to the requested pixel format regardless, so a colour-space or bit-depth report is now only
  counted. Capture runs whenever the app is open, so rc2 did this to the card around the clock for days
  before it stopped sending frames. That is likely, not proven, to be what wedged it. 8-bit stays opt-in
  until a session with `captureEightBit` shows frame callbacks at the full rate and `0 reconfigured`.
- **A card clock that restarts while frames keep coming no longer starts a new file.** `FrameGapDetector`
  checks host time when stream time runs backwards or jumps. If the frames kept arriving, it reports
  `clockReset` with the frames missed by host time, and they are filled with repeats like any other gap.
  Only a break on both clocks still starts a new segment.
- **Restarting is a problem even while writing.** Five new files or clock resets within 10 seconds raise
  `RecordingProblem.unstable`. The tile shows UNSTABLE instead of REC, the banner and alert fire, the
  session file gets `unstable`, and the control API reports it as the input's `problem`.
  `NotWritingReason` became `RecordingProblem`, since this one is not about writing.
- **The report fails it.** rc3 passed the storm session. Now an `unstable` event fails, and so do five or
  more files under a second long in one input, for sessions recorded before the event existed.

## Audio has its own buffer, placed by the card's timestamps

The 2026-11-22 service (`2026-11-22_105900`, rc4, H.264 hardware, two channels) restarted ffmpeg 81 and 77
times. Each restart followed `output_slow ring 100%` and `output_stuck`, with ffmpeg using no CPU. Files
that stopped cleanly were 0.8 to 0.9 s shorter in audio than in video. A healthy file matches to the
microsecond. The fault was ours, in how audio reached ffmpeg. ffmpeg was not at fault.

- **The deadlock.** ffmpeg's scheduler will not read video more than about 0.1 s ahead of audio. Audio only
  arrived with frames that had a ring slot, and a frame with no audio packet wrote no audio. Once audio ran
  short, ffmpeg read video slightly slower than real time and the ring filled. A full ring then took no
  new frames, so no new audio either. ffmpeg waited for audio that could never come, and the stall detector
  killed it 10 seconds later. A synthetic source that drops the audio from one frame in 60 reproduced it
  exactly, and a slow encoder on its own does not: x265 at 46 fps and six H.264 inputs both ran with full
  rings and no freeze.
- **The trigger** was `mediaanalysisd` running its hour-long `filesystem.video` maintenance task. It starts
  once the Mac is idle with the display off. Every restart happened while it ran, and none in the five
  minutes between runs. It made the encoder slow enough for the ring to fill. It did not cause the freeze.
- **`FrameRing` holds video only, and `AudioTimeline` holds audio.** Both share one frame timeline: every
  frame offered gets a number, including frames the ring drops and frames that never arrived. Audio is
  written to the timeline as it arrives, whether or not the ring has room, and the writer reads it on its
  own thread. Once the newest frame is four frames past, the writer sends silence wherever no audio came.
  So ffmpeg can always get the audio it needs to keep reading video. Fifteen seconds are kept, enough for
  a frozen recorder to be replaced with the audio for the frames it carries over still there.
- **Placement uses `GetPacketTime`.** A packet is placed by its time relative to the frame it came with,
  so a packet delivered a frame late lands under its own picture. Audio that arrives with no frame, which
  the bridge used to drop, is placed against the newest frame. A packet within 10 ms of where the last one
  ended follows straight on from it, because the card's 800 and 801 sample cadence need not line up with
  ours. Placing each packet exactly clicked once every five frames.
- **Silence is the counterpart of a repeated frame.** Where the card sent no audio there is nothing to
  put, but a MOV needs continuous audio, so the gap holds silence of exactly its length. A file's audio
  and video end together because the writer stops at the timeline position of the last picture.
- **One restart raises the alarm.** rc4 waited for five restarts in ten seconds, so 160 restarts across
  four hours never alerted anyone. Now any recorder restart while recording raises
  `RecordingProblem.restarted` for five minutes. The tile shows RESTARTED and the Basso alert fires once.
- **What the card's audio did goes in the session file.** An `audio` event every minute reports any frames
  without audio, audio-only packets, packets timed apart from their frame, discontinuities and silence.
  The card's own capture line now counts frames without audio and audio-only packets as well.

## Recording keeps the Mac awake and the user active

The trigger of 2026-11-22 needed an idle Mac. Jump Desktop's "user is active" assertions timed out, the
display went off at 11:17:44, and `dasd` started `mediaanalysisd`'s `filesystem.video` at 11:19:34. App
Nap was active on the app as well. From Record to Stop the app now holds a `SystemActivity`. It has three
parts, each named "ISO Recorder is recording" in `pmset -g assertions`:

- **`PreventUserIdleSystemSleep`** and **`PreventUserIdleDisplaySleep`**, from a `ProcessInfo` activity
  with `.userInitiated`, `.idleDisplaySleepDisabled` and `.latencyCritical`. This also turns App Nap off.
- **`UserIsActive`**, from `IOPMAssertionDeclareUserActivity`, renewed every 30 seconds. A declaration
  lasts 30 minutes here, but that may differ between Macs. Keeping the display awake is not the same as
  the user being active, and idle maintenance waits for the user. Jump Desktop held this kind of
  assertion, and the task started two minutes after it lapsed.

The display stays on and the screen does not lock while recording. That is deliberate: an operator coming
back to the Mac sees any alarm at once. After Stop, only `PreventUserIdleSystemSleep` ("ISO Recorder is
finishing recordings") is held until every file is finalized, then nothing. `isorec record` does the same,
so soak runs match the app. If declaring the user active ever fails, each input gets a
`keep_awake_failed` event.

## Media is recorded in a hidden folder Spotlight skips

The other half of the 2026-11-22 trigger was the recordings themselves. Each working `.part.mov` grows for
hours, and Spotlight re-imports a file as it changes and offers new video to media analysis. Tested on this
macOS by writing marked files and asking `mdfind` for them:

| Folder | Indexed |
|---|---|
| Plain folder | Yes |
| Folder holding a `.metadata_never_index` file, and its subfolder | Yes, both |
| Folder named `named.noindex`, and its subfolder | No |
| Hidden folder `.anything` | No |

So a `.metadata_never_index` file does nothing for a folder, whatever older advice says, and only the name
counts. Renaming session or input folders to `.noindex` would show in Finder and in every editor's media
browser. Instead, working files are recorded in `<input>/.recording.noindex/`, which is both hidden and
`.noindex`. The finished `<input>_0001.mov` is written beside it, as before, and indexed once. During a
25-second `isorec` recording into `~/Movies`, Spotlight never found the growing 70 MB `.part.mov`, and found
the finished `.mov` straight after.

The folder is removed once its last segment is finalized. A segment that cannot be finalized is moved up into
`<input>/`, and `session.json` follows it, because that working file is the only copy and must not be hidden.
Sessions recorded before this change keep their stored paths and still finalize and export as they did.

## The card's channel count travels with its audio

The 2026-11-29 service recorded clean video, but the audio of both files was a screech. The card is always
opened with the most channels it supports, 16 on the DeckLink, so that the output setting can change without
restarting capture. The recording was set to 2 channels. Nothing between the two picked channels. The audio
buffer read each packet as 2-channel samples, 8 bytes each, when the card had sent 64. So each packet kept
its first eighth, all 16 channels of it, written as stereo. The rest was never written, and the audio cannot
be recovered. Its fingerprint: the raw `in24` bytes repeat every 48 bytes, at about -9 dBFS RMS, with
constant full-scale peaks. It had been there since the output setting was added on 2026-10-31. The tests
missed it because the synthetic source always had as many channels as the recording.

- Every packet now says how many channels it holds: `IngestFrame.audioChannels` and `IngestAudio.channels`,
  both required, so a new source cannot leave them out. `AudioTimeline` keeps the first `channels` of each
  sample, and copies whole packets in one go when the two counts match.
- The card stays open at 16 channels. Choosing 2, 8 or 16 for the recording is just which channels are kept.
- `aCardWithMoreChannelsGivesItsFirstChannels` and `twoChannelsFromASixteenChannelCardAreTheProgramAudio`
  both fail when the old copy is put back.
