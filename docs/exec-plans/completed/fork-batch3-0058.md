# PLAN-0058: Third batch from neighbouring forks

Status: completed (2026-12-10)
Resolution: all five items delivered and merged into `master` after PLAN-0057; Codex accepted every branch
(rounds 2–4). Signed-in, background and device checks are in
[OQ-0030](../../OPEN_QUESTIONS.md#oq-0030--fork-batch-3-device-check).

- Owner: coordinator; four parallel executors (one Git worktree and branch each), merged into `master` by the
  coordinator after [PLAN-0057](fork-batch2-0057.md).
- Git boundary: `fork3-audio-downloads` and `fork3-playlist-downloads` from `fork2-offline-downloads` (PLAN-0057, not
  yet merged at the start); `fork3-channel-progress` and `fork3-upload-alerts` from `master`.
- Basis: the fork review of 2026-12-10 behind [PLAN-0056](fork-fixes-0056.md); the larger features left
  out of PLAN-0057 because they share files with it.
- Constraints: `SmartTubeIOSCore` stays Foundation-only; no new branches in the playback fallback cascade (ADR-0005);
  hide-watched keeps using YouTube's progress, not a local tracker (#121); no new service contacted.

## Items

1. **Audio-only offline downloads** (forks bdi-dev, axrbarsic): pick an audio track and optional voice-over without
   video, play it offline with artwork, lock-screen controls and resume.
2. **Whole-playlist downloads** with grouping in the Offline library (fork bdi-dev).
3. **Opt-in auto-download of new Watch Later videos**, Wi-Fi only by default (fork bdi-dev).
4. **YouTube watch progress on channel pages**: progress from `lockupViewModel`, signed channel requests, the
   `image.sources` and `publishedTimeText` gaps, History fallback (fork bdi-dev).
5. **Opt-in notifications for new uploads** from followed channels and, signed in, subscriptions; background refresh
   on iOS and iPadOS (fork bdi-dev).

Executors: 1 `fork3-audio-downloads`, 2–3 `fork3-playlist-downloads`, 4 `fork3-channel-progress`,
5 `fork3-upload-alerts`.

## Acceptance

- A Swift Testing test for each change at its seam, no live network, no `Task.sleep`.
- `scripts/ci.sh`, SwiftLint and the ast-grep rules on each branch and on `master` after the merges; iOS and tvOS
  builds and the package tests in the iOS Simulator after the merges.
- Codex review of every branch; findings go back to the executor that wrote the code.
- New screens looked at in the iOS Simulator; background refresh, notifications and signed-in channel progress on a
  device go to the open questions register if not run.

## Checkpoints

| Step | Evidence | Result |
|---|---|---|
| 1 | `OfflineAudioOnlyTests`, `OfflineArtworkTests`, `OfflinePresentationTests`: audio track and optional voice-over saved without video, playback cut to the real length of fragmented audio, the cover saved with the entry for offline artwork and the lock screen, saved encodings told apart in the picker | done |
| 2–3 | `OfflineBatchTests`, `WatchLaterAutoDownloadTests`, `AccountSubjectTests`, `OfflineCoordinatorTests`, `ViewModelTests`: a whole playlist queued in one manifest write and grouped in the library; Watch Later auto-download is opt-in, Wi-Fi only by default and enforced through the transfers, keyed by the stable Google account ID (skipped without one), and a pending check retries when the network or sign-in becomes ready | done |
| 4 | `ChannelWatchProgressTests`: progress from `lockupViewModel`, signed channel requests, the `image.sources` and `publishedTimeText` gaps, History per account; token, SAPISID and session reach the API as one versioned pair (`AuthSessionPublisher`), so a late token from an earlier session is ignored | done |
| 5 | `NewUploadAlertsTests`, `NewUploadDetectorTests`, `NewUploadRSSSourceTests`: opt-in alerts from followed channels, RSS feeds and, signed in, subscriptions; Shorts skipped; alerts stop as soon as they are turned off; undelivered alerts retry; queued subscription alerts are dropped after sign-out, an account switch or when no account ID is known; background refresh on iOS and iPadOS, not on tvOS | done |
| Merge, builds, simulator | merged with PLAN-0057 on one integration branch: same builds, check and simulator package tests as PLAN-0057. On the iPad simulator: audio-only download from the Offline watch sheet (22.4 MB estimate, 23.1 MB saved, "Audio only" row), Settings › This Device with Download New Watch Later Videos and New uploads | done |
| Verify | `master` at `57b9f555` after the merges: verify passed (CI with 1827 package tests on macOS, SwiftLint, iOS and tvOS builds; the Smoke stage has no plan yet, OQ-0003) | passed |
| Codex review | audio-only passed in round 2, channel progress in round 3, playlist and Watch Later in round 3, upload alerts in round 4 | passed |
| Device | background refresh and delivered notifications, signed-in channel progress, Watch Later auto-download on a metered network, lock-screen artwork of an audio-only entry | NOT RUN (OQ-0030) |
