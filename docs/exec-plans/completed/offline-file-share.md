# PLAN-0055: Share a downloaded video as one file

Status: completed (2026-11-24)
Resolution: MP4 downloads are shared as one file; HLS packages and the device check stay in OQ-0027.

- Owner: offline maintainer; one commit, merged into `master`.
- Git boundary: `master`, working tree clean apart from the existing local `project.pbxproj` change (not touched).
- Basis: user request (2026-11-24): a downloaded video can leave the app as one file (video + audio) through the
  system share sheet — AirDrop, Save to Files / Photos, messengers.
- Constraints: `SmartTubeIOSCore` stays Foundation-only; AVFoundation code lives in `SmartTubeIOS`; tvOS has no share
  sheet and gets no button; no new branches in the playback fallback cascade (ADR-0005).

## Scope

1. Core: `OfflineFileExport` decides how the chosen saved tracks become one file and names the file after the title.
   - video with built-in audio, nothing else chosen → the saved MP4 itself (hard link, no copy);
   - video + separate audio → passthrough remux (no re-encoding, seconds);
   - with a Yandex voice-over → the voice-over is mixed over the original audio at the player's volume
     (ducked or muted per `yandexVOTKeepOriginalAudio`); mixing needs a re-encode;
   - an HLS package (`.movpkg`) → AVFoundation cannot export it; the user is told to save an MP4 variant.
2. `OfflineFileExporter` (AVFoundation): composition shared with playback (`OfflineMedia`), export with progress,
   MP4 when the codecs allow it, otherwise QuickTime `.mov`; temporary files under `tmp/OfflineShare`.
3. UI: Playback options sheet of a library card gets "Prepare File for Sharing" with progress, then a share button
   (`ShareLink`); macOS also gets "Save to Disk…". The file uses the same video/audio/voice-over choices as Play.

## Acceptance

- Swift Testing tests: export decision for every track combination, file name sanitising, and an AVFoundation remux of
  a generated video-only MP4 with a separate audio file into one file with both tracks. No live network, no `Task.sleep`.
- `scripts/ci.sh`, SwiftLint and ast-grep rules; iOS, tvOS and macOS builds.

## Checkpoints

| Step | Evidence | Result |
|---|---|---|
| Plan | this file | done |
| Core decision + names | `OfflineFileExportTests`: saved file, remux, voice-over mix, HLS and missing-file refusals, file names | done |
| Exporter + UI | `OfflineFileExportMediaTests`: a generated video-only MP4 and an AAC file become one MP4 with one video and one audio track; with a voice-over the mix has one audio track | done |
| Checks | `scripts/ci.sh`, SwiftLint, ast-grep rules; iOS and tvOS app builds; macOS sources compiled by the package tests | done |
| Device check | AirDrop, Files, Photos, messenger on the iPad | NOT RUN (OQ-0027) |
