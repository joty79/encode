# Remux to MP4 from the context menu: plan (2026-11-05, rev. 2 after Sol's review)

Goal: one good **Remux to MP4** in Media Tools for the common video files, built on the
verified Avidemux remux instead of a third copy. Nothing is implemented yet.

## Today (verified 2026-11-05)

| # | Where | What it does | Weak point |
|---|---|---|---|
| 1 | `encode\Video\RemuxToMP4.ps1`, action `remux-mkv-mp4`, profile `mkv` only | ffmpeg `-c copy` of v:0 + a:0 into `<stem>.mp4` | converts non-MP4 audio to AAC (announced, never asked), drops other audio and all subtitles, checks only "output has a video stream" |
| 2 | Smart Cut Cases `scc\actions.py` `stream_copy` / `verify_copy` | explicit keep/drop plan, temp file, no overwrite, source-change check | packet counts + duration only ("sanity checks, not proof") |
| 3 | Avidemux `Q_smartCutRemux.h` + `Q_smartCutStatus.h` (box "Remux to MP4", build `hybrid83-ff902-cover-art`, `claude/smartcut-cover-art` 50de826f7) | #2's ffmpeg arguments, then packet-by-packet check: normalized payload SHA-256, one parameter-set group, raw pts within 0.1 ms with one A/V offset, dts, key/discard flags, side data; AVI against Avidemux's own frame table; **B-frame AVI by the hybrid path** (picture through Avidemux's Copy, sound from the AVI) | only H.264/HEVC, only AVI/MOV/M4V/TS (+ MP4 on request, TS named .mp4), only from the GUI. Not MKV (ffprobe gives MKV B-frames no dts, so the check refuses) |

#3 is the only one whose result is checked packet by packet. It becomes the engine.

## Ownership

- **Avidemux repo: the engine.** Plan, preflight, copy, hybrid writer, verifier, records,
  lock. GUI box and menu call the same code.
- **encode repo: the dispatcher and the menu.** `Video\RemuxToMP4.ps1` becomes a thin
  console front end with no media logic; menu via `config\MediaTools-Menu.json` +
  `tools\New-MediaToolsMenu.ps1`.
- **Smart Cut Cases: unchanged.** No second (Python) engine for MKV.

## Design

### Engine entry (Avidemux)

The hybrid path is not all in `Q_smartCutRemux.h`: `CutStatus::writeVideoOnly()`
(`Q_smartCutStatus.h:820`) does the project snapshot, timeline reset/restore, preview resync
and shows `QMessageBox`es. So:

- Move the video-only writer out of the box into a shared service (no widgets, errors as
  text) that the box and the CLI both call. The box keeps its dialogs around it.
- The CLI runs the full Qt/editor stack offscreen (`QT_QPA_PLATFORM=offscreen`). First
  delivery: a **mode of the normal `avidemux.exe`** (`--remux-plan` / `--remux-run`), not a
  separate relinked exe, so packaging stays one package already tested. A separate exe
  only if the mode cannot stay out of John's normal settings.
- B-frame AVI needs Avidemux's "rebuild picture times" at open (today a question): the
  CLI mode answers yes for that one open, without changing the saved preference.

Calls:

- `--remux-plan <file> --out <plan.json>`: container (by content), every stream keep/drop
  and why, path (`ffmpeg` / `hybrid`), disk need, output name, or refusal with the reason.
  Only the folder-writable probe (a create/remove) touches the disk.
- `--remux-run <plan.json> --out <report.json>`: the plan is **versioned and bound**: source
  identity (path, size, mtime, first/last MiB hash), engine identity (build id, exe hash),
  approved keep/drop. Run re-plans and refuses any difference. Then copy, verify,
  no-overwrite rename to `<stem>.remux.mp4` (`-2`... when the name is taken), record,
  progress lines on stdout. Source never written, moved or deleted (no Recycle Bin step).
- **Lock:** a named mutex per source (`Local\AvidemuxRemux-<sha1 of path>`), taken by both
  the GUI box and the CLI; the second one refuses ("a remux of this file is running").
