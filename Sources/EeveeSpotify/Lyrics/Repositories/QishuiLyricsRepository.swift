import Foundation

/// Qishui Music （汽水音乐） lyrics — the first-priority provider.
///
/// Search uses Qishui's official search APIs (PC web search first, Android
/// search as fallback); lyrics come from the `seo_track` endpoint, which
/// returns full track info plus REAL word-timed lyrics with no login, no
/// cookie and no signature. The old track-page `_ROUTER_DATA` scrape is
/// dead (client-side rendered, empty loader data) and is removed.
///
/// NOTE: search returns an empty body from overseas IPs (most likely
/// geo-blocked); it is expected to work from a China IP. On-device logs
/// (2026-12-12) showed every endpoint answering status=200 bytes=0 in
/// ~0.5 s — a silent rejection, not a timeout — and retrying it burned
/// the whole 12 s automatic-chain budget. Playback therefore treats
/// PC+Android both-empty as "Qishui unavailable": fast-abort to the next
/// provider and circuit-break Qishui for 10 minutes. Every failure here
/// falls back to QQ Music, then NetEase, then Kugou.
final class QishuiLyricsRepository: LyricsRepository {
    static let shared = QishuiLyricsRepository()

    private static let pcSearchBase = "https://api.qishui.com/luna/pc/search/track"
    private static let androidSearchBase = "https://api.qishui.com/luna/search/track"
    private static let seoTrackBase = "https://beta-luna.douyin.com/luna/h5/seo_track"

    private static let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    private static let androidUA = "com.luna.music/100198030 (Linux; U; Android 15; zh_CN_#Hans; ABR-AL80; Build/V417IR;tt-ok/3.12.13.19)"

    private let qqFallback = QQMusicLyricsRepository.shared

    /// Playback budget for the whole Qishui stage (search + seo_track).
    /// The automatic chain's caller stops waiting at 12 s, so Qishui gets
    /// 4 s and QQ/NetEase/Kugou keep the rest. Downloads and manual
    /// matching are not budget-capped (no 12 s caller there).
    private static let playbackBudget: TimeInterval = 4.0

    /// How long Qishui is skipped after PC+Android both answer empty.
    private static let emptyBodyCircuitDuration: TimeInterval = 600

    /// Aborts the Qishui stage immediately (no more keyword forms) and
    /// falls through to QQ/NetEase/Kugou.
    private enum QishuiChainAbort: Error, CustomStringConvertible {
        case emptyBodyCircuit
        case budgetExceeded
        var description: String {
            switch self {
            case .emptyBodyCircuit: return "Qishui empty-body circuit (PC+Android both bytes=0)"
            case .budgetExceeded: return "Qishui playback budget exceeded"
            }
        }
    }

    private let circuitLock = NSLock()
    private var emptyBodyBlockedUntil: Date?

    /// Seconds left on the empty-body circuit, or nil when Qishui may run.
    private func emptyBodyCircuitRemaining() -> Int? {
        circuitLock.lock()
        defer { circuitLock.unlock() }
        guard let until = emptyBodyBlockedUntil else { return nil }
        let remaining = until.timeIntervalSinceNow
        if remaining <= 0 {
            emptyBodyBlockedUntil = nil
            return nil
        }
        return Int(remaining.rounded(.up))
    }

    private func tripEmptyBodyCircuit() {
        circuitLock.lock()
        emptyBodyBlockedUntil = Date().addingTimeInterval(Self.emptyBodyCircuitDuration)
        circuitLock.unlock()
        writeDebugLog("[汽水音乐] empty-body circuit tripped (PC+Android both bytes=0); skipping Qishui for \(Int(Self.emptyBodyCircuitDuration))s")
    }

    /// A well-formed search answer proves the server is talking again.
    private func clearEmptyBodyCircuit() {
        circuitLock.lock()
        emptyBodyBlockedUntil = nil
        circuitLock.unlock()
    }

    private let searchSession: URLSession
    private let seoSession: URLSession

