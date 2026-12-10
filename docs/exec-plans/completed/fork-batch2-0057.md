# PLAN-0057: Second batch from neighbouring forks

Status: completed (2026-12-10)
Resolution: all ten items delivered and merged into `master` with PLAN-0058 on one integration branch; Codex
accepted every branch (rounds 4–5). Acceptance in the iPad simulator found and fixed two defects (grey 404
thumbnails, a cut storage label). Device checks are in [OQ-0029](../../OPEN_QUESTIONS.md#oq-0029--fork-batch-2-device-check);
free space is shown only where the toolbar has room.

- Owner: coordinator; five parallel executors (one Git worktree and branch each, disjoint files), merged into
  `master` one by one by the coordinator.
- Git boundary: branches `fork2-media-reset`, `fork2-now-playing`, `fork2-weak-network`, `fork2-offline-downloads`,
  `fork2-browse-lists` from `master` during and after [PLAN-0056](fork-fixes-0056.md).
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
| 1–2 | `MediaServicesResetTests`: only active players recover, the reload follows the playback intent, the recovery position survives duplicate loads and a failed restoring seek, stale preparation stops; external display uses `usesExternalPlaybackWhileExternalScreenIsActive` | done |
| 3 | `NowPlayingInfoTests`, `NowPlayingCommandsTests`, `PhoneCallInterruptionTests`: metadata duration until the item has one and a late item duration replaces it, elapsed time after seeks and stream switches, playback state, current chapter, Now Playing on macOS and after a parked reopen; interruption and route-change observers come back after `stop()` (an older bug found here) | done |
| 4 | `WeakNetworkStallRecoveryTests`: recovery waits while the path is down or data still arrives, nudges after a no-progress timeout, refilling after a shrink counts as progress, steady forward buffer on direct, proxy and promoted Shorts streams; fail-fast fakes | done |
| 5–7 | `OfflinePauseTests`, `OfflineParkedPauseTests`, `OfflineSizesTests`, `OfflineCoordinatorTests`, `OfflineFallbackTests`: the pause is written first, then the transfer parks with resume data, then it requeues; startup recovery keeps resume data; a cancel while parking leaves no files; free space and the low-space warning; Offline opens without a network. One path monitor (`SystemNetworkPathMonitor`) feeds the API, the preload cache and stall recovery | done |
| 8–10 | `ChannelSearchFilterTests`, `VideoThumbnailChainTests`, `PullToRefreshListTests`, `BrowseViewModelTests`, `LocalSubscriptionFeedServiceTests`: channel filter (with a tvOS field), thumbnail size from the rendered width with a restart on resize, lists kept on screen during refresh, only the current playlist request ends loading, section layout reset when a refresh swaps the list | done |
| Merge, builds, simulator | integration branch with both batches: iOS and tvOS builds passed, check passed (1825 package tests on macOS, SwiftLint, ast-grep), package tests in the iOS Simulator 1849 passed and 1 skipped (pre-existing). Merge conflicts resolved by hand: `VideoPreloadCache` path check (offline branch), stall-recovery comment, `NowPlayingInfo` media type with audio-only, `AppEntry` with one shared `AuthSessionPublisher`. Three files over the SwiftLint length limits after the merge were shortened (`AppEntry`, `OfflineCoordinator`, `OfflineLibrary`). On the iPad simulator: search grid, Offline library, audio-only download, Settings › This Device. Two defects found and fixed during acceptance: sized thumbnails showed YouTube's grey 404 placeholder for videos without `hq720` (now an HTTP error counts as a failed load and the card steps down, `RemoteThumbnailImage`); the toolbar storage label was cut to "2… · 3…" on iPad portrait (now one line, two lines or used space only). `master` after the merges: see the verify row | done |
| Verify | `master` at `57b9f555` after the merges: verify passed (CI with 1827 package tests on macOS, SwiftLint, iOS and tvOS builds; the Smoke stage has no plan yet, OQ-0003) | passed |
| Codex review | weak network passed in round 4, media reset in round 5, browse lists in round 4, lock screen in round 4, offline downloads in round 4. Findings went back to each branch's executor; the last round reported only clear problems | passed |
| Device | media services reset, external display, lock screen and Control Center, weak network, background resume data | NOT RUN (OQ-0029) |
