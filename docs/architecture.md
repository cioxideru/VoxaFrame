# Architecture overview

> How to update this doc: use `scripts/metrics.sh` for measured source metrics;
> update the target list whenever WS8 changes `Package.swift` targets. This doc describes
> the system as it is. Planned work and verification gaps are in [open questions](OPEN_QUESTIONS.md).
> Source boundaries and ownership updated on 2026-10-17; physical-device acceptance remains separate.

Minimum supported systems are iOS/iPadOS 18.0, native macOS 15.0 and tvOS 18.0
([ADR-0013](adr/0013-minimum-os-18.md)). APIs introduced in OS 26 or later retain availability checks and fallbacks.

## Containers

```mermaid
graph TD
    subgraph Apps["App targets (SmartTubeApp/)"]
        iOS["iOS/iPadOS + native macOS app<br/>(iPhone/iPad/Mac)"]
        TV["tvOS app"]
        Share["Share Extension"]
        Safari["Safari Web Extension"]
        Widget["Download Widget"]
    end
    subgraph Pkg["SmartTubeIOS/ (Swift Package)"]
        UI["SmartTubeIOS<br/>Views, ViewModels, Services"]
        Core["SmartTubeIOSCore<br/>Models, InnerTube API, Stores, Decision engines"]
    end
    subgraph Ext["External systems"]
        InnerTube["InnerTube endpoints<br/>(youtubei.googleapis.com, www.youtube.com)"]
        SponsorBlock["SponsorBlock / DeArrow APIs"]
        Yandex["Yandex voice-over translation"]
        iCloudKVS["iCloud Key-Value Store"]
        WebPlayer["WKWebView-hosted YouTube pages<br/>(BotGuard, N-descrambling, HLS extraction)"]
    end

    iOS --> UI
    TV --> UI
    Share --> Core
    Safari -.->|"re-implements YouTubeLinkHandler.videoID in JS"| Core
    Widget --> Core
    UI --> Core
    Core --> InnerTube
    Core --> SponsorBlock
    Core --> Yandex
    Core --> iCloudKVS
    UI --> WebPlayer
    WebPlayer --> InnerTube
```