- **Records:** the CLI writes the `SmartCutRemux/<sha1>` record into the installed
  Avidemux's own settings store (`ADM_getBaseDir()/QtSettings.ini`, path chosen
  explicitly), so Avidemux later shows "MP4 copy exists". No other setting is written there.
- **Cancel:** Ctrl+C or a closed console window stops ffmpeg / the Copy save, removes temp
  files, and the report lists any leftover it could not remove.

### Dispatcher (encode)

`RemuxToMP4.ps1`: check the installed Avidemux package against its build manifest
(full runtime, not only the exe hash: DLLs, plugins, `ffmpeg.exe`/`ffprobe.exe` next to it),
run plan, print it, ask **Y/N**, run, print verdict and output path. Missing or mismatched
runtime: say so, write nothing. No ffmpeg fallback.

### Menu

- New action `remux-mp4` "Remux to MP4".
- New profile `video-remux` (copy of `video-common` + the action) bound to
  `.avi .mov .m2ts .m4v .mts` (`.m4v`, `.mts` are new bindings). `video-common` keeps
  `.flv .mpeg .mpg .vob .webm` without the action.
- `ts` and `mp4` profiles get the action. On `.mp4`: TS named .mp4 → remux; a real
  H.264/HEVC MP4 → remux on request (always allowed, the plan says it is optional).
- `mkv`: **today's `remux-mkv-mp4` stays unchanged** until phase 2 passes for MKV; then the
  new action replaces it. No regression for MKV meanwhile.

## Rules (all phases)

- Remux = copy only. No audio or subtitle conversion.
- Phase 1 keeps the box's policy: **any** audio track an MP4 cannot take as a copy →
  refused (not only when all audio would be lost). Subtitles / attachments / cover art:
  dropped and listed in the plan. A "drop this audio track, keep the rest" choice would be
  a policy change for John to decide later.
- Refuse where times cannot be proven, with the reason, writing nothing.
- Output `<stem>.remux.mp4`, temp file in the same folder, free-space check.

## Phases

0. **Spike (gate):** CLI mode on `container.avi_h264_bframes` — real hybrid Copy save,
   verifier, record, cancel mid-save, offscreen. If it cannot run cleanly, stop and rethink
   before any menu work.
1. **What #3 already proves, from the menu:** H.264/HEVC in AVI (incl. hybrid), MOV, M4V,
   TS/M2TS/MTS, TS named .mp4, MP4 on request. Everything else: plan shown, refused.
2. **MKV and other codecs with real per-packet times** (MPEG-4 Part 2, MPEG-2, AV1, VP9 in
   MKV/MOV/TS): verifier mode without a source dts oracle (pts per packet, MP4 dts rising
   and ≤ pts, no duplicate picture times), **codec-specific configuration checks**
   (today `hashPass()`/`compare()` extract H.264/HEVC parameter sets for every video),
   adversarial fixtures (configuration change mid-stream, missing timestamps, reordered
   pictures). Results are reported as the invariants checked, not as general proof.
   Then the new action replaces `remux-mkv-mp4`.