    private init() {
        // Search: 10 s per attempt. 5 s proved too tight on weak networks
        // (search timed out and the whole Qishui chain was skipped); the
        // retry budget in searchTracks caps the total cost instead.
        let searchConfig = URLSessionConfiguration.default
        searchConfig.httpAdditionalHeaders = [
            "User-Agent": Self.browserUA,
            "Accept": "application/json",
        ]
        searchConfig.timeoutIntervalForRequest = 10
        searchConfig.timeoutIntervalForResource = 10
        searchConfig.allowsExpensiveNetworkAccess = true
        searchConfig.allowsConstrainedNetworkAccess = true
        searchConfig.waitsForConnectivity = false
        searchSession = URLSession(configuration: searchConfig)

        // seo_track: 8 s.
        let seoConfig = URLSessionConfiguration.default
        seoConfig.httpAdditionalHeaders = [
            "User-Agent": Self.browserUA,
            "Accept": "application/json",
        ]
        seoConfig.timeoutIntervalForRequest = 8
        seoConfig.timeoutIntervalForResource = 8
        seoConfig.allowsExpensiveNetworkAccess = true
        seoConfig.allowsConstrainedNetworkAccess = true
        seoConfig.waitsForConnectivity = false
        seoSession = URLSession(configuration: seoConfig)
    }

    /// Synchronous fetch that honours the tweak's download gating, mirroring
    /// `MetingLyricsRepository.fetchData`. Also returns the HTTP status code
    /// (when there is one) so search attempts can log it.
    private func fetchData(from url: URL, session: URLSession, headers: [String: String]? = nil, timeout: TimeInterval? = nil) throws -> (data: Data, statusCode: Int?) {
        var request = URLRequest(url: url)
        if let timeout {
            request.timeoutInterval = timeout
        }
        if let headers = headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        var statusCode: Int?
        var error: Error?

        let task = session.dataTask(with: request) { responseData, response, err in
            error = err
            data = responseData
            statusCode = (response as? HTTPURLResponse)?.statusCode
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
        return (data, statusCode)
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

    /// PC web search (no signature needed). Params match the public
    /// music-lib implementation exactly.
    private func pcSearchURL(keyword: String) -> URL? {
        var components = URLComponents(string: Self.pcSearchBase)!
        components.queryItems = [
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "cursor", value: "0"),
            URLQueryItem(name: "count", value: "10"),
            URLQueryItem(name: "search_id", value: UUID().uuidString),
            URLQueryItem(name: "search_method", value: "input"),
            URLQueryItem(name: "debug_params", value: ""),
            URLQueryItem(name: "from_search_id", value: ""),
            URLQueryItem(name: "search_scene", value: ""),
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "device_platform", value: "web"),
            URLQueryItem(name: "channel", value: "pc_web"),
        ]
        return components.url
    }

    /// One set of Android device identifiers for the search fallback.
    private struct AndroidIDs {
        var cdid: String
        var iid: String
        var deviceId: String
    }

    /// Device ID pool for the Android search, rotated across retries so a
    /// single risk-controlled ID does not kill the whole fallback. The
    /// first entry is the fixed ID set from the public music-lib
    /// implementation (the one known to return results); the other two are
    /// constructed in the same format and are NOT verified against the
    /// server — they only get used when the earlier IDs already failed.
    /// (Random UUID device IDs return an empty body — the server wants
    /// stable, plausible device identifiers.)
    private static let androidIDPool: [AndroidIDs] = [
        AndroidIDs(cdid: "46556f98-1720-4248-83da-62b74b60b46a",
                   iid: "2204957404569386", deviceId: "2204957404565290"),
        AndroidIDs(cdid: "7c2a91d4-5b3e-4f08-9a61-2d84c6e05b37",
                   iid: "2204957404571042", deviceId: "2204957404568147"),
        AndroidIDs(cdid: "b9183f6a-84d2-47c5-ae90-51f3d729c8e4",
                   iid: "2204957404572871", deviceId: "2204957404570193"),
    ]

