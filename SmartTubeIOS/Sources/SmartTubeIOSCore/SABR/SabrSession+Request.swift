import Foundation

/// `VideoPlaybackAbrRequest` building (PLAN-0060), field numbers as in LibreTube's
/// `video_playback_abr_request.proto` and LuanRT/googlevideo.
extension SabrSession {
    /// The protobuf body of the next request: client state, initialized and buffered formats, the
    /// ustreamer config, the selected formats and the streamer context.
    func buildRequest(targetKey: FormatKey, playerTimeMs: Int) -> Data {
        // As in LuanRT/googlevideo's SabrStreamingAdapter: each request is about exactly one format.
        let targetIsAudio = selectedAudio.map { Self.key($0) == targetKey } ?? false
        let otherActive: SabrFormat? = targetIsAudio ? selectedVideo : selectedAudio
        var writer = SabrProtoWriter()
        writeClientState(&writer, playerTimeMs: playerTimeMs, targetIsAudio: targetIsAudio)
        // 2: initialization format ids: the other active format and the target once initialized.
        // Listing every format ever seen made the server refuse a second video format.
        let initialized = states.filter { $0.value.endSegmentNumber != nil || $0.value.initRaw != nil }
        let otherKey = otherActive.map { Self.key($0) }
        var initIds: [FormatKey] = []
        if let otherKey, initialized[otherKey] != nil { initIds.append(otherKey) }
        if initialized[targetKey] != nil { initIds.append(targetKey) }
        for key in initIds {
            guard let state = initialized[key] else { continue }
            writer.message(2) {
                Self.writeFormatId(&$0, itag: state.itag, lastModified: state.lastModified, xtags: state.xtags)
            }
        }
        // 3: the other active format is buffered "into oblivion", so media comes only for the target.
        if let otherKey, let state = initialized[otherKey] {
            writeFullyBuffered(&writer, state: state)
        }
        writer.int(4, playerTimeMs)
        writer.bytes(5, manifest.ustreamerConfig)
        // 16/17: selected audio and video format ids
        if let audio = selectedAudio {
            writer.message(16) {
                Self.writeFormatId(
                    &$0, itag: audio.itag, lastModified: UInt64(audio.lastModified) ?? 0, xtags: audio.xtags)
            }
        }
        if let video = selectedVideo {
            writer.message(17) {
                Self.writeFormatId(
                    &$0, itag: video.itag, lastModified: UInt64(video.lastModified) ?? 0, xtags: video.xtags)
            }
        }
        writeStreamerContext(&writer)
        return writer.data
    }

    /// 1: ClientAbrState.
    private func writeClientState(_ writer: inout SabrProtoWriter, playerTimeMs: Int, targetIsAudio: Bool) {
        let now = Date()
        func elapsedMs(since date: Date?) -> Int { date.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0 }
        let height = max(selectedVideo?.height ?? 0, 360)
        let width = max(selectedVideo?.width ?? 0, 640)
        let audioTrack = selectedAudio?.audioTrackId
        let sinceSeek = elapsedMs(since: lastSeekDate)
        let sinceRequest = elapsedMs(since: lastRequestDate)
        let audioOnly = targetIsAudio || selectedVideo == nil
        writer.message(1) { state in
            state.int(13, sinceSeek)  // time_since_last_manual_format_selection_ms
            state.int(16, height)  // last_manual_selected_resolution
            state.int(18, width)  // client_viewport_width
            state.int(19, height)  // client_viewport_height
            state.int(21, height)  // sticky_resolution
            state.bool(22, false)  // client_viewport_is_flexible
            state.int(28, playerTimeMs)  // player_time_ms
            state.int(29, sinceSeek)  // time_since_last_seek
            state.int(34, 1)  // visibility
            state.float(35, 1)  // playback_rate
            state.int(36, sinceRequest)  // elapsed_wall_time_ms
            state.int(39, sinceSeek)  // time_since_last_action_ms
            state.int(40, audioOnly ? 1 : 2)  // enabled_track_types_bitfield: 1 audio only, 2 video only
            if let audioTrack { state.string(69, audioTrack) }
        }
    }

    private func writeFullyBuffered(_ writer: inout SabrProtoWriter, state: FormatState) {
        let huge = (1 << 53) - 1
        writer.message(3) { range in
            range.message(1) {
                Self.writeFormatId(&$0, itag: state.itag, lastModified: state.lastModified, xtags: state.xtags)
            }
            range.int(2, 0)
            range.int(3, huge)
            range.int(4, 0)
            range.int(5, huge)
            range.message(6) { time in
                time.int(1, 0)
                time.int(2, huge)
                time.int(3, 1000)
            }
        }
    }

    /// 19: StreamerContext: client info, PO token, playback cookie and SABR contexts.
    private func writeStreamerContext(_ writer: inout SabrProtoWriter) {
        let client = manifest.client
        let token = poToken
        let cookie = playbackCookie
        let contexts = sabrContexts
        let toSend = sabrContextsToSend.sorted()
        writer.message(19) { context in
            context.message(1) { info in
                if let make = client.deviceMake { info.string(12, make) }
                if let model = client.deviceModel { info.string(13, model) }
                info.int(16, client.nameID)
                info.string(17, client.version)
                info.string(18, client.osName)
                info.string(19, client.osVersion)
            }
            if !token.isEmpty { context.bytes(2, token) }
            if let cookie { context.bytes(3, cookie) }
            for type in toSend {
                if let value = contexts[type] {
                    context.message(5) { entry in
                        entry.int(1, type)
                        entry.bytes(2, value)
                    }
                }
            }
            for type in toSend where contexts[type] == nil {
                context.int(6, type)
            }
        }
    }

    static func writeFormatId(_ writer: inout SabrProtoWriter, itag: Int, lastModified: UInt64, xtags: String?) {
        writer.int(1, itag)
        writer.varint(2, lastModified)
        if let xtags, !xtags.isEmpty { writer.string(3, xtags) }
    }
}
