import AVFoundation
import Foundation
import SmartTubeIOSCore

private let playerLog = ViewModelLogger(category: "Player")

// MARK: - Media services reset
//
// When mediaplaybackd (mediaserverd) dies, every AVPlayer in the process stays failed with
// AVError.mediaServicesWereReset (-11819) until it is replaced. iOS and tvOS announce the reset
// through AVAudioSession; macOS has no audio session, so every platform also watches the
// player and its item for that error. Recovery pauses, rebuilds the video and voice-over
// players, re-arms the audio session and reloads the current video at its position.
// Recovery follows the user's playback intent, not the transport state: a reset itself drops the
// rate, and loading or a translation hold also leave the player silent. A player recovers at once
// only while it owns the audio session, nobody paused it on purpose (`playbackDemand.isPaused`:
// in-app, lock screen, PiP, suspend, interruption) and the app is not paused in the background.
// Any other player keeps its state and is rebuilt when playback is requested again (play, resume,
// load, Try Again), so a reset never restarts hidden playback or takes the audio session from the
// player in front. The notification and the players' errors of one reset are one event.
// One automatic attempt per failure: if the replacement itself fails the same way before any item
// becomes ready, an error with Try Again is shown instead of looping.

/// State the view model keeps for media services reset recovery (stored outside the extension).
@MainActor
final class MediaServicesResetRecovery {
    /// Builds the replacement video player; tests inject a factory to observe the swap.
    var makePlayer: @MainActor () -> AVPlayer = { AVPlayer() }
    /// Automatic recoveries since a rebuilt player last had a ready item.
    var unconfirmedRecoveries = 0
    /// Position to resume at when the reload of `videoID` restores its saved position.
    var resumePosition: (videoID: String, position: TimeInterval)?
    /// The player died while inactive; it is rebuilt when it is used again.
    var needsRebuild = false
    /// The app went to the background with background playback off: nothing may start until it returns.
    var isBackgroundPaused = false
    /// The replacement built for the latest reset, until its item becomes ready: a notification
    /// arriving meanwhile is the same reset reported late, not a new one.
    weak var replacementAwaitingReady: AVPlayer?
    // Set on MainActor only; deinit reads it after the last reference is gone.
    nonisolated(unsafe) var notificationCenter = NotificationCenter.default
    // Registered and removed on MainActor; deinit only releases the final token.
    nonisolated(unsafe) var resetObserver: (any NSObjectProtocol)?
    // Replaced on MainActor with each player; deinit only invalidates the final observers.
    nonisolated(unsafe) var playerObservers: [NSKeyValueObservation] = []

    /// One automatic rebuild per failure; a second failure in a row asks the user.
    static let maxAutomaticRecoveries = 1

    deinit {
        if let resetObserver { notificationCenter.removeObserver(resetObserver) }
        playerObservers.forEach { $0.invalidate() }
    }
}

/// Shown when the automatic recovery did not bring playback back; Try Again rebuilds again.
struct MediaServicesResetError: LocalizedError {
    var errorDescription: String? {
        String(localized: "Playback was interrupted by the system. Tap Try Again to continue.", bundle: .module)
    }
}

extension PlaybackViewModel {
    /// AVErrorMediaServicesWereReset; the macOS SDK doesn't export the case, the code is the same.
    #if canImport(UIKit)
    nonisolated static let mediaServicesResetErrorCode = AVError.Code.mediaServicesWereReset.rawValue
    #else
    nonisolated static let mediaServicesResetErrorCode = -11819
    #endif

    nonisolated static func isMediaServicesReset(_ error: (any Error)?) -> Bool {
        guard let error else { return false }
        if error is MediaServicesResetError { return true }
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain, nsError.code == mediaServicesResetErrorCode {
            return true
        }
        return isMediaServicesReset(nsError.userInfo[NSUnderlyingErrorKey] as? NSError)
    }

