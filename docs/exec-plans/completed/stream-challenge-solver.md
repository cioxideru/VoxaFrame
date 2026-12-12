# Solve `sig` and `n` challenges for the TV client

- ID: PLAN-0059
- Status: completed
- Resolution: cancelled 2026-12-12. The solver was built and worked on the iPad (player
  `b6fad11a` prepared in 1.7 s), but no client returns ciphered URLs for the affected video: TV,
  WEB Safari, MWEB, iOS and Android all answered SABR-only formats (no `url`, no `signatureCipher`).
  The code was removed; only a log of URL kinds per answer remains. Follow-up in
  [OQ-0031](../../OPEN_QUESTIONS.md#oq-0031--visionos-hls-media-playlists-answer-404-for-single-videos).
- Owner: maintainer
- Git boundary: `master` after `5be11658`; the working tree also holds unrelated uncommitted
  `project.pbxproj` and `Localizable.xcstrings` changes that this plan does not touch.
- Scope: videos whose VISIONOS HLS media playlists answer 404 ([OQ-0031](../../OPEN_QUESTIONS.md#oq-0031--visionos-hls-media-playlists-answer-404-for-single-videos)).
  Every other client then answers with ciphered stream URLs only, so nothing plays.
- Constraints: `SmartTubeIOSCore` stays Foundation-only — it gets the contract and the pure URL
  logic; JavaScriptCore lives in `SmartTubeIOS` ([ADR-0016](../../adr/0016-core-platform-adapters.md)).
  No new branch in the legacy fallback cascade (ADR-0005): the TV client's answer simply carries
  playable adaptive URLs, which the existing adaptive-composition step already tries.
- Basis: no fork of upstream solves this (63 forks active since 2026-09 checked by commit message,
  2026-12-12). [kasvith/ytms](https://github.com/kasvith/ytms) (MIT) runs yt-dlp's EJS solver
  ([yt-dlp/ejs](https://github.com/yt-dlp/ejs), Unlicense; bundles meriyah ISC and astring MIT) in
  JavaScriptCore against `tv-player-ias.js`; the approach and the vendored release assets come from
  there. yt-dlp's research notes say the TV client needs no PO token for its stream URLs; WEB-family
  URLs without a PO token are cut off after about 1 MiB, so they are out of scope.

## Steps

| Step | Result | Evidence | Status |
|---|---|---|---|
| 1 | Diagnostic: count ciphered formats per client | dropped: `solvingChallenges` logs what it solves | done |
| 2 | Core: `StreamChallengeSolver` contract, `ChallengedStreamURL` (parse `signatureCipher`, apply answers), process-wide registration | `StreamChallengeTests` passed | done |
| 3 | TVAuth `/player`: send the solver's STS, solve every ciphered format before parsing; solved TVHTML5 URLs are not treated as SABR | `StreamChallengeTests`, `SABRDetectionTests` passed | done |
| 4 | App: `EJSChallengeSolver` (JavaScriptCore, vendored EJS 0.9.0, preprocessed player cached per version), registered at launch; the WKWebView n-solver moved to the same EJS 0.9.0 | `./h check`, SwiftLint, iPad and tvOS builds passed | done |
| 5 | Device: `QADxylSHun0` plays on the iPad | iPad log: TV answered `ciphered=0 withoutURL=38 of 39`; every other client `sabrOnly` | failed |

## Acceptance

`QADxylSHun0` (or the next OQ-0031 video) plays on the iPad within 15 s of the tap; normal videos keep
their VISIONOS HLS path and start time. `scripts/ci.sh`, SwiftLint and iOS/tvOS builds pass.