3. **AVI with other codecs, raw streams.** DivX/Xvid AVI without B-frames: pts = dts by
   Avidemux's table. Packed B-frames (`mpeg4.avi_packed`): hybrid only if Avidemux's Copy
   writes unpacked frames with right times (to prove), else refused. Raw MPEG-4 ES `.m4v`
   (Avidemux cannot open it): VOP times from the headers; constant step → copy at that
   rate; any gap (the sample's missing slot at 4.8 s) → refused until an exact-times writer exists.

### Phase 0 result (2026-11-05): gate passed

Spike `claude/remux-cli` `0c8b4fc54` (Avidemux worktree `/home/joty79/avidemux-claude-remuxcli`, not installed):
`ADM_REMUX_CLI=<request.json>` on the normal `avidemux.exe`, offscreen. B-frame AVI (381 MB) published by the
hybrid path with the verifier passing; cancel during picture copy / ffmpeg copy / parent gone left nothing; stale
plan refused; GUI shows the CLI's record; the GUI box's MP4 is byte-identical to the CLI's. Details and raw reports:
`Z:\ChatGPT\Avidemux\remux-cli-20261105\SPIKE-RESULTS.md`.

Sol approved the gate; **phase 1 acceptance criteria** from that review: cancel with no blind spots (async probe,
checkpoints, repeated Stop); report written or failure reported, real exit code, request id checked by the
dispatcher; private worker settings (the spike proved Avidemux writes prefs, `lastEdit.py`, index state) with only
the record in the GUI store; mandatory full plan binding (drops, language/disposition, configuration); box
refresh/probe suspended in CLI mode, writer extracted; explicit ownership; unknown dialogs fail closed.

### Decision (John, 2026-11-05): remux only for Smart Cut on the PC

John does not need MP4 for other devices; the remux matters only where Smart Cut cannot read a file as it is
(H.264/HEVC in AVI, HEVC in MOV/M4V/TS), which phase 1 covers. Phase 2 (MKV, other codecs) and phase 3 (DivX/Xvid
AVI, raw streams) are on hold: Smart Cut already reads MKV and DivX/Xvid AVI directly.

### Update (John, 2026-11-12): MP4 for playback too

John sometimes wants an MP4 only for playback, especially from `.ts`, not to cut it. The
remux entries stay in the menu: `Remux to MP4 (Safe Mode)` stays on `.mkv` (not retired),
and `Fix TS -> MP4` stays on `.ts` for streams the verified remux refuses (for example
MPEG-2 TS, which phase 1 does not cover). This reopens the case for phase 2 on a later
decision; nothing is scheduled.

Done the same day: one `Remux to MP4` entry with two ways in one ClaudeTui screen. The verified remux (this
plan's engine) where Avidemux accepts the file; otherwise, or by choice, a **playback remux** with FFmpeg
(`Video\lib\RemuxPlayback.ps1`): all tracks MP4 can carry, text subtitles as MP4 text, unsupported sound to AAC on
request, checked by tracks, duration and a full read, not packet by packet. It replaced `Remux to MP4 (Safe Mode)` on
`.mkv` and was added to `.flv .mpeg .mpg .vob .webm`. Phase 2 (a verified MKV remux in Avidemux) stays on hold: the
playback remux covers watching, and Smart Cut reads MKV directly.

Open for the Avidemux owner: the engine's `plan` phase sometimes takes about 21 s (six times on a 66 MB H.264 TS,
then 0.3 s on repeats, with Avidemux's own phase timings in the report); not found in the dispatcher.

### Phase 1 result (2026-11-05): built, reviewed, published, not installed

Avidemux build `hybrid83-ff902-remux-cli` (`claude/remux-cli-p1` `6cb1f5d03`, on the installed avi-output-v3) is
published in the Time Machine; the dispatcher is `Video\Remux-ToMp4.ps1` + `Video\lib\RemuxEngine.ps1` (the MKV
entry keeps `RemuxToMP4.ps1`; the new script name avoids touching it). Sol: plan, spike and two phase-1 rounds, all
findings fixed. Contract, tests and limits: `Z:\ChatGPT\Avidemux\remux-cli-20261105\PHASE1-RESULTS.md`.
Remaining steps: John installs the build (Time Machine); then the menu `.reg` is imported (HKLM, elevated) and a
smoke test runs with the real defaults; then phase 2 (MKV).

## Tests (beyond reusing the 54 GUI Remux cases through the CLI where they apply)

Plan/run mismatch (source touched, other build, changed streams); GUI and CLI on one source
at once; record visible in the GUI after a CLI remux; missing / mismatched runtime;
Ctrl+C and closed console during the hybrid save; honest leftover report. Samples only from
`E:\SmartCut samples`: `container.avi_h264_bframes`, `container.ts_h264`,
`container.mov_h264`, `container.ts_named_mp4`, `h264.bframes.mkv` / `hevc.mkv` (phase 2),
`mpeg4.avi_packed`, `container.other_codec_ext` (phase 3).

## Review

Sol (gpt-6.1-sol, high, static read of 50de826f7, 2026-11-05): direction and ownership
agreed; rev. 2 takes in all seven findings (headless hybrid spike + shared writer, bound
plan + real lock, runtime manifest + explicit record store, separate menu profile, keep MKV
until phase 2, policy wording, codec-specific checks in phase 2). Final decision: Claude.