    #if canImport(UIKit)
    /// iOS/tvOS announce the reset before (or instead of) the players reporting it.
    func setupMediaServicesResetObserver(center: NotificationCenter = .default) {
        let recovery = mediaServicesReset
        if let observer = recovery.resetObserver { recovery.notificationCenter.removeObserver(observer) }
        recovery.notificationCenter = center
        recovery.resetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleMediaServicesReset(failedPlayer: nil) }
        }
    }
    #endif

    /// Watches `player` and its current item for the reset error; replaces the previous player's observers.
    func observeMediaServicesFailures(of player: AVPlayer) {
        mediaServicesReset.playerObservers.forEach { $0.invalidate() }
        mediaServicesReset.playerObservers = [
            player.observe(\.status, options: [.new]) { [weak self] source, _ in
                Task { @MainActor [weak self, weak source] in self?.mediaServicesStatusChanged(of: source) }
            },
            player.observe(\.currentItem?.status, options: [.new]) { [weak self] source, _ in
                Task { @MainActor [weak self, weak source] in self?.mediaServicesStatusChanged(of: source) }
            },
        ]
    }

    func mediaServicesStatusChanged(of source: AVPlayer?) {
        guard let source, source === player else { return }
        if source.status == .failed, Self.isMediaServicesReset(source.error) {
            handleMediaServicesReset(failedPlayer: source)
        } else if let item = source.currentItem {
            if item.status == .failed, Self.isMediaServicesReset(item.error) {
                handleMediaServicesReset(failedPlayer: source)
            } else if item.status == .readyToPlay {
                mediaServicesReset.unconfirmedRecoveries = 0
                mediaServicesReset.replacementAwaitingReady = nil
            }
        }
    }

    /// True while the user expects this player to play now (loading, stalled and translation holds included).
    var wantsPlaybackAfterMediaServicesReset: Bool {
        currentVideo != nil && ownsPlaybackAudioSession && !playbackDemand.isPaused
            && !mediaServicesReset.isBackgroundPaused && !isHandlingAudioInterruption
    }

    /// Called before a silent player is settled as paused from outside: the reset's own rate drop is no
    /// user pause. True when the player failed with the reset and recovery took over instead.
    func mediaServicesResetCausedPause() -> Bool {
        guard Self.hasMediaServicesResetFailure(player) else { return false }
        handleMediaServicesReset(failedPlayer: player)
        return true
    }

    /// Background playback off: the app keeps the player paused until it returns to the foreground.
    func setBackgroundPausedForMediaServicesReset(_ paused: Bool) {
        mediaServicesReset.isBackgroundPaused = paused
    }

    /// `failedPlayer` nil: the system notification, which concerns whatever player is current.
    func handleMediaServicesReset(failedPlayer: AVPlayer?) {
        if let failedPlayer, failedPlayer !== player { return }
        if failedPlayer == nil, let replacement = mediaServicesReset.replacementAwaitingReady, replacement === player,
            !Self.hasMediaServicesResetFailure(replacement)
        {
            playerLog.notice("[mediaReset] notification for the reset already being recovered — ignored")
            return
        }
        audioSession.markMediaServicesReset()
        guard wantsPlaybackAfterMediaServicesReset else {
            if !mediaServicesReset.needsRebuild {
                playerLog.notice(
                    "[mediaReset] media services were reset — inactive player, rebuild deferred (video=\(self.currentVideo?.id ?? "nil"))"
                )
            }
            mediaServicesReset.needsRebuild = true
            deferRecoveryUntilPlaybackIsRequested()
            return
        }
        let automatic = mediaServicesReset.unconfirmedRecoveries < MediaServicesResetRecovery.maxAutomaticRecoveries
        playerLog.error(
            "[mediaReset] media services were reset — video=\(self.currentVideo?.id ?? "nil") automatic=\(automatic)")
        rebuildPlayersAfterMediaServicesReset()
        if automatic {
            mediaServicesReset.unconfirmedRecoveries += 1
            // A failure the load cascade already reported must not make retryLoad rebuild again.
            error = nil
            retryLoad()
        } else {
            isLoading = false
            error = MediaServicesResetError()
        }
    }

    /// Called by `retryLoad`: when the shown failure is a media services reset, Try Again rebuilds too.
    func prepareRetryAfterMediaServicesReset() {
        guard mediaServicesReset.needsRebuild || Self.isMediaServicesReset(error) || player.status == .failed
        else {
            // An ordinary retry resumes from the stored watch state, not from an earlier recovery;
            // the recovery's own reload runs right after the rebuild, while its replacement awaits readiness.
            if mediaServicesReset.replacementAwaitingReady !== player { mediaServicesReset.resumePosition = nil }
            return
        }
        mediaServicesReset.unconfirmedRecoveries = 0
        rebuildPlayersAfterMediaServicesReset()
    }

    /// Called by `load(video:)`: a player that died while inactive is replaced before the new load.
    /// A recovery position belongs to the reload that captured it: an explicit load drops it unless it
    /// is this very reopen of the video whose player died.
    func rebuildDeferredPlayerBeforeLoad(of video: Video) {
        if mediaServicesReset.needsRebuild {
            rebuildPlayersAfterMediaServicesReset()
            if mediaServicesReset.resumePosition?.videoID != video.id { mediaServicesReset.resumePosition = nil }
        } else {
            mediaServicesReset.resumePosition = nil
        }
    }

    /// Called when playback is requested again (play, resume, interruption end): a player that died
    /// while paused or suspended reloads its video at its position. True when that reload took over.
    func reloadDeferredPlayerForPlayback() -> Bool {
        guard mediaServicesReset.needsRebuild, currentVideo != nil else { return false }
        playerLog.notice("[mediaReset] playback requested — rebuilding the player that died while inactive")
        retryLoad()
        return true
    }

    /// The dead player can do nothing until it is rebuilt: stop work that would act on it. A load in flight
    /// becomes an error with Try Again, since a paused player without an item offers no Play.
    private func deferRecoveryUntilPlaybackIsRequested() {
        // The voice player died too; the reload starts the translation again.
        if voiceOver.state != .idle { voiceOver.replacePlayerAfterMediaServicesReset() }
        guard currentVideo != nil, isLoading || player.currentItem == nil, parkedVideoId == nil else { return }
        captureMediaServicesResumePosition()
        cancelItemPreparationAfterMediaServicesReset()
        exhaustiveRetryTask?.cancel()
        exhaustiveRetryTask = nil
        isLoading = false
        error = MediaServicesResetError()
    }

    /// The position the user is at, by intent: an outstanding seek's target; else a recovery position
    /// whose restoring seek has not succeeded yet (the playhead may already show a small pre-seek time);
    /// else the playhead once it moved, else the position the load is about to restore. A successful
    /// seek, an explicit load or an ordinary retry drops the recovery position.
    private func captureMediaServicesResumePosition() {
        guard let video = currentVideo else {
            mediaServicesReset.resumePosition = nil
            return
        }
        if let target = pendingSeek.flatMap({ $0.item != nil && $0.item === player.currentItem ? $0.target : nil }) {
            mediaServicesReset.resumePosition = target.isFinite && target > 0 ? (video.id, target) : nil
            return
        }
        if mediaServicesReset.resumePosition?.videoID == video.id { return }
        let position = currentTime > 0 ? currentTime : (savedPositionToRestore ?? 0)
        mediaServicesReset.resumePosition = position.isFinite && position > 0 ? (video.id, position) : nil
    }

    /// Called when a seek lands on the current item: the restoring seek confirmed the recovery position,
    /// or the user's own seek superseded it. Either way the playhead is authoritative again.
    func confirmMediaServicesResumePosition() {
        mediaServicesReset.resumePosition = nil
    }

    /// The load and the item it is preparing (offline preparation awaits outside `loadTask`) would
    /// otherwise install their item into the rebuilt player behind the recovery's own decision.
    private func cancelItemPreparationAfterMediaServicesReset() {
        loadTask?.cancel()
        loadTask = nil
        itemObserverTask?.cancel()
        itemObserverTask = nil
    }

    static func hasMediaServicesResetFailure(_ player: AVPlayer) -> Bool {
        (player.status == .failed && isMediaServicesReset(player.error))
            || (player.currentItem?.status == .failed && isMediaServicesReset(player.currentItem?.error))
    }

    /// The reload's saved-position step resumes here instead of the stored watch state.
    /// Kept after it is handed over: the restoring seek can still be interrupted by another reset.
    func takeMediaServicesResumePosition(for video: Video) -> TimeInterval? {
        guard let pending = mediaServicesReset.resumePosition, pending.videoID == video.id else { return nil }
        return pending.position
    }

    private func rebuildPlayersAfterMediaServicesReset() {
        captureMediaServicesResumePosition()
        cancelItemPreparationAfterMediaServicesReset()
        exhaustiveRetryTask?.cancel()
        exhaustiveRetryTask = nil
        cancelStallRecovery()
        cancelBackgroundQualityUpgrade()
        cancelPendingAudioPlayback()
        shortsPreloader?.cancel()
        isPlaying = false
        player.pause()
        // Restores the video's own volume before the player is replaced.
        voiceOver.replacePlayerAfterMediaServicesReset()
        let oldPlayer = player
        installPlayer(mediaServicesReset.makePlayer())
        oldPlayer.replaceCurrentItem(with: nil)
        parkedVideoId = nil
        mediaServicesReset.needsRebuild = false
        mediaServicesReset.replacementAwaitingReady = player
        audioSession.markMediaServicesReset()
    }
}