Dependency direction: `SmartTubeIOSCore` must never import `SmartTubeIOS`, SwiftUI, UIKit, AVFoundation, or WebKit. The [Core import check](../scripts/check-core-imports.py) enforces permitted imports, including a file-scoped list of remaining legacy adapters tracked in [OQ-0009](OPEN_QUESTIONS.md#oq-0009--architecture-debt). App targets depend on the package; the package never depends on an app target.

## Modules

| Module / area | Directory | Owner workstream | Notes |
|---|---|---|---|
| `SmartTubeIOSCore` | `SmartTubeIOS/Sources/SmartTubeIOSCore/` | WS6 (core hardening), WS3 (tests) | Foundation-only remains the target; explicit legacy imports: Network, JavaScriptCore, ActivityKit, ImageIO and UniformTypeIdentifiers |
| `SmartTubeIOS` (views/view models/services) | `SmartTubeIOS/Sources/SmartTubeIOS/` | WS7 (UI/composition), WS4/WS5 (player) | |
| Playback (`PlaybackViewModel` + AVPlayer path) | `SmartTubeIOS/Sources/SmartTubeIOS/ViewModels/PlaybackViewModel*.swift` | WS4 (seams/pipeline), WS5 (session) | The critical path — see below |
| Shorts player | `SmartTubeIOS/Sources/SmartTubeIOS/Views/Player/ShortsPlayerView*.swift` | WS5 | Vertical-swipe UI over `PlaybackViewModel` on all platforms |
| Stream resolution (JS extractors, descramblers) | `SmartTubeIOS/Sources/SmartTubeIOS/Services/YouTube*.swift`, `BotGuardWebViewRunner.swift` | WS4 | New `StreamResolver` target planned (WS8) |
| App targets, composition roots | `SmartTubeApp/Sources/`, `SmartTubeApp/Smart Tube/` | WS7, WS1 | |
| Tests | `SmartTubeIOS/Tests/`, `SmartTubeApp/UITests/` | WS3 | |
| Tooling / CI | repo root, `.github/`, `scripts/` | WS1 | |
| Docs / plans | `docs/**` | WS2 | [Plan lifecycle](exec-plans/README.md) |

The private ownership/modernization records have not been imported or checked; see [OQ-0001](OPEN_QUESTIONS.md#oq-0001--public-documentation-migration).

## Home feed and settings

App entry points own one `HomeViewModel`, inject it into the visible Home and attach
`HomeWidgetPublisher` to its completed result. The app's separate `BrowseViewModel`
still serves navigation and other sections, but does not fetch a hidden Home feed.
Session changes invalidate pending Home results and clear the widget; access-token
rotation preserves the existing feed. Widget image work runs outside the main actor;
the final snapshot write and sign-out clear are serialized together.

Home's section model receives the saved History setting before authentication or
section loading. Core retains settings data and SponsorBlock decisions; the theme's
SwiftUI mapping and SponsorBlock's native seek adapter live in `SmartTubeIOS`.

## Playback

The current AVPlayer path still uses an ordered cascade. [ADR-0005](adr/0005-stream-source-pipeline.md) proposes an adapter pipeline; it is not implemented:

1. A tap reaches `PlayerRouter.open` (`PlayerRouter.swift`).
2. `PlayerRouter` presents the AVPlayer pipeline (the embed players were removed — [ADR-0010](adr/0010-remove-iframe-player.md)):
   `PlayerStateStore` → `PlayerView.onAppear` → `PlaybackViewModel.load` → `loadAsync` → a VISIONOS-client HLS attempt (then the iOS-client one if VISIONOS returns no HLS) → `exhaustiveRetry` if that fails. Once audio tracks are known, `applyAudioLanguagePolicy` (`PlaybackViewModel+VoiceOver.swift`) may start a Yandex voice-over translation.
3. `exhaustiveRetry` now lives in `PlaybackViewModel+ExhaustiveRetry.swift`; concurrent paths live in `+FallbackRace.swift`, with stream loading, attempts, and observer helpers in separate extensions. Splitting files has not replaced the ordered cascade with `ResolutionPipeline`.
4. Successful paths perform `.readyToPlay` bookkeeping: duration refresh, seek restore, audio-track loading, loading-state reset, and timing. Parity and ownership work remain tracked in [OQ-0002](OPEN_QUESTIONS.md#oq-0002--stream-pipeline-and-contributor-guide).

`InitialPlayerInfoSource` owns initial metadata acquisition: cached info, an existing shared fetch, then VISIONOS and the existing legacy operation. It returns the source origin so the view model retains the correct HLS hint. It does not own an AVPlayer or replace the remaining fallback cascade.

`PlaybackDemandCoordinator` is the single Foundation-only policy owner for optional transfer priority. The AVPlayer adapter publishes preparation, actual playback, later buffering and deliberate pause. Cache prefetch, native Shorts preparation and offline transfers subscribe to the same signal. Owner tokens, stable recovery and a bounded later-buffer wait prevent stale events and repeated pauses from monopolizing the connection.

Offline state belongs to `OfflineLibraryStore`: an actor writes an atomic local manifest with stable job IDs and distinct retry attempts. `OfflineCoordinator` projects that state into the UI and admits eligible jobs in FIFO order up to the limit in `AppSettings` (default two, selectable from one to four). Resolving and downloading each occupy a slot; a lower limit leaves active jobs running, and retries join the queue tail. `OfflineDownloadTransport` uses system background URLSession downloads and iOS AVAssetDownloadURLSession for complete HLS packages; durable completion receipts connect system delivery to the manifest. File ranges run sequentially within each job, independently across jobs, and playback demand suspends every active transfer. HLS packages stay at Apple's provided location. VOT preparation polls are deferred in the durable queue so another video can proceed while translation is being prepared. Downloaded original audio and VOT audio are separate assets; local playback never enters the online stream fallback.

A job paused by the person keeps its state and attempt; the manifest records the pause (`pausedByUser`), the coordinator skips it when admitting jobs and frees its slot, and the transport holds that attempt's tasks suspended per attempt, so lifting the playback-demand suspend never resumes it. On launch and after storage recovers, the transport's pauses are replaced by the durable ones before playback yielding is lifted. Pausing has one order: the pause is written to the manifest, then the transport parks a running direct file (cancels it for resume data, writes `<attempt>.resume`, and returns once the cancelled task's completion is handled), and only then does the job return to the queue with the same attempt, its complete ranges staying in `<attempt>.mp4`. Startup recovery keeps the attempt of a paused job that has resume data, even before its first complete range. The next start, after a fresh resolution, continues from the resume data, or with a Range request after the complete ranges when that data is missing or its URL has expired. An HLS package is only suspended; if its task does not survive a relaunch, the job says it starts over. Cancelling a job no transfer owns removes the attempt's partial file, receipt and resume data. The Offline screen shows the device's free space (important usage; plain capacity on tvOS) beside the used total and warns when the queued estimates leave less than `OfflineSizes.lowSpaceThreshold`; the download sheet, adding a track in Playback options and every retry ask before queueing in that case.

`NetworkConnectivity` (Core, Foundation-only) fans out network path changes behind `ConnectivityMonitoring`; `SystemNetworkPathMonitor` in the app module is the process's one `NWPathMonitor` and feeds it, started by each app entry point. `InnerTubeAPI` clears visitor data on a satisfied-to-satisfied change, `VideoPreloadCache` throttles prefetch, and the shells open Offline when the app starts without a network and offer it in a dismissible banner when the network drops later.

Shorts use `ShortsPlayerView` over `PlaybackViewModel` on every platform. The proposed `PlaybackSession` remains [open](OPEN_QUESTIONS.md#oq-0009--architecture-debt).

On iOS, `PlayerStateStore` owns the regular player's persistent `AVPlayerLayer`,
PiP controller and delegate. Fullscreen and mini-player containers attach that
same layer only when their presentation is active. PiP entry dismisses fullscreen;
the UIKit presenter confirms restoration after presentation and layout finish.
Shorts own a separate playback view model and stop the regular player on entry.
That model owns one native next-video preloader; the prepared player is adopted intact on swipe
and managers/observers follow it. Backgrounding, dismissal and memory pressure cancel preparation.
The view's Core feed window bounds recent navigation and cursors; see [ADR-0011](adr/0011-bounded-native-shorts-preloading.md).
Their audio/translation picker is shared with the regular player. `AppSettings`
stores independent Shorts language, automatic translation, lively voice and original
audio choices, seeded from legacy settings once on upgrade. The Shorts playback model
resolves those preferences on initialization and every settings update; the shared
picker writes only the active player's preferences. Both reuse the same Yandex service
and Keychain token, and read the same persisted Fit/Fill setting.
Account Shorts come from authenticated subscription
pages plus Shorts present in Home recommendations; signed-out discovery uses search.
Signed in, the full-screen Shorts player continues after the presented Shorts with the
TV `reel/reel_watch_sequence` (`InnerTubeAPI.fetchShortsFeed`, parser `ShortsSequence`),
seeded with the Short it opened at; an HTTP or JSON error, `logged_in=0` or a page
without Shorts falls back to signed-out search, sent without cookies. Sequence entries
carry only the video ID: before the page reaches the player, core looks up each Short's
title, channel and channel ID with `reel/reel_item_watch` (same TV client), at most
`InnerTubeAPI.shortsMetadataConcurrency` at once and all before one absolute deadline,
`InnerTubeAPI.shortsMetadataTimeout` away (`ShortsMetadataDeadline`). The account and
Brand Account are read once per page: that snapshot picks the page's source and signs
the sequence request and its lookups, and a lookup is not sent once either has changed.
A sequence continuation names the sign-in (`InnerTubeAPI.signInSession`: a token after a
sign-out starts the next one, a refreshed token keeps it) and the Brand Account that got
it, and is not sent for another one; a stored Brand Account the account no longer has
falls back to the primary one as a new session, like a switch (`AuthService.applyChannels`).
A failed or late lookup leaves that Short in place with empty fields, which the
overlay does not draw. The player, history and SponsorBlock read the feed's video as
before. Sequence pages go only at the end of the feed. `ShortsFeedWindow` reads a page's
source from its tokens: `reel:` ones (also on the search a refusal moves the end to)
keep the end's own cursor; every other page is the presentation's source, whose one
cursor both ends share as before, and a `srch:` token continues the signed-out search
whoever is signed in. When that source ended before the end's first page, the end asks
with a bare `reel:`, which only starts the sequence. The window remembers every Short
that stayed in it once added, and a page added at the end never repeats one.
Home is the recommendations feed only (TV home browse and its continuations); the
subscription shelf it loads feeds the Shorts rows and never adds regular videos to Home.
The Shorts player retains source-tagged continuation tokens and discards them when
the account changes. Empty/duplicate page scanning is bounded per request; the
Shorts section preserves its continuation for the user to request more. This is
not a replica of YouTube's mobile reel ranking.
Presentation reads video identity from the playback model, with no separate current-video
copy. A stopped, parked item is excluded from presentation until explicitly reopened.

`PlaybackAudioSession` serializes native audio-session transitions outside `MainActor`.
Each playback intent can be revoked synchronously before delayed activation or stop
work finishes. UI resume paths own one cancellable task; ready callbacks can publish
metadata while that task waits to start the current item. Configuration is deferred
until playback, and transition outcomes/durations are recorded in the local log.
Stopped player items and idle WebViews retain a 60-second reuse window; memory
pressure can release them earlier without interrupting active playback or requests.

Current source inspection is distinct from [device acceptance](OPEN_QUESTIONS.md#oq-0005--playback-device-acceptance).

## Deep links

Four entry adapters converge on one point:

- Share Extension → `YouTubeLinkHandler.videoID`
- Siri Shortcuts
- Safari Web Extension (re-implements `YouTubeLinkHandler.videoID` in JavaScript, kept in sync by hand with a policing test — a duplication WS6 should resolve)
- Custom URL scheme

Entry adapters use browse state and app/view observers to open their destinations. `PlayerRouter` selects the iOS player; a shared app-wide navigation router remains proposed. Navigation and composition consolidation are tracked in [OQ-0009](OPEN_QUESTIONS.md#oq-0009--architecture-debt).