    /// Android search with fixed numeric device IDs (see androidIDPool).
    private func androidSearchURL(keyword: String, ids: AndroidIDs) -> URL? {
        var components = URLComponents(string: Self.androidSearchBase)!
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        components.queryItems = [
            URLQueryItem(name: "device_platform", value: "android"),
            URLQueryItem(name: "os", value: "android"),
            URLQueryItem(name: "ssmix", value: "a"),
            URLQueryItem(name: "cdid", value: ids.cdid),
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
            URLQueryItem(name: "iid", value: ids.iid),
            URLQueryItem(name: "device_id", value: ids.deviceId),
            URLQueryItem(name: "_rticket", value: String(nowMs)),
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "cursor", value: "0"),
            URLQueryItem(name: "count", value: "10"),
        ]
        return components.url
    }

    /// Parses a search response body into tracks. Returns an empty list
    /// (not an error) when the body is empty, so the caller can try the
    /// next search form.
    private func tracks(from data: Data) -> [QishuiTrack] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        // An error payload (e.g. status_code 1000091) carries no results.
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            return []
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

    /// Outcome of one search request.
    private enum SearchOutcome {
        /// Tracks found.
        case tracks([QishuiTrack])
        /// Transport error, timeout or error payload — worth one more
        /// attempt (next retry / endpoint / device ID).
        case retryable
        /// Empty body (status=200 bytes=0): the silent-rejection
        /// signature. Retrying the same endpoint never helped on device;
        /// PC empty + Android empty aborts the Qishui stage outright.
        case emptyBody
        /// The playback budget for the Qishui stage ran out.
        case budgetExceeded
        /// Well-formed answer with no tracks — retrying will not help.
        case exhausted
        /// The download was cancelled; stop the whole chain.
        case cancelled
    }

    /// True when a search body is an error payload (status_code != 0) or
    /// not JSON at all, as opposed to a well-formed empty result.
    private static func isErrorBody(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            return true
        }
        return false
    }

    /// One search request, fully logged (endpoint, keyword form, status,
    /// bytes, elapsed) so a user debug log shows exactly where search died.
    private func searchAttempt(
        label: String, form: String, keyword: String,
        url: URL, headers: [String: String]? = nil, deadline: Date? = nil
    ) -> SearchOutcome {
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before \(label) form=\(form) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
            return .budgetExceeded
        }
        let started = Date()
        func elapsedMs() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        do {
            let timeout = deadline.map { min(10, max(0.1, $0.timeIntervalSinceNow)) }
            let (data, statusCode) = try fetchData(from: url, session: searchSession, headers: headers, timeout: timeout)
            let found = tracks(from: data)
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' status=\(statusCode.map(String.init) ?? "-") bytes=\(data.count) tracks=\(found.count) elapsed=\(elapsedMs())ms")
            if !found.isEmpty {
                clearEmptyBodyCircuit()
                return .tracks(found)
            }
            // Empty body is the silent-rejection signature (see header).
            if data.isEmpty { return .emptyBody }
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' no tracks. Body: \(String(data: data, encoding: .utf8)?.prefix(200) ?? "<non-utf8>")")
            // An error payload (status_code != 0, e.g. a risk-controlled
            // device ID) or an unparseable body may succeed on the next
            // endpoint / ID; a well-formed empty result will not.
            if Self.isErrorBody(data) { return .retryable }
            clearEmptyBodyCircuit()
            return .exhausted
        } catch {
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' failed elapsed=\(elapsedMs())ms error=\(error)")
            if (error as? URLError)?.code == .cancelled { return .cancelled }
            return .retryable
        }
    }

    /// Search response: `result_groups[0].data[]`, each item holding
    /// `entity.track` with `id`, `name`, `artists[]` and `album`.
    /// Parsed leniently (JSONSerialization, not Decodable) because the exact
    /// shapes vary: ids may be strings or numbers, artists may be objects
    /// or plain strings.
    ///
    /// Endpoint order per keyword form: PC -> PC retry -> Android (one
    /// attempt per ID in androidIDPool, rotated). Retries (0.5 s apart)
    /// happen on transport error / timeout / error payload; a well-formed
    /// answer with no tracks moves straight to the next endpoint.
    ///
    /// Playback fast-abort: an empty body is a silent rejection, so in
    /// playback (`playbackPolicy`) a PC empty body skips the PC retry and
    /// goes straight to Android, and PC empty + Android empty trips the
    /// 10-minute circuit and throws `QishuiChainAbort` — no remaining
    /// keyword forms are tried. Network errors/timeouts keep the retry
    /// behaviour above, bounded by `deadline` (the 4 s Qishui stage
    /// budget). Downloads/manual search pass no deadline and no playback
    /// policy, keeping the old 2 PC + 3 Android = 5 requests per form.
    /// Returns an empty list when every endpoint failed without aborting;
    /// cancellation and chain aborts throw.
    private func searchTracks(
        _ keyword: String, form: String,
        deadline: Date? = nil, playbackPolicy: Bool = false
    ) throws -> [QishuiTrack] {
        var pcEmptyBody = false
        if let url = pcSearchURL(keyword: keyword) {
            pcAttempts: for attempt in 1...2 {
                switch searchAttempt(label: "PC#\(attempt)", form: form, keyword: keyword, url: url, deadline: deadline) {
                case .tracks(let found):
                    return found
                case .emptyBody:
                    pcEmptyBody = true
                    // Silent rejection: a PC retry answers empty too.
                    if playbackPolicy { break pcAttempts }
                    if attempt == 1 { Thread.sleep(forTimeInterval: 0.5) }
                case .retryable:
                    if attempt == 1, deadline.map({ $0.timeIntervalSinceNow > 0.5 }) ?? true {
                        Thread.sleep(forTimeInterval: 0.5)
                    }
                case .exhausted:
                    break pcAttempts
                case .budgetExceeded:
                    throw QishuiChainAbort.budgetExceeded
                case .cancelled:
                    throw URLError(.cancelled)
                }
            }
        }
        for (index, ids) in Self.androidIDPool.enumerated() {
            guard let url = androidSearchURL(keyword: keyword, ids: ids) else { continue }
            switch searchAttempt(label: "Android#\(index + 1)", form: form, keyword: keyword, url: url, headers: [
                "User-Agent": Self.androidUA,
                "Content-Type": "application/json; charset=UTF-8",
            ], deadline: deadline) {
            case .tracks(let found):
                return found
            case .emptyBody:
                if playbackPolicy && pcEmptyBody {
                    writeDebugLog("[汽水音乐] fast-abort form=\(form) keyword='\(keyword)': PC+Android both empty body, skipping remaining Qishui attempts")
                    tripEmptyBodyCircuit()
                    throw QishuiChainAbort.emptyBodyCircuit
                }
                if index < Self.androidIDPool.count - 1 {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            case .retryable:
                if index < Self.androidIDPool.count - 1,
                   deadline.map({ $0.timeIntervalSinceNow > 0.5 }) ?? true {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            case .exhausted:
                writeDebugLog("[汽水音乐] Search form=\(form) keyword='\(keyword)' exhausted all endpoints")
                return []
            case .budgetExceeded:
                throw QishuiChainAbort.budgetExceeded
            case .cancelled:
                throw URLError(.cancelled)
            }
        }
        writeDebugLog("[汽水音乐] Search form=\(form) keyword='\(keyword)' exhausted all endpoints")
        return []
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
    /// song's lyrics. The title and artist are sometimes swapped in
    /// metadata/results, so the swapped case (result name matches the
    /// query artist AND result artist matches the query title) is also
    /// accepted. Returns nil when nothing matches, so the caller can try
    /// the next query form instead of returning a wrong song.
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

        let titleMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let artistMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.artistNames).containsInsensitive(normArtist)
                || normalizedForMatch($0.artistNames).containsInsensitive(normArtistFull)
        }
        // Swapped: the result's name is the artist and its artist is the title.
        let swappedMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.name).containsInsensitive(normArtist)
                || normArtist.containsInsensitive(normalizedForMatch($0.name))
        }
        let swappedArtistMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.artistNames).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.artistNames))
        }

        let matchingByTitle = tracks.filter(titleMatches)
        let matchingByBoth = matchingByTitle.filter(artistMatches)
        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        let matchingSwapped = matchingByTitle.filter { swappedMatches($0) && swappedArtistMatches($0) }
        if !matchingSwapped.isEmpty { return matchingSwapped.first }
        return nil
    }

    // MARK: - seo_track lyrics (real word timing)

    /// One word from a seo_track lyric line, with real timing.
    private struct SeoWord {
        var text: String
        var startMs: Int
        var endMs: Int
    }

    /// Parses `lyric.content` into line-level LRC lines plus a word-timed
    /// karaoke DTO. Format per line: `[lineStart,lineDuration]` then
    /// `<wordOffset,wordDuration,0>word` repeated. Word absolute start =
    /// lineStart + wordOffset. This is REAL word-level timing from Qishui,
    /// not averaged — never synthesize timing by dividing a line duration.
    private func parseSeoLyric(_ content: String) -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto?) {
        let linePattern = #"\[(\d+),(\d+)\]"#
        let wordPattern = #"<(\d+),(\d+),\d+>([^<]*)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern),
              let wordRegex = try? NSRegularExpression(pattern: wordPattern) else {
            return ([], nil)
        }

        var lines: [LyricsLineDto] = []
        var karaokeLines: [KaraokeLineDto] = []

        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let lineMatch = lineRegex.firstMatch(in: line, range: fullRange) else { continue }
            let lineStart = Int(nsLine.substring(with: lineMatch.range(at: 1))) ?? 0

            let wordMatches = wordRegex.matches(in: line, range: fullRange)
            var words: [SeoWord] = []
            for match in wordMatches {
                let offset = Int(nsLine.substring(with: match.range(at: 1))) ?? 0
                let duration = Int(nsLine.substring(with: match.range(at: 2))) ?? 0
                let text = nsLine.substring(with: match.range(at: 3))
                guard !text.isEmpty else { continue }
                words.append(SeoWord(text: text, startMs: lineStart + offset, endMs: lineStart + offset + duration))
            }
            guard !words.isEmpty else { continue }

            // Line text: words joined without a separator (Chinese lines
            // have no spaces between characters).
            let lineText = words.map(\.text).joined()
            lines.append(LyricsLineDto(content: lineText.lyricsNoteIfEmpty, offsetMs: lineStart))

            // Syllables: one per word, glued together (isPartOfWord) so
            // the line renders without spaces, while each syllable keeps
            // its own start/end for per-character highlighting.
            var syllables: [KaraokeSyllableDto] = []
            for (index, word) in words.enumerated() {
                syllables.append(KaraokeSyllableDto(
                    text: word.text,
                    startMs: word.startMs,
                    endMs: max(word.endMs, word.startMs + 1),
                    isPartOfWord: index < words.count - 1
                ))
            }
            let lineEnd = words.map(\.endMs).max() ?? lineStart
            karaokeLines.append(KaraokeLineDto(
                syllables: syllables,
                startMs: lineStart,
                endMs: lineEnd
            ))
        }

        lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
        karaokeLines.sort { $0.startMs < $1.startMs }
        guard !lines.isEmpty else { return ([], nil) }
        let karaoke = karaokeLines.isEmpty ? nil : KaraokeLyricsDto(
            lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "汽水音乐"
        )
        return (lines, karaoke)
    }

    /// Cover URL from a seo_track album dict: `urls[0] + uri + "~" +
    /// template_prefix + "-resize:960:960.png"`.
    private func coverURL(from album: [String: Any]) -> String? {
        guard let urlCover = album["url_cover"] as? [String: Any] else {
            for key in ["cover", "pic", "picUrl", "coverUrl", "image", "cover_url"] {
                if let url = album[key] as? String, !url.isEmpty { return url }
            }
            return nil
        }
        guard let urls = urlCover["urls"] as? [String], let base = urls.first,
              let uri = urlCover["uri"] as? String, !uri.isEmpty else { return nil }
        let template = (urlCover["template_prefix"] as? String) ?? ""
        if template.isEmpty {
            return base + uri
        }
        return base + uri + "~" + template + "-resize:960:960.png"
    }

    /// Timed lyrics for one Qishui track id, via seo_track (no login).
    /// Returns the line-level DTO plus, when word timing is present, the
    /// word-timed karaoke DTO (published to the store by the caller).
    private func seoTrackLyrics(for trackId: String, deadline: Date? = nil) throws -> (dto: LyricsDto, karaoke: KaraokeLyricsDto?) {
        var components = URLComponents(string: Self.seoTrackBase)!
        components.queryItems = [
            URLQueryItem(name: "track_id", value: trackId),
            URLQueryItem(name: "device_platform", value: "web"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before seo_track for \(trackId); falling through to QQ/NetEase/Kugou")
            throw QishuiChainAbort.budgetExceeded
        }

        let timeout = deadline.map { min(8, max(0.1, $0.timeIntervalSinceNow)) }
        let (data, _) = try fetchData(from: url, session: seoSession, timeout: timeout)
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LyricsError.decodingError
        }
        // Error payload, e.g. {"status_code":1000091, ...} for unknown songs.
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            writeDebugLog("[汽水音乐] seo_track for \(trackId) returned status_code \(statusCode.intValue)")
            throw LyricsError.noSuchSong
        }
        guard let lyric = json["lyric"] as? [String: Any],
              let content = lyric["content"] as? String, !content.isEmpty else {
            writeDebugLog("[汽水音乐] seo_track for \(trackId) has no lyric content")
            throw LyricsError.noSuchSong
        }

        let (lines, karaoke) = parseSeoLyric(content)
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }

        var cover: String?
        if let seoTrack = json["seo_track"] as? [String: Any],
           let track = seoTrack["track"] as? [String: Any],
           let album = track["album"] as? [String: Any] {
            cover = coverURL(from: album)
        }

        // The word-timed karaoke DTO is built by parseSeoLyric before the
        // cover is known; attach it here so the custom view's big cover
        // comes from the same seo_track album art as the line DTO.
        var finalKaraoke = karaoke
        if let cover, finalKaraoke?.coverArtURL == nil {
            finalKaraoke?.coverArtURL = cover
        }

        let dto = LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "汽水音乐",
            coverArtURL: cover
        )
        return (dto, finalKaraoke)
    }

    /// Search candidates for the manual match UI. Qishui lyrics come
    /// from seo_track with real word timing, so hasWordTiming is true.
    func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let tracks = try searchTracks(keyword, form: "manual")
        return tracks.map { track in
            ManualMatchCandidate(
                provider: .qishui,
                providerTrackId: track.id,
                title: track.name,
                artist: track.artistNames,
                hasWordTiming: true
            )
        }
    }

    /// Lyrics for one Qishui track id, by seo_track. Used by the manual
    /// match override (fetch a chosen track directly, no search).
    func lyricsForTrackId(_ trackId: String, spotifyTrackId: String) throws -> LyricsDto {
        let (dto, karaoke) = try seoTrackLyrics(for: trackId)
        if let karaoke = karaoke {
            KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaoke)
        }
        return dto
    }

    // MARK: - LyricsRepository

    private func qishuiLyrics(_ query: LyricsSearchQuery) throws -> LyricsDto {
        // Playback runs under the caller's 12 s chain budget; downloads
        // (LyricsDownloadHTTP context) have their own pacing and keep the
        // uncapped retry behaviour.
        let playbackPolicy = !LyricsDownloadHTTP.isDownloading
        if playbackPolicy, let remaining = emptyBodyCircuitRemaining() {
            writeDebugLog("[汽水音乐] empty-body circuit active (\(remaining)s left), skipping Qishui for '\(query.title)' / '\(query.primaryArtist)'")
            throw LyricsError.noSuchSong
        }
        let deadline = playbackPolicy ? Date().addingTimeInterval(Self.playbackBudget) : nil

        let strippedTitle = query.title.strippedTrackTitle

        // Keyword forms, one round each: title+artist → title → artist.
        // A failed search (blocked, timed out, empty/error body) no longer
        // abandons the remaining forms — searchTracks already retried
        // across endpoints, and a different keyword can still succeed
        // (e.g. the combined form tripping a filter the title alone
        // does not). Duplicate forms are skipped.
        let forms: [(label: String, keyword: String)] = [
            ("title+artist", "\(strippedTitle) \(query.primaryArtist)"),
            ("title", strippedTitle),
            ("artist", query.primaryArtist),
        ]

        var seenKeywords = Set<String>()
        for form in forms {
            let keyword = form.keyword.trimmingCharacters(in: .whitespaces)
            guard !keyword.isEmpty, seenKeywords.insert(keyword).inserted else { continue }
            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before form=\(form.label) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
                throw QishuiChainAbort.budgetExceeded
            }

            // Cancellation and chain aborts (empty-body circuit, budget)
            // throw; every other search failure comes back as an empty
            // list and the next form gets its round.
            let tracks = try searchTracks(keyword, form: form.label, deadline: deadline, playbackPolicy: playbackPolicy)

            guard let track = bestMatch(tracks: tracks, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            do {
                let (dto, karaoke) = try seoTrackLyrics(for: track.id, deadline: deadline)
                // Word-first rule: Qishui only counts as a hit with REAL
                // word timing. A line-only seo_track result falls through
                // to QQ/NetEase/Kugou instead of winning the chain.
                guard let karaoke else {
                    writeDebugLog("[汽水音乐] seo_track for '\(track.name)' has no word timing, not a hit; falling through")
                    throw LyricsError.noSuchSong
                }
                // Publish the real word-timed karaoke so the custom view
                // scrolls word by word; the line-synced publisher skips
                // tracks the store already has (see wasSet in
                // publishLineSyncedKaraokeLyrics). Prefer the seo_track
                // cover when the search result had none; the karaoke DTO
                // published below carries the same cover so the custom view
                // can show the big album art.
                let effectiveCover = dto.coverArtURL ?? track.coverURL
                do {
                    var karaokeWithCover = karaoke
                    if karaokeWithCover.coverArtURL == nil {
                        karaokeWithCover.coverArtURL = effectiveCover
                    }
                    KaraokeLyricsStore.shared.set(trackId: query.spotifyTrackId, lyrics: karaokeWithCover)
                }
                // Prefer the seo_track cover when the search result had none.
                if dto.coverArtURL == nil, let cover = track.coverURL {
                    var withCover = dto
                    withCover.coverArtURL = cover
                    return withCover
                }
                return dto
            } catch let abort as QishuiChainAbort {
                // Budget ran out mid-stage; do not burn the next form.
                throw abort
            } catch let error as URLError {
                if let deadline, deadline.timeIntervalSinceNow <= 0 {
                    writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded during seo_track for '\(track.name)'; falling through to QQ/NetEase/Kugou")
                    throw QishuiChainAbort.budgetExceeded
                }
                // Transport failure on seo_track — likely the same block as the search.
                throw error
            } catch {
                // Parse failure (no timed lyrics for this track) — try the next form.
                writeDebugLog("[汽水音乐] seo_track for '\(track.name)' has no timed lyrics, trying next form")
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
            // falls back to QQ Music, then NetEase, then Kugou — never a missing song by itself.
            writeDebugLog("[汽水音乐] Qishui failed for '\(query.title)' / '\(query.primaryArtist)' (\(error)), falling back to QQ音乐")
            return try qqFallback.getLyrics(query, options: options)
        }
    }
}
