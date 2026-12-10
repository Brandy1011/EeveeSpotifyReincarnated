import Foundation

/// Qishui Music （汽水音乐） lyrics — the first-priority provider.
///
/// Search uses Qishui's official search API (`api.qishui.com`, no login);
/// lyrics come from the track page (`douyin.com/qishui/track/{id}`), whose
/// embedded `_ROUTER_DATA` JSON carries word-timed lyrics sentences, which
/// are converted to line-level LRC. No account, cookie or API key is needed.
///
/// NOTE: the search endpoint returns an empty body from overseas IPs
/// (most likely geo-blocked); it is expected to work from a China IP.
/// Every failure here falls back to QQ Music, then NetEase, so a blocked
/// Qishui only costs its timeouts, never the lyrics.
final class QishuiLyricsRepository: LyricsRepository {
    static let shared = QishuiLyricsRepository()

    private static let searchBase = "https://api.qishui.com/luna/search/track"
    private static let trackPageBase = "https://www.douyin.com/qishui/track/"

    private let qqFallback = QQMusicLyricsRepository.shared

    private let searchSession: URLSession
    private let pageSession: URLSession

    private init() {
        // Search: 5 s. A blocked or slow Qishui must fail fast to QQ Music.
        let searchConfig = URLSessionConfiguration.default
        searchConfig.httpAdditionalHeaders = [
            "User-Agent": "LunaPC/3.4.0(388267242)",
            "Content-Type": "application/json; charset=utf-8",
            "X-Luna-Background-Type": "foreground",
            "X-Luna-Is-Background-Req": "0",
            "X-Luna-Is-Local-User": "1",
        ]
        searchConfig.timeoutIntervalForRequest = 5
        searchConfig.timeoutIntervalForResource = 5
        searchConfig.allowsExpensiveNetworkAccess = true
        searchConfig.allowsConstrainedNetworkAccess = true
        searchConfig.waitsForConnectivity = false
        searchSession = URLSession(configuration: searchConfig)

        // Track page: 8 s.
        let pageConfig = URLSessionConfiguration.default
        pageConfig.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        ]
        pageConfig.timeoutIntervalForRequest = 8
        pageConfig.timeoutIntervalForResource = 8
        pageConfig.allowsExpensiveNetworkAccess = true
        pageConfig.allowsConstrainedNetworkAccess = true
        pageConfig.waitsForConnectivity = false
        pageSession = URLSession(configuration: pageConfig)
    }

    /// Synchronous fetch that honours the tweak's download gating, mirroring
    /// `MetingLyricsRepository.fetchData`.
    private func fetchData(from url: URL, session: URLSession) throws -> Data {
        let request = URLRequest(url: url)

        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        var error: Error?

        let task = session.dataTask(with: request) { responseData, _, err in
            error = err
            data = responseData
            semaphore.signal()
        }

        try LyricsDownloadHTTP.start(task)
        try LyricsDownloadHTTP.wait(semaphore, task: task, accepting: [404])

        if let error = error {
            throw error
        }

        guard let data else {
            throw LyricsError.decodingError
        }
        return data
    }

    // MARK: - Search

    /// One track from Qishui's search response.
    private struct QishuiTrack {
        var id: String
        var name: String
        /// Artist names joined with "、", like QQ's singer string.
        var artistNames: String
        var coverURL: String?
    }

    private func searchURL(keyword: String) -> URL? {
        var components = URLComponents(string: Self.searchBase)!
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let deviceId = UUID().uuidString
        components.queryItems = [
            URLQueryItem(name: "device_platform", value: "android"),
            URLQueryItem(name: "os", value: "android"),
            URLQueryItem(name: "ssmix", value: "a"),
            URLQueryItem(name: "cdid", value: deviceId),
            URLQueryItem(name: "channel", value: "xiaomi_8478_64"),
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "app_name", value: "luna"),
            URLQueryItem(name: "version_code", value: "100198030"),
            URLQueryItem(name: "version_name", value: "19.8.0"),
            URLQueryItem(name: "manifest_version_code", value: "100198030"),
            URLQueryItem(name: "update_version_code", value: "100198030"),
            URLQueryItem(name: "resolution", value: "1080*1920"),
            URLQueryItem(name: "dpi", value: "480"),
            URLQueryItem(name: "device_type", value: "ABR-AL80"),
            URLQueryItem(name: "device_brand", value: "HUAWEI"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "os_api", value: "35"),
            URLQueryItem(name: "os_version", value: "15"),
            URLQueryItem(name: "ac", value: "wifi"),
            URLQueryItem(name: "device_model", value: "ABR-AL80"),
            URLQueryItem(name: "tz_name", value: "Asia/Shanghai"),
            URLQueryItem(name: "tz_offset", value: "28800"),
            URLQueryItem(name: "package", value: "com.luna.music"),
            URLQueryItem(name: "iid", value: deviceId),
            URLQueryItem(name: "device_id", value: deviceId),
            URLQueryItem(name: "_rticket", value: String(nowMs)),
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "cursor", value: "0"),
            URLQueryItem(name: "count", value: "10"),
        ]
        return components.url
    }

    /// Search response: `result_groups[0].data[]`, each item holding
    /// `entity.track` with `id`, `name`, `artists[]` and `album`.
    /// Parsed leniently (JSONSerialization, not Decodable) because the exact
    /// shapes vary: ids may be strings or numbers, artists may be objects
    /// or plain strings.
    private func searchTracks(_ keyword: String) throws -> [QishuiTrack] {
        guard let url = searchURL(keyword: keyword) else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url, session: searchSession)
        guard !data.isEmpty else {
            // Empty body is the geo-blocked answer: Qishui is unreachable
            // from this network.
            writeDebugLog("[汽水音乐] Search for '\(keyword)' returned an empty body")
            throw LyricsError.decodingError
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[汽水音乐] Search decode error for '\(keyword)'. Body: \(body.prefix(300))")
            throw LyricsError.decodingError
        }

        let groups = (json["result_groups"] as? [[String: Any]])
            ?? (json["resultGroups"] as? [[String: Any]]) ?? []
        var tracks: [QishuiTrack] = []
        for group in groups {
            guard let items = group["data"] as? [[String: Any]] else { continue }
            for item in items {
                if let track = parseTrack(from: item) {
                    tracks.append(track)
                }
            }
        }
        return tracks
    }

    private func parseTrack(from item: [String: Any]) -> QishuiTrack? {
        let trackDict: [String: Any]?
        if let entity = item["entity"] as? [String: Any],
           let track = entity["track"] as? [String: Any] {
            trackDict = track
        } else {
            trackDict = item["track"] as? [String: Any]
        }
        guard let track = trackDict,
              let name = track["name"] as? String, !name.isEmpty else { return nil }

        let id: String
        if let stringId = track["id"] as? String {
            id = stringId
        } else if let numberId = track["id"] as? NSNumber {
            id = numberId.stringValue
        } else {
            return nil
        }

        var artistNames: [String] = []
        if let artists = track["artists"] as? [[String: Any]] {
            artistNames = artists.compactMap { $0["name"] as? String }
        } else if let artists = track["artists"] as? [String] {
            artistNames = artists
        } else if let artist = track["artist"] as? String {
            artistNames = [artist]
        }

        var cover: String?
        if let album = track["album"] as? [String: Any] {
            for key in ["cover", "pic", "picUrl", "coverUrl", "image", "cover_url"] {
                if let url = album[key] as? String, !url.isEmpty {
                    cover = url
                    break
                }
            }
        }

        return QishuiTrack(id: id, name: name, artistNames: artistNames.joined(separator: "、"), coverURL: cover)
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected, because it returns a wrong
    /// song's lyrics. Returns nil when nothing matches both, so the caller
    /// can try the next query form instead of returning a wrong song.
    private func bestMatch(
        tracks: [QishuiTrack],
        title: String,
        artist: String
    ) -> QishuiTrack? {
        let strippedArtist = artist.strippedTrackTitle
        // Normalize Traditional/Simplified so a Traditional query matches
        // Simplified results (and vice versa), e.g. 蘭亭序 vs 兰亭序.
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(strippedArtist)
        let normArtistFull = normalizedForMatch(artist)

        let matchingByTitle = tracks.filter {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let matchingByBoth = matchingByTitle.filter {
            normalizedForMatch($0.artistNames).containsInsensitive(normArtist)
                || normalizedForMatch($0.artistNames).containsInsensitive(normArtistFull)
        }

        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        return nil
    }

    // MARK: - Track page lyrics

    /// Finds the `_ROUTER_DATA` JSON object in the track page HTML by
    /// balanced braces, so the exact wrapper (script tag, assignment) does
    /// not matter. Tries the next occurrence when one does not parse, or
    /// when it parses but carries no loader data.
    private func extractRouterData(from html: String) -> [String: Any]? {
        var searchFrom = html.startIndex
        for _ in 0..<3 {
            guard let marker = html.range(of: "_ROUTER_DATA", range: searchFrom..<html.endIndex),
                  let open = html[marker.upperBound...].firstIndex(of: "{"),
                  let close = matchingBrace(from: open, in: html) else { return nil }
            let jsonString = String(html[open...close])
            if let data = jsonString.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["loaderData"] != nil {
                return json
            }
            searchFrom = html.index(after: close)
        }
        return nil
    }

    /// Index of the `}` closing the `{` at `open`, skipping braces inside
    /// JSON strings (with escape handling). Nil when unbalanced.
    private func matchingBrace(from open: String.Index, in text: String) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = open
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// `loaderData.track_page.audioWithLyricsOption.lyrics.sentences[]` —
    /// each sentence has `startMs` plus `words[]` with `text`.
    private func sentences(from routerData: [String: Any]) -> [[String: Any]]? {
        guard let loaderData = routerData["loaderData"] as? [String: Any] else { return nil }
        let trackPage = (loaderData["track_page"] as? [String: Any])
            ?? (loaderData["trackPage"] as? [String: Any])
        guard let trackPage else { return nil }
        let audio = (trackPage["audioWithLyricsOption"] as? [String: Any])
            ?? (trackPage["audio_with_lyrics_option"] as? [String: Any])
        guard let audio else { return nil }
        guard let lyrics = audio["lyrics"] as? [String: Any] else { return nil }
        return lyrics["sentences"] as? [[String: Any]]
    }

    /// Word-timed sentences to line-level LRC lines.
    private func lines(from sentences: [[String: Any]]) -> [LyricsLineDto] {
        var lines: [LyricsLineDto] = []
        for sentence in sentences {
            let startMs: Int
            if let ms = sentence["startMs"] as? NSNumber {
                startMs = ms.intValue
            } else if let ms = sentence["start_ms"] as? NSNumber {
                startMs = ms.intValue
            } else if let text = sentence["startMs"] as? String, let ms = Int(text) {
                startMs = ms
            } else {
                continue
            }

            var text = ""
            if let words = sentence["words"] as? [[String: Any]] {
                text = words.compactMap { $0["text"] as? String }.joined()
            } else if let sentenceText = sentence["text"] as? String {
                text = sentenceText
            }
            text = text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }

            lines.append(LyricsLineDto(content: text.lyricsNoteIfEmpty, offsetMs: startMs))
        }
        lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
        return lines
    }

    /// Timed lyrics lines for one Qishui track id, via its track page.
    private func lyricsLines(for trackId: String) throws -> [LyricsLineDto] {
        guard let url = URL(string: Self.trackPageBase + trackId) else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url, session: pageSession)
        guard let html = String(data: data, encoding: .utf8), !html.isEmpty else {
            throw LyricsError.decodingError
        }
        guard let routerData = extractRouterData(from: html),
              let sentences = sentences(from: routerData) else {
            writeDebugLog("[汽水音乐] No timed lyrics in track page for \(trackId)")
            throw LyricsError.noSuchSong
        }

        let lines = lines(from: sentences)
        guard !lines.isEmpty else { throw LyricsError.noSuchSong }
        return lines
    }

    // MARK: - LyricsRepository

    private func qishuiLyrics(_ query: LyricsSearchQuery) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            let tracks: [QishuiTrack]
            do {
                tracks = try searchTracks(keyword)
            } catch {
                // The search itself failed (blocked, timed out, bad answer) —
                // do not burn the other keyword forms on the same dead endpoint.
                throw error
            }

            guard let track = bestMatch(tracks: tracks, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            do {
                let lines = try lyricsLines(for: track.id)
                return LyricsDto(
                    lines: lines,
                    timeSynced: true,
                    romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                    providerCredit: "汽水音乐",
                    coverArtURL: track.coverURL
                )
            } catch let error as URLError {
                // Transport failure on the page — likely the same block as the search.
                throw error
            } catch {
                // Parse failure (no timed lyrics in this page) — try the next form.
                writeDebugLog("[汽水音乐] Track page for '\(track.name)' has no timed lyrics, trying next form")
                continue
            }
        }

        throw LyricsError.noSuchSong
    }

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            return try qishuiLyrics(query)
        } catch {
            // Any Qishui failure (blocked, empty, no match, no timed lyrics)
            // falls back to QQ Music, then NetEase — never a missing song by itself.
            writeDebugLog("[汽水音乐] Qishui failed for '\(query.title)' / '\(query.primaryArtist)' (\(error)), falling back to QQ音乐")
            return try qqFallback.getLyrics(query, options: options)
        }
    }
}
