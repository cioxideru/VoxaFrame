import Foundation
import SmartTubeIOSCore

// MARK: - Default audio language → original / dubbed track / Yandex voice-over

extension PlaybackViewModel {

    /// Runs once the audio tracks of the current item are known. AudioTrackManager has already
    /// selected an original or dubbed track in `preferredAudioLanguage` when one exists; if the
    /// video has none and Yandex VOT is enabled, it is voice-over translated into that language.
    /// The player's per-video toggle (`voiceOverOverride`) overrides both checks.
    func applyAudioLanguagePolicy() {
        if currentVideo?.isDownloaded == true {
            applyOfflineTranslation()
            return
        }
        let forced = voiceOverOverride == true
        guard voiceOverOverride ?? settings.yandexVOTEnabled, let video = currentVideo, let info = playerInfo,
            let target = voiceOverTargetLanguage
        else { return }

        let tracks = audioManager.availableAudioTracks
        // Original language: the creator's track, else the auto-generated captions' language.
        // Unlabelled HLS renditions use the same original-language evidence as offline downloads.
        let original =
            tracks.first(where: { $0.isOriginal && $0.hasKnownLanguage })?.languageCode
            ?? info.originalAudioLanguageCandidates.first
        let source = original.map(Self.baseLanguage)
        if forced {
            // Yandex translates the original, so play it (ducked) instead of a dub.
            if let originalTrack = tracks.first(where: \.isOriginal), selectedAudioTrack?.id != originalTrack.id {
                selectAudioTrack(originalTrack)
            }
        } else {
            if tracks.contains(where: { Self.baseLanguage($0.languageCode) == target }) { return }
            if source == target { return }
        }

        let videoDuration = duration > 0 ? duration : (info.video.duration ?? 0)
        guard videoDuration <= YandexVOTClient.maximumDuration else { return }
        let audioFormat = info.formats
            .filter { $0.mimeType.hasPrefix("audio/") && $0.url != nil }
            .min { ($0.bitrate ?? .max) < ($1.bitrate ?? .max) }
        let audioURL = audioFormat?.url
        let livelyToken = settings.yandexVOTLivelyVoice && target == "ru" ? TokenManager.yandexVOTToken() : nil

        voiceOver.keepsOriginalAudio = settings.yandexVOTKeepOriginalAudio
        voiceOver.start(
            .init(
                videoId: video.id,
                duration: videoDuration,
                sourceLanguage: source.flatMap { YandexVOTClient.sourceLanguages.contains($0) ? $0 : nil } ?? "auto",
                targetLanguage: target,
                livelyVoiceToken: livelyToken,
                originalAudioURL: audioURL,
                originalAudioHLSURL: info.hlsURL,
                originalAudioUserAgent: info.isFromVisionOSClient
                    ? InnerTubeClients.VisionOS.userAgent : InnerTubeClients.iOS.userAgent,
                // SABR playback has no audio URL: the audio comes from the SABR stream itself.
                originalAudioWriter: audioURL == nil && info.hlsURL == nil
                    ? SabrPlaybackHost.shared.originalAudioWriter(videoId: video.id) : nil
            ),
            mainPlayer: player,
            setVideoPlaying: { [weak self] playing in self?.setPlayingForVoiceOver(playing) }
        )
    }

    /// Keep the saved track's controls reachable even when the online default is unsupported.
    var voiceOverTargetLanguage: String? {
        let preferred = settings.preferredAudioLanguage.map(Self.baseLanguage)
            .flatMap { YandexVOTClient.targetLanguages.contains($0) ? $0 : nil }
        return preferred ?? currentVideo?.localTranslationLanguage
    }

    var hasAudioOptions: Bool {
        currentVideo?.isDownloaded == true || availableAudioTracks.count > 1 || voiceOverTargetLanguage != nil
    }

    /// Holds or resumes the video while Yandex prepares the translation, keeping `isPlaying` in
    /// sync so the rate observer doesn't treat the hold as a stall.
    func setPlayingForVoiceOver(_ playing: Bool) {
        if playing, !canResumeInAudioSession { return }
        if !playing { cancelPendingAudioPlayback() }
        if !playing { cancelBackgroundQualityUpgrade() }
        isPlaying = playing
        if !playing { cancelStallRecovery() }
        if playing { player.rate = Float(settings.playbackSpeed) } else { player.pause() }
        updateNowPlayingPlayback()
    }

