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
// One automatic attempt per failure: if the fresh player fails the same way before any item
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
            }
        }
    }

    /// `failedPlayer` nil: the system notification, which concerns whatever player is current.
    func handleMediaServicesReset(failedPlayer: AVPlayer?) {
        if let failedPlayer, failedPlayer !== player { return }
        let automatic = mediaServicesReset.unconfirmedRecoveries < MediaServicesResetRecovery.maxAutomaticRecoveries
        playerLog.error(
            "[mediaReset] media services were reset — video=\(self.currentVideo?.id ?? "nil") automatic=\(automatic)")
        rebuildPlayersAfterMediaServicesReset()
        guard currentVideo != nil else { return }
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
        guard Self.isMediaServicesReset(error) || player.status == .failed else { return }
        mediaServicesReset.unconfirmedRecoveries = 0
        rebuildPlayersAfterMediaServicesReset()
    }

    /// The reload's saved-position step resumes here instead of the stored watch state.
    func takeMediaServicesResumePosition(for video: Video) -> TimeInterval? {
        guard let pending = mediaServicesReset.resumePosition, pending.videoID == video.id else { return nil }
        mediaServicesReset.resumePosition = nil
        return pending.position
    }

    private func rebuildPlayersAfterMediaServicesReset() {
        if let video = currentVideo {
            let position = currentTime > 0 ? currentTime : (savedPositionToRestore ?? 0)
            if position.isFinite, position > 0 {
                mediaServicesReset.resumePosition = (video.id, position)
            }
        }
        loadTask?.cancel()
        exhaustiveRetryTask?.cancel()
        exhaustiveRetryTask = nil
        cancelStallRecovery()
        cancelBackgroundQualityUpgrade()
        cancelPendingAudioPlayback()
        isPlaying = false
        player.pause()
        // Restores the video's own volume before the player is replaced.
        voiceOver.replacePlayerAfterMediaServicesReset()
        let oldPlayer = player
        installPlayer(mediaServicesReset.makePlayer())
        oldPlayer.replaceCurrentItem(with: nil)
        parkedVideoId = nil
        audioSession.markMediaServicesReset()
    }
}
