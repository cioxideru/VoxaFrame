# PLAN-0056: Small fixes from neighbouring forks

Status: completed (2026-12-10)
Resolution: all nine items delivered and merged into `master`; Codex accepted the playback-resume branch in round 2,
sign-in in round 3 and seek in round 4; the UI branch was small and unreviewed. `master` passed CI (1596 package
tests), SwiftLint and the iOS/tvOS builds; package tests in the iOS Simulator passed on the merged code. Checks the
Simulator cannot do (PiP, lock screen, interruptions, offline resume on a device) are NOT RUN and tracked in OQ-0028.

- Owner: coordinator; four parallel executors (one Git worktree and branch each, disjoint files), merged into
  `master` one by one by the coordinator.
- Git boundary: branches `fork-fixes-playback-resume`, `fork-fixes-playback-seek`, `fork-fixes-auth`, `fork-fixes-ui`
  from `master` at `63ee0f23`.
- Basis: review of 2026-12-10 of the forks of [milika/SmartTubeIOS](https://github.com/milika/SmartTubeIOS) with
  commits beyond upstream (about 30 of 102). Each item below was confirmed in our code before it was planned; items
  already present here (background downloads, full subscription list, SponsorBlock end tolerance, visionOS-first start
  and others) were dropped.
- Constraints: `SmartTubeIOSCore` stays Foundation-only; no new branches in the playback fallback cascade (ADR-0005);
  Yandex voice-over is held and resumed only through `setVideoPlaying`.

## Items

1. **Downloaded videos resume where they stopped** (fork bdi-dev). Local playback skips the resume logic of the
   streaming path, so an offline video always starts from 0.
2. **Playback resumes after a second interruption** (fork AmbrosiaAS). A second `.began` overwrites
   `wasPlayingBeforeInterruption`.
3. **Lock-screen handlers belong to their player** (fork AmbrosiaAS). Every player removes all remote-command targets,
   so stopping the Shorts player strips the main player's controls.
4. **A pause from Picture in Picture is not a stall** (fork ThomasHack). A rate drop to 0 while `isPlaying` triggers
   stall recovery, which restarts playback.
5. **Quick ±10 s presses add up; SponsorBlock outro works before the duration is known** (fork gancoe).
6. **A token refresh that finishes after sign-out is dropped** (fork axrbarsic, idea only). Refresh, user info and the
   cookie exchange write tokens without checking `sessionGeneration`.
7. **Sign-in survives a temporary Google error** (fork bdi-dev). Device-code polling retries only `URLError`.
8. **Exact playback speed labels** (fork bdi-dev). `%.2g` shows 1.25 as 1.2× and 1.75 as 1.8×.
9. **"Mini player off" is respected everywhere** (fork say4n). System dismissal, leaving PiP and turning the setting
   off while minimized still show the mini player.

Executors: items 1–3 `fork-fixes-playback-resume`, 4–5 `fork-fixes-playback-seek`, 6–7 `fork-fixes-auth`,
8–9 `fork-fixes-ui`.

## Acceptance

- A Swift Testing test for each change at its seam, no live network, no `Task.sleep`.
- `scripts/ci.sh`, SwiftLint and the ast-grep rules on each branch and again on `master` after the merges; iOS and
  tvOS builds after the merges.
- Codex review of the playback and sign-in branches; the UI branch is small and goes unreviewed.
- Device checks that the Simulator cannot do (PiP pause, lock-screen controls, interruptions) go to the open
  questions register if they are not run.

## Checkpoints

| Step | Evidence | Result |
|---|---|---|
| Review | forks compared with upstream and our `master`; candidates checked in our code on 2026-12-10 | done |
| 1–3 | `OfflineLocalResumeTests` (saved position restored once the local item is ready; YouTube's full completion starts from 0), `PhoneCallInterruptionTests` (a second `.began` keeps the first answer), `RemoteCommandRegistryTests` and `NowPlayingCommandsTests` (a non-owner's stop or suspend keeps the owner's handlers and Now Playing info); lock-screen commands are installed when a player starts playback | done |
| 4–5 | `PlaybackAudioSessionTests` (external pause and play keep `isPlaying` in step, also in the last second and during a pending stall recovery), `PlaybackSeekRelativeTests` (rapid relative seeks add up; a stale completion cannot clear a newer seek), `SponsorBlockSkipManagerTests` (outro ends the video before the item length is known) | done |
| 6–7 | `AuthSessionFixesTests`: late refresh, device-code exchange and account replies after sign-out are dropped; MergeSession cookies go to an isolated store and reach the shared store only for the current session (production loader with a held `Set-Cookie` response); polling continues on 5xx, 429, `slow_down` and undecodable bodies | done |
| 8–9 | `PlaybackSpeedLabelTests` (one locale-aware label: 1.25×, 1.75×), `MiniPlayerPolicyTests` (swipe-down, end of PiP and the setting turned off close the player when the mini player is off; a cover leaving for PiP keeps playing) | done |
| Merge and builds | integration branch with all four merged: iOS and tvOS app builds passed; package tests in the iOS Simulator 1612 passed, 1 skipped (pre-existing), including the iOS-only lock-screen and mini-player suites. After the review fixes, `master` at `ecc5441b`: verify passed (CI with 1596 package tests, SwiftLint, iOS and tvOS builds) | done |
| Review | Codex: resume branch passed in round 2 (Now Playing ownership); auth passed in round 3 (cookie isolation, then a test of the production loader); seek branch: round 1 seek generations and last-second pause, round 2 pause during stall recovery, round 3 background quality upgrade on external pause; seek passed in round 4; UI branch unreviewed (small) | passed |
| Device | PiP pause and play, lock-screen controls with Shorts, interruptions, offline resume on a real device | NOT RUN |