    /// Whether this video is being translated (or waiting for Yandex) right now.
    var isVoiceOverActive: Bool {
        guard voiceOver.videoId == currentVideo?.id else { return false }
        switch voiceOver.state {
        case .waiting, .playing: return true
        case .idle, .failed: return false
        }
    }

    /// The player's "Translate This Video" toggle.
    func setVoiceOverForCurrentVideo(_ enabled: Bool) {
        voiceOverOverride = enabled
        restartVoiceOver()
    }

    /// Applies the player's translation toggles to the current video right away.
    func restartVoiceOver() {
        offlineTranslationTask?.cancel()
        offlineTranslationTask = nil
        voiceOver.cancelAndResume()
        applyAudioLanguagePolicy()
    }

    /// Offline starts honour the library's explicit selection, never the online auto-translation setting.
    func applyOfflineTranslation() {
        guard let video = currentVideo, video.isDownloaded, !isLoading, voiceOverOverride != false,
            !isVoiceOverActive, offlineTranslationTask == nil
        else { return }
        // Resume/ready callbacks must leave a failure visible until an explicit retry clears it.
        if voiceOver.videoId == video.id, case .failed = voiceOver.state { return }
        voiceOver.keepsOriginalAudio = settings.yandexVOTKeepOriginalAudio
        if voiceOverOverride == nil {
            if let url = video.localTranslationFileURL { attachSavedTranslation(url, video: video) }
            return
        }
        guard let target = voiceOverTargetLanguage else { return }
        offlineTranslationTask = Task { [weak self, offlineTranslations] in
            defer { if !Task.isCancelled { self?.offlineTranslationTask = nil } }
            do {
                let saved = try await offlineTranslations.savedTranslation(videoID: video.id, language: target)
                guard let self, !Task.isCancelled,
                    currentVideo?.hasSamePlaybackSource(as: video) == true
                else { return }
                if let saved {
                    attachSavedTranslation(saved, video: video)
                    return
                }
                let sourceLanguage = try await offlineTranslations.originalAudioLanguage(videoID: video.id)
                guard !Task.isCancelled, currentVideo?.hasSamePlaybackSource(as: video) == true else { return }
                let seconds = duration > 0 ? duration : (video.duration ?? 0)
                guard seconds > 0, seconds <= YandexVOTClient.maximumDuration else {
                    voiceOver.reportUnavailable(
                        videoID: video.id,
                        message: String(
                            localized: "Translation is unavailable for this video duration.", bundle: .module))
                    return
                }
                voiceOver.start(
                    .init(
                        videoId: video.id, duration: seconds, sourceLanguage: sourceLanguage, targetLanguage: target,
                        livelyVoiceToken: settings.yandexVOTLivelyVoice && target == "ru"
                            ? TokenManager.yandexVOTToken() : nil,
                        originalAudioURL: nil, originalAudioHLSURL: nil,
                        originalAudioUserAgent: InnerTubeClients.VisionOS.userAgent, isOfflineVideo: true),
                    mainPlayer: player,
                    setVideoPlaying: { [weak self] playing in self?.setPlayingForVoiceOver(playing) })
            } catch {
                guard let self, !Task.isCancelled,
                    currentVideo?.hasSamePlaybackSource(as: video) == true
                else { return }
                voiceOver.reportUnavailable(
                    videoID: video.id,
                    message: String(
                        localized: "The saved translation is unavailable. Download it again in Offline videos.",
                        bundle: .module))
            }
        }
    }

    private func attachSavedTranslation(_ url: URL, video: Video) {
        voiceOver.startLocal(
            url: url, videoID: video.id, mainPlayer: player,
            setVideoPlaying: { [weak self] playing in self?.setPlayingForVoiceOver(playing) })
    }

    private static func baseLanguage(_ code: String) -> String {
        String(code.lowercased().prefix { $0 != "-" && $0 != "_" })
    }
}

extension PlayerInfo {
    /// Stream URLs from the VISIONOS client carry `c=VISIONOS`; they need its UA and HLS policy.
    var isFromVisionOSClient: Bool {
        formats.contains { $0.url?.query?.contains("c=VISIONOS") == true }
    }
}
