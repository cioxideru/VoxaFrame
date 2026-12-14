# Execution plans

Multi-step implementation work lives here. Design descriptions belong in [design](../design/),
decisions in [ADRs](../adr/README.md), and historical investigations in [archive](../archive/).
The [document index](../README.md) lists every document; [open questions](../OPEN_QUESTIONS.md)
tracks unfinished work, debt, missing verification, and decisions.

## Lifecycle

- Give a plan a permanent `PLAN-NNNN` ID; preserve existing issue/task IDs.
- Put it in `active/` with a plain `Status: active` or `Status: blocked` line (a list prefix is allowed).
- Record owner, Git boundary and working-tree state, scope, constraints, basis, next deliverable,
  acceptance criteria, dependencies, blockers, and a checkpoint table with evidence and review results.
- Keep execution evidence distinct from the original design. `NOT RUN` describes a check, not success.
- Move to `completed/` and set `Status: completed` when accepted work is delivered. For a historical,
  cancelled, superseded, or partial delivery, add `Resolution:` explaining the outcome, evidence,
  replacement, and any remaining items in the open-question register. Moving a file alone proves nothing.
- Directory `README.md` files are indexes, not plans. Do not reuse IDs or invent commit/review evidence.

## Active

- [PLAN-0060: SABR playback](active/sabr-playback.md) — SABR-only videos (OQ-0031) play through a local HLS server; first iPad run plays, long playback and audio tracks open.

- [PLAN-0027: VoxaFrame redesign](active/voxaframe-redesign.md) — staged SwiftUI rollout of the new interface; stage 0 in progress.

- [PLAN-0004: Firebase removal review fixes](active/firebase-review-fixes.md) — review findings 2–6; coordinator owns build/test acceptance.

- [PLAN-0005: Home feed review fixes](active/home-review-fixes.md) — implementation and coordinator acceptance.

- [PLAN-0003: BotGuard / PoToken](active/BotGuard.md) — implemented foundations; live acceptance and token lifetime remain open.

## Completed

- [PLAN-0059: Solve `sig` and `n` challenges for the TV client](completed/stream-challenge-solver.md) — cancelled: the JavaScriptCore EJS solver worked on the iPad, but every client answered the OQ-0031 video with SABR-only formats, nothing ciphered to solve; code removed, a per-answer log of URL kinds kept.

- [PLAN-0058: Third batch from neighbouring forks](completed/fork-batch3-0058.md) — audio-only downloads with saved covers, whole-playlist downloads grouped in Offline, opt-in Watch Later auto-download (Wi-Fi only, per account), YouTube progress on channel pages with one versioned session publication, opt-in new-upload notifications; four branches, Codex review, merged with PLAN-0057; device checks in OQ-0030.

- [PLAN-0057: Second batch from neighbouring forks](completed/fork-batch2-0057.md) — media services reset recovery, external display, lock-screen progress and chapters, patient stall recovery, download pause, free space, Offline without a network, channel search, sized iPad thumbnails, pull-to-refresh keeps lists; five branches, Codex review, two acceptance fixes in the simulator, verify passed; device checks in OQ-0029.

- [PLAN-0056: Small fixes from neighbouring forks](completed/fork-fixes-0056.md) — downloaded videos resume, playback resumes after a second interruption, owner-scoped lock-screen controls, PiP pauses are not stalls, rapid seeks add up, late sign-in replies after sign-out dropped, code sign-in survives temporary errors, exact speed labels, mini player off closes the player; four parallel branches, Codex review, package checks and iOS/tvOS builds passed; device checks in OQ-0028.

- [PLAN-0055: Share a downloaded video as one file](completed/offline-file-share.md) — Playback options prepare the chosen video, audio and Yandex voice-over as one MP4 (passthrough, or a re-encode for the voice-over mix) for the share sheet, plus Save to Disk on macOS; shareable variants marked, HLS hides the File section; doubled length of YouTube's fragmented MP4 fixed; package checks, all builds and an iPad check passed; HLS export in OQ-0027.

