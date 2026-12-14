@preconcurrency import AVFoundation
import SmartTubeIOSCore
import os

private let playerLog = ViewModelLogger(category: "Player")

/// Keeps the local SABR HLS server of the video being played alive; a new one replaces and stops it.
@MainActor
final class SabrPlaybackHost {
    static let shared = SabrPlaybackHost()

    private(set) var server: SabrHLSServer?
    private var poTokenRefresher: (@Sendable () async throws -> String)?

    func replace(with server: SabrHLSServer?, poTokenRefresher: (@Sendable () async throws -> String)? = nil) {
        self.server?.stop()
        self.server = server
        self.poTokenRefresher = poTokenRefresher
    }

    /// Writes the original audio of `videoId` while it plays over SABR, for a Yandex voice-over upload.
    /// A session of its own fetches it, so playback keeps its request queue and segment cache.
    func originalAudioWriter(videoId: String) -> VoiceOverTranslationController.OriginalAudioWriter? {
        guard let server, server.manifest.videoId == videoId else { return nil }
        let manifest = server.manifest
        let format = server.audioFormat
        let refresher = poTokenRefresher
        return .init { file in
            let session = SabrSession(manifest: manifest, poTokenRefresher: refresher)
            try await session.writeTrack(of: format, to: file)
        }
    }
}

// MARK: - SABR playback (PLAN-0060)

extension PlaybackViewModel {
    /// Plays `video` over SABR, YouTube's own streaming protocol, through a local HLS server: the
    /// VISIONOS player response's `serverAbrStreamingUrl` streamed with a BotGuard PO token when one
    /// can be minted. Used when the VISIONOS HLS playlists are refused (OQ-0031).
    func trySabrPlayback(video: Video) async -> Bool {
        guard !Task.isCancelled, currentVideo?.id == video.id else { return false }
        let started = ContinuousClock.now
        // The player request must carry the visitorData the token is bound to, or YouTube refuses
        // the token about a minute into playback (attestation required).
        let binding = await Self.initialSabrPoToken()
        let poToken = binding?.token ?? ""
        let visitorData = binding?.visitorData
        do {
            let playback = try await api.fetchSabrPlaybackVisionOS(
                videoId: video.id, visitorData: visitorData, poToken: poToken)
            let manifest = playback.manifest
            let session = SabrSession(manifest: manifest, poTokenRefresher: Self.sabrPoTokenRefresher)
            let server = try SabrHLSServer(manifest: manifest, session: session)
            let url = try await server.start()
            guard !Task.isCancelled, currentVideo?.id == video.id else {
                server.stop()
                return false
            }
            SabrPlaybackHost.shared.replace(with: server, poTokenRefresher: Self.sabrPoTokenRefresher)
            playerLog.notice(
                "[SABR] manifest formats=\(manifest.formats.count) pot=\(!poToken.isEmpty) variants=\(server.videoFormats.count) in \(ContinuousClock.now - started)"
            )
            playerLog.notice(
                "[SABR] captions=\(playback.info.captionTracks.count) tracking=\(playback.info.trackingURLs != nil)")
            if await attemptURL(url, for: video, info: playback.info, label: "SABR") {
                playerLog.notice("[SABR] ✅ playback started in \(ContinuousClock.now - started)")
                return true
            }
            SabrPlaybackHost.shared.replace(with: nil)
        } catch {
            playerLog.notice("[SABR] failed: \(ViewModelLogger.errorSummary(error))")
        }
        return false
    }

    #if canImport(WebKit)
    /// A streaming PO token and the visitorData it is bound to, once BotGuard is ready within
    /// `PlaybackTuning.sabrPoTokenWait`; nil streams without a token.
    private static func initialSabrPoToken() async -> (token: String, visitorData: String)? {
        let runner = BotGuardWebViewRunner.shared
        await prepareBotGuard(within: PlaybackTuning.sabrPoTokenWait)
        guard runner.isReady, !runner.webVisitorData.isEmpty,
            let token = await runner.mintToken(identifier: runner.webVisitorData)
        else { return nil }
        return (token, runner.webVisitorData)
    }

    /// Mints a fresh streaming PO token for the WEB session the BotGuard runner solved its challenge in.
    private static func mintSabrPoToken() async -> String? {
        let runner = BotGuardWebViewRunner.shared
        if !runner.isReady { await runner.prepare() }
        return await runner.mintToken(identifier: runner.webVisitorData)
    }

    private static func prepareBotGuard(within limit: Duration) async {
        guard !BotGuardWebViewRunner.shared.isReady else { return }
        // The shared preparation keeps running past the limit; later refreshes reuse it.
        let (signal, continuation) = AsyncStream<Void>.makeStream()
        Task { @MainActor in
            await BotGuardWebViewRunner.shared.prepare()
            continuation.yield()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            continuation.yield()
        }
        for await _ in signal { break }
        timer.cancel()
        continuation.finish()
    }

    private static let sabrPoTokenRefresher: (@Sendable () async throws -> String)? = {
        guard let token = await mintSabrPoToken() else { throw SabrStreamError.attestationRequired }
        return token
    }
    #else
    // No WebKit, no BotGuard: SABR streams without a PO token (about a minute of playback, OQ-0031).
    // swiftlint:disable:next async_without_await
    private static func initialSabrPoToken() async -> (token: String, visitorData: String)? { nil }

    private static let sabrPoTokenRefresher: (@Sendable () async throws -> String)? = nil
    #endif
}
