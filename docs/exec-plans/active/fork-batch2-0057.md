# PLAN-0057: Second batch from neighbouring forks

Status: active

- Owner: coordinator; five parallel executors (one Git worktree and branch each, disjoint files), merged into
  `master` one by one by the coordinator.
- Git boundary: branches `fork2-media-reset`, `fork2-now-playing`, `fork2-weak-network`, `fork2-offline-downloads`,
  `fork2-browse-lists` from `master` during and after [PLAN-0056](../completed/fork-fixes-0056.md).
- Basis: the fork review of 2026-12-10 behind PLAN-0056; the medium fixes and the smaller features from it. Larger
  features (audio-only downloads, whole-playlist downloads, auto-download of Watch Later, YouTube progress on channel
  pages, new-upload notifications) wait for a later batch because they share files with this one.
- Constraints: `SmartTubeIOSCore` stays Foundation-only; no new branches in the playback fallback cascade (ADR-0005);
  Yandex voice-over is held and resumed only through `setVideoPlaying`; one network-status source, not a third
  `NWPathMonitor`.

## Items

1. **Recovery from a media services reset** (fork gancoe). After mediaplaybackd dies every AVPlayer fails with
   -11819 until relaunch; recover with a fresh player and reload at the current position, on every platform.
2. **Video full screen on an external display** (fork karelbilek). `usesExternalPlaybackWhileExternalScreenIsActive`.
3. **Correct lock-screen progress and chapter name** (fork AmbrosiaAS). Duration from metadata until the item has
   one, elapsed time after seeks and stream switches, `playbackState`, current chapter.
4. **Patient stall recovery on weak networks** (fork axrbarsic). Wait while offline or while data still arrives,
   nudge only after a no-progress timeout, keep a forward buffer of a few minutes.
5. **Pause and resume individual downloads** (fork bdi-dev).
6. **Free space and a low-space warning** in the Offline screen and when queueing (fork bdi-dev).
7. **Open on Offline without a network**, plus a banner when the network drops (fork bdi-dev).
8. **Search on the Channels list** (fork bdi-dev).
9. **Sharp thumbnails on iPad and Mac** from the card's width (fork bdi-dev).
10. **Pull-to-refresh keeps the list** on Browse, playlist and feed screens, as Home already does (fork bdi-dev).

Executors: 1–2 `fork2-media-reset`, 3 `fork2-now-playing`, 4 `fork2-weak-network`, 5–7 `fork2-offline-downloads`,
8–10 `fork2-browse-lists`.

## Acceptance

- A Swift Testing test for each change at its seam, no live network, no `Task.sleep`.
- `scripts/ci.sh`, SwiftLint and the ast-grep rules on each branch and on `master` after the merges; iOS and tvOS
  builds and the package tests in the iOS Simulator after the merges.
- Codex review of every branch; findings go back to the executor that wrote the code.
- Screens touched by items 5–10 are looked at in the iOS Simulator after the merges; checks the Simulator cannot do
  (media services reset, external display, lock screen) go to the open questions register if not run.

## Checkpoints

| Step | Evidence | Result |
|---|---|---|
| Review | candidates checked in our code on 2026-12-10 (PLAN-0056 basis) | done |
| 1–2 | | NOT RUN |
| 3 | | NOT RUN |
| 4 | | NOT RUN |
| 5–7 | | NOT RUN |
| 8–10 | | NOT RUN |
| Merge, builds, simulator | | NOT RUN |
| Codex review | | NOT RUN |