- [PLAN-0054: Resume follows YouTube's full completion](completed/remote-completion-resume.md) — a video YouTube reports as 100 % watched starts from the beginning and the older position saved on the device is dropped (OQ-0025); store tests, package checks, SwiftLint and iOS/tvOS/macOS builds passed.

- [PLAN-0052: Personalized Shorts feed](completed/shorts-personal-feed.md) — signed in, the full-screen Shorts feed continues after the shelf with the account's `reel_watch_sequence` for the selected Brand Account, titles looked up in core, continuations bound to the sign-in and channel, search fallback without cookies; package checks, all builds, Codex review and Fable audit passed; device check in OQ-0026.

- [PLAN-0053: History follows the account order](completed/history-account-order.md) — account history leads, unsynced on-device watches placed around it, History refreshes on return; package checks, iOS/tvOS builds and a signed-in iPad check passed.

- [PLAN-0051: Buffered range on the player timeline](completed/timeline-buffered-range.md) — buffered part of the current item on iOS, macOS and tvOS from `loadedTimeRanges` and the item length; package checks, all builds, Codex review and Fable audit passed; only the dark iOS simulator was seen (OQ-0019).

- [PLAN-0050: Small fixes from upstream, forks and Android](completed/upstream-small-fixes.md) — Home opens on the first visible section, YouTube's full completion beats an older local position on cards and Offline rows, six landscape grid columns on iPad and Mac with width-aware Playlist and Channel grids; package checks, all builds, Codex review and Fable audit passed; resume closed by PLAN-0054.

- [PLAN-0049: Candidates from upstream and its forks](completed/upstream-fork-candidates.md) — channel Videos-tab pagination, SponsorBlock end tolerance and watchable skipped segments, Brand Account switching, local search ordering and AndroidVR removal; subscriptions needed no change; package checks, all builds and an iPad playback check passed; Brand Account and Apple TV checks in OQ-0023.

- [PLAN-0048: Live streams in watch history](completed/live-stream-history.md) — a ready item with an indefinite duration is tracked as a live stream: pings with `len=0`, no final ping, no resume position; package checks and a signed-in iPad history check.

- [PLAN-0047: Features broken by anonymous or wrong-client requests](completed/anonymous-request-fixes.md) — related videos from lockups, end cards from the account player, `FEtopics_*` category pages, live tiles not Shorts, dead Bearer paths removed; package checks, all builds and a signed-in iPad check passed.

- [PLAN-0046: Watch history sync with YouTube](completed/watch-history-sync.md) — account-bound tracking URLs from the downgraded TV client reach the player on every stream path; package checks, all builds and a signed-in iPad check in the official app passed.

- [PLAN-0045: Card feedback from TV feed menus](completed/card-feedback-tokens.md) — feedback tokens from TV tile menus and `get_panel`; Don't Like only where YouTube offers it; package checks and a signed-in iPad check passed; WEB cards open (OQ-0022).

- [PLAN-0044: App performance candidates](completed/app-performance-candidates.md) — one save per settings action, no channel-page reload on token refresh; other candidates measured and unchanged; package checks and all builds passed.

- [PLAN-0043: Player controls placement](completed/player-controls-layout.md) — centered transport, aligned bottom groups and direct Up Next; compact icons, larger text and iPhone/iPad simulator checks passed.

- [PLAN-0042: Up Next on iPhone and iPad](completed/player-up-next.md) — shared queue/recommendations panel, compact More menu; native checks, iOS/tvOS builds and eight simulator UI tests passed.

- [PLAN-0041: One card menu on every screen](completed/unified-card-menu.md) — Shorts cards share the full video card menu and More button; Don't Like This Video asks first; focused UI tests passed.

- [PLAN-0040: Channel subscription in card menus](completed/card-channel-subscription.md) — avatar-only player channel row; Go to Channel and subscription status in video and Shorts card menus; checks and focused UI tests passed.

- [PLAN-0039: HIG review fixes](completed/hig-review-fixes.md) — whole-app HIG review; SponsorBlock palette, compact subscription row, navigation, feedback, accessibility and polish across six packages; checks, builds and focused UI tests passed.

- [PLAN-0038: Video feedback confirmation](completed/video-feedback-confirmation.md) — confirmation for both feedback actions, secondary commands under an ellipsis submenu and direct channel navigation; fixture UI and platform checks passed.

- [PLAN-0037: SourceKit-LSP scan](completed/sourcekit-lsp-scan.md) — 500 Swift files checked; macOS UI-test compilation and the player's root-controller capture fixed; CI and all three platform test builds passed.

- [PLAN-0036: iPad reading panels and offline library](completed/ipad-reading-offline-layout.md) — readable panels with channel navigation, compact library cards with Play choices, filtered download dialogs and active-progress summary; package/platform/UI checks passed.

- [PLAN-0035: Audio and translation grouping](completed/audio-translation-grouping.md) — separate YouTube/Yandex groups in both dialogs; visually verified and accepted on iPad.

- [PLAN-0034: Offline language defaults](completed/offline-russian-defaults.md) — settings-based audio/Yandex defaults and lower bitrate; download and player labels, absent duplicate choices and working audio confirmed on iPad.

- [PLAN-0032: Saved translation language](completed/offline-translation-language.md) — original-language selection fixed; repaired saved Russian audio, pause and seeking confirmed on iPad.

- [PLAN-0033: iPad sidebar launch warning](completed/ipad-sidebar-state-warning.md) — warning and Queue identity regression fixed; five focused iPad UI tests pass, broader Split View acceptance remains in OQ-0019.

- [PLAN-0031: Offline Yandex translation](completed/offline-yandex-translation.md) — original-language fix verified on iPad; Kazakh service refusal tracked in OQ-0018.

- [PLAN-0030: Resume worktrees and release 5.18](completed/worktree-release-5-18.md) — four pending tasks integrated; 1,347 unit tests, 16 iPad UI tests and all platform builds passed; v5.18 published.

- [PLAN-0028: Physical iPad offline cleanup](completed/offline-ipad-cleanup.md) — protected-package deletion, foreground transfers and background video completion; remaining hardware acceptance in OQ-0018.

- [PLAN-0026: Delete all offline videos](completed/offline-delete-all.md) — confirmed bulk cancellation and cache cleanup.

- [PLAN-0025: Offline selection and deletion](completed/offline-selection-cleanup.md) — explicit video/audio/translation choices and file cleanup.

- [PLAN-0024: Full-screen level gestures](completed/player-level-gestures.md) — brightness/volume adjustment, iPhone/iPad gesture conflict checks and physical iPad calibration.
- [PLAN-0023: VoxaFrame identity](completed/voxaframe-branding.md) — app name, original icon and platform acceptance.
- [PLAN-0020: Playback priority](completed/playback-priority.md) — shared playback demand and bounded optional transfers.
- [PLAN-0022: Initial stream source boundary](completed/stream-source-boundary.md) — isolate initial metadata acquisition without changing fallback order.
- [PLAN-0021: Offline library](completed/offline-library.md) — background media downloads and saved audio translations.

- [PLAN-0019: Independent Shorts playback speed](completed/shorts-playback-speed.md) — separate persisted speed, synchronized translation and native-resume fix; 1092 native tests, three iPad UI tests and iOS/tvOS Release app + UI-test builds.

- [PLAN-0018: Watched-video settings and fork link](completed/hide-watched-settings.md) — consistent feed filtering, 5–100% thresholds and fork URL; 1088 native tests, three iPad UI tests and iOS/tvOS Release builds.

- [PLAN-0017: Subscriptions](completed/subscriptions.md) — account operations and complete channel lists; five fixture UI tests, live subscribe/unsubscribe with restoration, native checks and platform builds.

- [PLAN-0016: iPad menu overlap](completed/ipad-menu-overlap.md) — delegated correction; simulator and physical navigation checks pass, rare sequence remains OQ-0017.

- [PLAN-0015: Bounded Shorts preloading](completed/shorts-preloading.md) — native next-video preparation, bounded retention; 1069 native tests, five iPad UI tests, four memory graphs and iOS/tvOS builds.

- [PLAN-0014: Preserve account feed pagination](completed/shorts-feed-pagination.md) — active-tab and continuation ownership; native checks, four iPad UI tests and iOS/tvOS builds pass.

- [PLAN-0013: Independent Shorts translation settings](completed/shorts-translation-settings.md) — separate persisted preferences; native checks, four focused iPad UI tests and iOS/tvOS builds pass.

- [PLAN-0012: Account Shorts and shared playback controls](completed/shorts-account-controls.md) — account sources, bounded continuation, shared translation/audio and Fit/Fill; native checks, five iPad UI tests and iOS/tvOS builds pass.

- [PLAN-0011: Resource ownership and lifecycle](completed/resource-quality.md) — twelve sequential fixes; native and iPad Simulator package tests, nine iPad UI tests and iOS/tvOS builds pass; physical device checks remain deferred.

- [PLAN-0010: iPad performance](completed/ipad-performance.md) — redundant feed loads fixed; physical launch, scrolling, navigation and PiP checks passed, broader performance acceptance remains OQ-0013.

- [PLAN-0009: Shorts and player presentation stability](completed/player-shorts-stability.md) — controls, bounded readiness and presentation fixes; focused physical iPad PiP and Shorts checks passed, wider acceptance remains OQ-0005.

- [PLAN-0008: Remember playback quality](completed/remember-playback-quality.md) — saved intent, resolution-first fallback and persistence checks.

- [PLAN-0007: Player Fit / Fill control](completed/player-video-scale.md) — toolbar toggle, playback continuity and rotation checks.

- [PLAN-0006: Feed spacing, app version and AVPlayer Shorts](completed/feed-version-shorts.md) — delivered code and simulator checks; physical performance acceptance remains OQ-0013.

- [PLAN-0001: TOS player iOS port](completed/tos-player-ios-plan.md) — historically delivered; superseded by [ADR-0010](../adr/0010-remove-iframe-player.md).
- [PLAN-0002 / #89: Shorts duration guard](completed/task-89-short-detection-issue.md) — fix and regression tests present.

Reviewed against the working tree on 2026-10-17. Historical closure is not a fresh test result.
