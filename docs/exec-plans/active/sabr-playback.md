# Play SABR-only videos through a local HLS server

- ID: PLAN-0060
- Status: active
- Owner: maintainer
- Git boundary: `master` after `a92f346a`; the working tree also holds unrelated uncommitted
  `project.pbxproj` and `Localizable.xcstrings` changes that this plan does not touch.
- Scope: videos whose VISIONOS HLS media playlists answer 404 while every other client answers
  SABR-only formats ([OQ-0031](../../OPEN_QUESTIONS.md#oq-0031--visionos-hls-media-playlists-answer-404-for-single-videos)).
- Basis: the SABR client of [szymboro/Mobius](https://github.com/szymboro/Mobius) (GPL-3.0, a Swift
  port of LibreTube's `SabrClient.kt`), cross-checked with [LuanRT/googlevideo](https://github.com/LuanRT/googlevideo)
  (MIT). Ported, not vendored: our logger, our VISIONOS identity, `Sabr` prefixes on the helper types.
- Constraints: protocol, protobuf, UMP and the session actor live in `SmartTubeIOSCore` (Foundation
  only). The loopback HTTP server needs Network.framework, whose listener and connections deliver
  callbacks on a `DispatchQueue`: that queue is the server's only GCD use and holds its state.
  The SABR attempt is one call after the VISIONOS HLS retry in `exhaustiveRetry`, not a new branch
  inside the legacy cascade (ADR-0005); a probe `--uitesting-force-stream-method=sabr` runs it alone.

## Design

The VISIONOS `/player` answer gives `serverAbrStreamingUrl` and `videoPlaybackUstreamerConfig`;
`SabrSession` (actor) posts `VideoPlaybackAbrRequest` protobufs and reads UMP parts back, one request
at a time, caching segments the server sends ahead. `SabrHLSServer` serves `main.m3u8` (H.264 up to
1080p plus the default AAC track), per-format playlists with exact `sidx` durations, init segments and
media segments on 127.0.0.1, and AVPlayer plays it like any HLS stream. The BotGuard WKWebView runner
mints the streaming PO token; the `/player` request carries the visitorData the token is bound to,
otherwise YouTube asks for attestation about a minute in. BotGuard gets 8 s
(`PlaybackTuning.sabrPoTokenWait`) before streaming starts without a token.

## Steps

| Step | Result | Evidence | Status |
|---|---|---|---|
| 1 | Core: types, UMP/protobuf/MP4 wire format, session, VISIONOS manifest | `SabrWireFormatTests` (7 tests) | done |
| 2 | App: loopback HLS server, SABR attempt after VISIONOS HLS, `sabr` probe | iOS build; iPad: `QADxylSHun0` readyToPlay over SABR in 2.0 s | done |
| 3 | PO token bound to the request's visitorData; refreshed at most every 30 s | iPad: first run without it failed with "attestation required" at about 90 s | done |
| 4 | Long playback, seeking and quality switching on the iPad | NOT RUN: the log stream stopped 5 s into the second run | open |
| 5 | Audio tracks (dubbed/original), quality picker labels, tvOS check | not started | open |
| 6 | Player metadata (captions, tracking, end cards) from the same VISIONOS response; Yandex voice-over uploads the original audio written from its own SABR session | `SabrWireFormatTests` (8 tests); iOS/tvOS builds. NOT RUN on the iPad: a video Yandex has not translated yet | open |
