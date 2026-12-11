import Foundation

/// Normalize Chinese text for lyrics matching: convert Traditional to
/// Simplified, so a Traditional query (e.g. 蘭亭序 / 周杰倫 from Spotify)
/// matches Simplified results (e.g. 兰亭序 / 周杰伦 from NetEase/QQ).
/// Falls back to the original string when the transform is unavailable.
// Shared with QishuiLyricsRepository (same module).
func normalizedForMatch(_ s: String) -> String {
    let simplified = s.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? s
    return simplified.lowercased()
}

/// Brandy's own lyrics server (Seoul Lightsail, public IP 3.39.224.150).
/// NetEase API on :3000, QQ API on :3300. QQ and NetEase call these
/// instead of the public Meting API / QQ musicu, so QQ search uses the
/// fixed endpoint (the old c.y.qq.com search is dead) and NetEase no
/// longer depends on the public Meting deployment. Kugou stays on Meting.
///
/// NOTE: these are plain HTTP. The repackaged Spotify Info.plist must set
/// NSAllowsArbitraryLoads=true, otherwise App Transport Security blocks
/// these calls (Spotify ships NSAllowsArbitraryLoads=false).
enum SeoulLyricsServer {
    static let neteaseBase = "http://3.39.224.150:3000"
    static let qqBase = "http://3.39.224.150:3300"
}

// MARK: - Meting API (NetEase / KuGou / Kuwo ...)

/// One search result from the Meting API (`type=search`).
/// The `lrc` / `pic` fields are complete URLs: `lrc` is the time-synced
/// lyrics text, `pic` is the album cover image.
/// (internal, not private: the base class's internal members use this type.)
struct MetingTrack: Decodable {
    var name: String
    var artist: String
    var url: String?
    var pic: String?
    var lrc: String?
}

/// Which music platform the Meting API should query.
/// (internal, not private: the base class's internal members use this type.)
enum MetingServer: String {
    /// NetEase Cloud Music.
    case netease
    /// QQ Music (tencent). NOTE: the public Meting deployment used here
    /// (`api.qijieya.cn`) does not implement Tencent *search* (it answers
    /// every search with `[]`); it does serve Tencent *lyrics* for a known
    /// song id. QQ Music search therefore goes through QQ's own search API
    /// (see `QQMusicLyricsRepository`); this enum case is kept for the
    /// lyrics/cover fetch only.
    case tencent
    /// Kugou Music (kugou). Search and lyrics go through the Meting API,
    /// like NetEase.
    case kugou
}

/// Lyrics (and cover art) through the public Meting API
/// (`https://api.qijieya.cn/meting/`), the same API the MusicSquare web
/// player uses. Meting wraps the platforms' own endpoints, so no platform
/// account, cookie or API key is needed.
///
/// Search results are matched to the requested track by title + artist;
/// a result is only accepted when its title matches, so a wrong song's
/// lyrics are never returned. When nothing matches, `LyricsError.noSuchSong`
/// is thrown and the caller tries the next provider in the chain.
class MetingLyricsRepository: LyricsRepository {
    /// Public Meting API host. Kept as a constant (not a user setting) so
    /// no `LyricsOptions` migration is needed.
    static let metingApiBase = "https://api.qijieya.cn/meting/"

    let server: MetingServer
    /// Display name used as the lyrics credit, e.g. "网易云音乐".
    let providerCredit: String

    let session: URLSession

    init(server: MetingServer, providerCredit: String) {
        self.server = server
        self.providerCredit = providerCredit

        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = [
            "User-Agent": "EeveeSpotify v\(EeveeSpotify.version) https://github.com/whoeevee/EeveeSpotify"
        ]
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false

        session = URLSession(configuration: configuration)
    }
    /// Synchronous fetch that honours the tweak's download gating.
    func fetchData(from url: URL) throws -> Data {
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

    /// Synchronous POST with a JSON body, for QQ's musicu search API.
    func postJSON(to url: URL, body: [String: Any]) throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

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

    /// Synchronous GET with extra headers (QQ direct search needs an
    /// iPhone UA + Referer, which the session defaults don't carry).
    func fetchData(from url: URL, headers: [String: String]) throws -> Data {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try perform(request)
    }

    /// Synchronous POST with a form body (QQ direct lyric fetch).
    func postForm(to url: URL, fields: [String: String], headers: [String: String]) throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)
        return try perform(request)
    }

    private func perform(_ request: URLRequest) throws -> Data {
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

    private func searchTracks(_ keyword: String) throws -> [MetingTrack] {
        var components = URLComponents(string: Self.metingApiBase)!
        components.queryItems = [
            URLQueryItem(name: "server", value: server.rawValue),
            URLQueryItem(name: "type", value: "search"),
            URLQueryItem(name: "id", value: keyword),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url)
        do {
            return try JSONDecoder().decode([MetingTrack].self, from: data)
        } catch {
            let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[Meting:\(server.rawValue)] Decode error for '\(keyword)': \(error). Body: \(body.prefix(300))")
            throw LyricsError.decodingError
        }
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected, because it returns a wrong
    /// song's lyrics (e.g. a cover by another singer whose title merely
    /// contains the requested title — 探故知 matched a 9-line plain-text
    /// "lyric" from a different song). Returns nil when nothing matches
    /// both, so the caller can try the next query form instead of
    /// returning a wrong song's lyrics.
    func bestMatch(
        tracks: [MetingTrack],
        title: String,
        artist: String
    ) -> MetingTrack? {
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
            normalizedForMatch($0.artist).containsInsensitive(normArtist)
                || normalizedForMatch($0.artist).containsInsensitive(normArtistFull)
        }

        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        // Swapped: the result's name is the artist and its artist is the title.
        let matchingSwapped = matchingByTitle.filter {
            (normalizedForMatch($0.name).containsInsensitive(normArtist)
                || normArtist.containsInsensitive(normalizedForMatch($0.name)))
                && (normalizedForMatch($0.artist).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.artist)))
        }
        if !matchingSwapped.isEmpty { return matchingSwapped.first }
        return nil
    }

    /// Parses LRC text into lines. Handles several `[mm:ss.xx]` tags on one
    /// line (one entry per tag), skips metadata tags (`[ti:]`, `[ar:]`,
    /// `[offset:]`, ...), and falls back to plain lines when a track has no
    /// timestamps at all.
    func parseLRC(_ text: String) -> (lines: [LyricsLineDto], timeSynced: Bool) {
        let tagPattern = "\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]"
        guard let tagRegex = try? NSRegularExpression(pattern: tagPattern) else {
            return ([], false)
        }

        var lines: [LyricsLineDto] = []
        var plainLines: [String] = []

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            let nsLine = line as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            let matches = tagRegex.matches(in: line, range: range)

            if matches.isEmpty {
                // Metadata tag ([ti:], [ar:], [by:], [offset:], ...) or
                // untimestamped text. Metadata is skipped; plain text is
                // kept only as a fallback when no timestamped lines exist.
                if line.hasPrefix("[") { continue }
                plainLines.append(line)
                continue
            }

            let content = line.removeMatches("\\[.*?\\]")
                .trimmingCharacters(in: .whitespaces)

            for match in matches {
                let minute = Int(nsLine.substring(with: match.range(at: 1))) ?? 0
                let seconds = Float(nsLine.substring(with: match.range(at: 2))) ?? 0
                lines.append(LyricsLineDto(
                    content: content.lyricsNoteIfEmpty,
                    offsetMs: minute * 60 * 1000 + Int(seconds * 1000)
                ))
            }
        }

        if !lines.isEmpty {
            lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
            return (lines, true)
        }
        return (plainLines.map { LyricsLineDto(content: $0) }, false)
    }

    /// Fetches LRC text from a complete lyrics URL (the Meting `lrc` field).
    /// Some deployments return the lyrics as JSON (`{"lyric": "..."}`), so
    /// that shape is handled too.
    func lyricsText(from lrcURL: URL) throws -> String {
        let data = try fetchData(from: lrcURL)
        var text = String(data: data, encoding: .utf8) ?? ""
        if text.trimmingCharacters(in: .whitespaces).hasPrefix("{"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let lyric = json["lyric"] as? String {
            text = lyric
        }
        return text
    }

    /// Lyrics for one matched Meting track.
    func lyrics(for track: MetingTrack) throws -> LyricsDto {
        guard let lrcString = track.lrc, let lrcURL = URL(string: lrcString) else {
            throw LyricsError.noSuchSong
        }

        let (lines, timeSynced) = parseLRC(try lyricsText(from: lrcURL))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }

        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: providerCredit,
            coverArtURL: track.pic
        )
    }

    /// Lyrics for a known Meting track id (used by the manual match
    /// override). Fetches the LRC directly, no search. `id` may be a plain
    /// track id or a full lyrics URL (the `lrc` field from a search result).
    func lyricsForTrackId(_ id: String) throws -> LyricsDto {
        let lrcURL: URL?
        if id.hasPrefix("http"), let direct = URL(string: id) {
            lrcURL = direct
        } else {
            var components = URLComponents(string: Self.metingApiBase)!
            components.queryItems = [
                URLQueryItem(name: "server", value: server.rawValue),
                URLQueryItem(name: "type", value: "lrc"),
                URLQueryItem(name: "id", value: id),
            ]
            lrcURL = components.url
        }
        guard let lrcURL = lrcURL else {
            throw LyricsError.noSuchSong
        }
        let (lines, timeSynced) = parseLRC(try lyricsText(from: lrcURL))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: providerCredit,
            coverArtURL: nil
        )
    }

    /// Search candidates for the manual match UI. Meting LRC is
    /// line-timed only, so hasWordTiming is false here.
    func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let tracks = try searchTracks(keyword)
        return tracks.compactMap { track in
            guard let lrc = track.lrc, !lrc.isEmpty else { return nil }
            return ManualMatchCandidate(
                provider: server == .netease ? .netease : .kugou,
                providerTrackId: lrc,
                title: track.name,
                artist: track.artist,
                hasWordTiming: false
            )
        }
    }

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        // Query forms, most specific first. The Meting search is
        // occasionally flaky for Chinese keywords (it can return an empty
        // list and recover a moment later), so each form is tried in turn
        // instead of giving up after the first empty result.
        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            var tracks: [MetingTrack]
            do {
                tracks = try searchTracks(keyword)
            } catch {
                // A failed download request is not a missing song
                // (mirrors LrclibLyricsRepository).
                if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                throw LyricsError.noSuchSong
            }

            // The Meting search is flaky: it sometimes answers a query
            // with an empty list and recovers a moment later. Retry once
            // before moving on to the next query form.
            if tracks.isEmpty {
                Thread.sleep(forTimeInterval: 0.8)
                do {
                    tracks = try searchTracks(keyword)
                } catch {
                    if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                    throw LyricsError.noSuchSong
                }
            }

            if let track = bestMatch(tracks: tracks, title: strippedTitle, artist: query.primaryArtist) {
                return try lyrics(for: track)
            }
        }

        throw LyricsError.noSuchSong
    }
}

/// One song from the Seoul NetEase API search (`GET /search`).
private struct SeoulNetEaseSong: Decodable {
    var name: String
    var id: Int
    private var artists: [SeoulNetEaseArtist]

    private struct SeoulNetEaseArtist: Decodable {
        var name: String
    }

    var artistNames: String {
        artists.map(\.name).joined(separator: "、")
    }
}

private struct SeoulNetEaseSearchResponse: Decodable {
    var result: SeoulNetEaseSearchResult
}

private struct SeoulNetEaseSearchResult: Decodable {
    var songs: [SeoulNetEaseSong]
}

/// Seoul NetEase API lyric response (`GET /lyric?id=...`).
/// `lrc` is absent when the track has no lyrics.
private struct SeoulNetEaseLyricResponse: Decodable {
    var lrc: SeoulNetEaseLrc?
}

private struct SeoulNetEaseLrc: Decodable {
    var lyric: String
}

/// Seoul NetEase API song detail (`GET /song/detail?ids=...`), used for
/// the album cover (`al.picUrl`).
private struct SeoulNetEaseDetailResponse: Decodable {
    var songs: [SeoulNetEaseDetailSong]
}

private struct SeoulNetEaseDetailSong: Decodable {
    var al: SeoulNetEaseAlbum?
}

private struct SeoulNetEaseAlbum: Decodable {
    var picUrl: String?
}

/// NetEase Cloud Music lyrics + cover art via Brandy's own lyrics server
/// (Seoul, `SeoulLyricsServer.neteaseBase`), instead of the public Meting
/// API (`server=netease`).
final class NetEaseLyricsRepository: MetingLyricsRepository {
    static let shared = NetEaseLyricsRepository()

    private init() {
        super.init(server: .netease, providerCredit: "网易云音乐")
    }

    /// Search via the Seoul NetEase API (`GET /search?keywords=...`).
    private func searchSongs(_ keyword: String) throws -> [SeoulNetEaseSong] {
        var components = URLComponents(string: SeoulLyricsServer.neteaseBase + "/search")!
        components.queryItems = [
            URLQueryItem(name: "keywords", value: keyword),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url)
        do {
            return try JSONDecoder().decode(SeoulNetEaseSearchResponse.self, from: data)
                .result.songs
        } catch {
            let bodyText = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[网易云音乐] Search decode error for '\(keyword)': \(error). Body: \(bodyText.prefix(300))")
            throw LyricsError.decodingError
        }
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected. Mirrors Meting's bestMatch.
    private func bestMatch(
        songs: [SeoulNetEaseSong],
        title: String,
        artist: String
    ) -> SeoulNetEaseSong? {
        let strippedArtist = artist.strippedTrackTitle
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(strippedArtist)
        let normArtistFull = normalizedForMatch(artist)

        let matchingByTitle = songs.filter {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let matchingByBoth = matchingByTitle.filter {
            normalizedForMatch($0.artistNames).containsInsensitive(normArtist)
                || normalizedForMatch($0.artistNames).containsInsensitive(normArtistFull)
        }

        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        let matchingSwapped = matchingByTitle.filter {
            (normalizedForMatch($0.name).containsInsensitive(normArtist)
                || normArtist.containsInsensitive(normalizedForMatch($0.name)))
                && (normalizedForMatch($0.artistNames).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.artistNames)))
        }
        if !matchingSwapped.isEmpty { return matchingSwapped.first }
        return nil
    }

    /// LRC text for a NetEase song id via the Seoul NetEase API
    /// (`GET /lyric?id=...`). Throws noSuchSong when there is no lyric.
    private func seoulNetEaseLyricsText(songId: Int) throws -> String {
        var components = URLComponents(string: SeoulLyricsServer.neteaseBase + "/lyric")!
        components.queryItems = [URLQueryItem(name: "id", value: String(songId))]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url)
        let response = try JSONDecoder().decode(SeoulNetEaseLyricResponse.self, from: data)
        guard let lyric = response.lrc?.lyric, !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LyricsError.noSuchSong
        }
        return lyric
    }

    /// Album cover URL for a NetEase song id via the Seoul NetEase API
    /// (`GET /song/detail?ids=...`). Best effort: nil when it fails.
    private func seoulNetEaseCoverURL(songId: Int) -> String? {
        var components = URLComponents(string: SeoulLyricsServer.neteaseBase + "/song/detail")!
        components.queryItems = [URLQueryItem(name: "ids", value: String(songId))]
        guard let url = components.url,
              let data = try? fetchData(from: url),
              let response = try? JSONDecoder().decode(SeoulNetEaseDetailResponse.self, from: data) else {
            return nil
        }
        return response.songs.first?.al?.picUrl
    }

    /// Lyrics for one matched Seoul NetEase song.
    private func lyrics(for song: SeoulNetEaseSong) throws -> LyricsDto {
        let (lines, timeSynced) = parseLRC(try seoulNetEaseLyricsText(songId: song.id))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }

        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "网易云音乐",
            coverArtURL: seoulNetEaseCoverURL(songId: song.id)
        )
    }

    /// Search candidates for the manual match UI. The candidate id is the
    /// NetEase song id; `lyricsForTrackId` below resolves it via Seoul.
    /// Line-timed only, so hasWordTiming is false here.
    override func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let songs = try searchSongs(keyword)
        return songs.map { song in
            ManualMatchCandidate(
                provider: .netease,
                providerTrackId: String(song.id),
                title: song.name,
                artist: song.artistNames,
                hasWordTiming: false
            )
        }
    }

    /// Lyrics for a known NetEase song id (used by the manual match
    /// override). The id is the NetEase song id from `searchCandidates`.
    override func lyricsForTrackId(_ id: String) throws -> LyricsDto {
        guard let songId = Int(id) else {
            throw LyricsError.noSuchSong
        }
        var components = URLComponents(string: SeoulLyricsServer.neteaseBase + "/song/detail")!
        components.queryItems = [URLQueryItem(name: "ids", value: String(songId))]
        guard let url = components.url,
              let data = try? fetchData(from: url),
              let response = try? JSONDecoder().decode(SeoulNetEaseDetailResponse.self, from: data),
              response.songs.first != nil else {
            throw LyricsError.noSuchSong
        }
        let (lines, timeSynced) = parseLRC(try seoulNetEaseLyricsText(songId: songId))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "网易云音乐",
            coverArtURL: response.songs.first?.al?.picUrl
        )
    }

    /// Seoul search + match + lyric. Throws noSuchSong on a miss.
    private func seoulGetLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            var songs: [SeoulNetEaseSong]
            do {
                songs = try searchSongs(keyword)
            } catch {
                if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                writeDebugLog("[网易云音乐] Seoul search failed for '\(keyword)': \(error)")
                throw LyricsError.noSuchSong
            }

            if songs.isEmpty {
                Thread.sleep(forTimeInterval: 0.8)
                do {
                    songs = try searchSongs(keyword)
                } catch {
                    if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                    throw LyricsError.noSuchSong
                }
            }

            guard let song = bestMatch(songs: songs, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            return try lyrics(for: song)
        }

        throw LyricsError.noSuchSong
    }

    /// NetEase has no match — fall back to Kugou, the last provider in the
    /// fixed chain (Qishui -> QQ -> NetEase -> Kugou).
    override func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            return try seoulGetLyrics(query, options: options)
        } catch LyricsError.noSuchSong {
            writeDebugLog("[网易云音乐] No NetEase match for '\(query.title)' / '\(query.primaryArtist)', falling back to 酷狗音乐")
            return try KugouLyricsRepository.shared.getLyrics(query, options: options)
        }
    }
}

/// Kugou Music lyrics + cover art (via the Meting API, `server=kugou`).
/// The last provider in the fixed chain; a miss here is a miss overall.
final class KugouLyricsRepository: MetingLyricsRepository {
    static let shared = KugouLyricsRepository()

    private init() {
        super.init(server: .kugou, providerCredit: "酷狗音乐")
    }
}

// MARK: - QQ Music (Seoul lyrics server)

/// One song from QQ search. Decodes the Seoul QQ API shape
/// (`songname` / `songmid` / `singer` array / `albummid`); the musicu
/// shape (`name` / `album.mid`) is still accepted as a fallback.
/// `singer` is a plain string in the desktop search response, but an
/// array of singer objects in some variants, so both shapes are accepted.
private struct QQSong: Decodable {
    var name: String
    var songmid: String
    var singer: String
    var albumMid: String

    private enum CodingKeys: String, CodingKey {
        case name, songmid, singer, album
        // Seoul QQ API shape: flat fields instead of the musicu shape.
        case songname, albummid
    }

    private struct QQAlbum: Decodable {
        var mid: String?
    }

    private struct QQSinger: Decodable {
        var name: String
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // musicu shape uses `name`; the Seoul QQ API uses `songname`.
        if let musicuName = try? container.decode(String.self, forKey: .name) {
            name = musicuName
        } else {
            name = try container.decode(String.self, forKey: .songname)
        }
        songmid = try container.decode(String.self, forKey: .songmid)

        if let singerString = try? container.decode(String.self, forKey: .singer) {
            singer = singerString
        } else if let singers = try? container.decode([QQSinger].self, forKey: .singer) {
            singer = singers.map(\.name).joined(separator: "、")
        } else {
            singer = ""
        }

        // musicu shape nests the mid under `album.mid`; the Seoul QQ API
        // puts `albummid` flat on the song.
        if let album = try? container.decode(QQAlbum.self, forKey: .album), let mid = album.mid {
            albumMid = mid
        } else {
            albumMid = (try? container.decode(String.self, forKey: .albummid)) ?? ""
        }
    }
}

/// QQ direct search response (`shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp`,
/// the endpoint the Seoul server used, now called straight from the phone
/// in China — the Seoul middleman is unreachable from there, which is why
/// every song fell through to Kugou). Songs live at data.song.list.
private struct QQDirectSearchResponse: Decodable {
    var code: Int?
    var data: QQDirectSearchData
}

private struct QQDirectSearchData: Decodable {
    var song: QQDirectSearchSong
}

private struct QQDirectSearchSong: Decodable {
    var list: [QQSong]
}

/// QQ Music lyrics + cover art. This is the DEFAULT lyrics provider.
///
/// Search and lyrics go through Brandy's own lyrics server (Seoul,
/// `SeoulLyricsServer.qqBase`), whose search uses QQ's fixed endpoint
/// (`shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp`) — the old QQ search
/// endpoint is dead, and the public Meting deployment does not implement
/// Tencent search. The cover is QQ's album image (`y.gtimg.cn`).
///
/// If QQ Music has no match for a track (or the server is unreachable),
/// the provider falls back to NetEase Cloud Music for that track, so
/// Chinese lyrics still load. `providerCredit` always names the platform
/// that actually supplied the lyrics.
final class QQMusicLyricsRepository: LyricsRepository {
    static let shared = QQMusicLyricsRepository()

    private let neteaseFallback = NetEaseLyricsRepository.shared
    private let meting = MetingLyricsRepository(server: .tencent, providerCredit: "QQ音乐")

    private init() {}

    private static let qqHeaders = [
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        "Referer": "https://y.qq.com/",
    ]

    /// Search QQ directly (`shc.y.qq.com` H5 search, t=0) from the phone.
    /// No Seoul middleman: QQ is a Chinese service and the phone is in
    /// China, so this connects directly where Seoul could not be reached.
    private func searchSongs(_ keyword: String) throws -> [QQSong] {
        var components = URLComponents(string: "https://shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp")!
        components.queryItems = [
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000))),
            URLQueryItem(name: "g_tk", value: "1037878909"),
            URLQueryItem(name: "uin", value: "1804681355"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf-8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "h5"),
            URLQueryItem(name: "needNewCode", value: "1"),
            URLQueryItem(name: "zhidaqu", value: "1"),
            URLQueryItem(name: "catZhida", value: "1"),
            URLQueryItem(name: "t", value: "0"),
            URLQueryItem(name: "flag", value: "1"),
            URLQueryItem(name: "ie", value: "utf-8"),
            URLQueryItem(name: "sem", value: ""),
            URLQueryItem(name: "aggr", value: "0"),
            URLQueryItem(name: "perpage", value: "10"),
            URLQueryItem(name: "n", value: "10"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "remoteplace", value: "txt.mqq.all"),
            URLQueryItem(name: "w", value: keyword),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }

        let data = try meting.fetchData(from: url, headers: Self.qqHeaders)
        do {
            let response = try JSONDecoder().decode(QQDirectSearchResponse.self, from: data)
            return response.data.song.list
        } catch {
            let bodyText = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[QQ音乐] Direct search decode error for '\(keyword)': \(error). Body: \(bodyText.prefix(300))")
            throw LyricsError.decodingError
        }
    }

    /// LRC text for a QQ songmid, fetched directly from QQ
    /// (`c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg`). The response
    /// is `MusicJsonCallback({...})` wrapping JSON whose `lyric` field is
    /// base64 LRC text.
    private func directQQLyricsText(songmid: String) throws -> String {
        let url = URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
        let data = try meting.postForm(
            to: url,
            fields: [
                "songmid": songmid,
                "pcachetime": String(Int(Date().timeIntervalSince1970 * 1000)),
                "g_tk": "5381",
                "format": "json",
            ],
            headers: Self.qqHeaders
        )
        guard var text = String(data: data, encoding: .utf8) else {
            throw LyricsError.decodingError
        }
        if text.hasPrefix("MusicJsonCallback(") {
            text = String(text.dropFirst("MusicJsonCallback(".count))
            if text.hasSuffix(")") { text = String(text.dropLast()) }
        }
        guard let jsonData = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let base64 = object["lyric"] as? String,
              let lyricData = Data(base64Encoded: base64),
              let lyric = String(data: lyricData, encoding: .utf8),
              !lyric.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return lyric
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected, because it returns a wrong
    /// song's lyrics (a cover by another singer whose title merely
    /// contains the requested title). Returns nil when nothing matches
    /// both, so the caller can try the next query form instead of
    /// returning a wrong song's lyrics.
    private func bestMatch(
        songs: [QQSong],
        title: String,
        artist: String
    ) -> QQSong? {
        let strippedArtist = artist.strippedTrackTitle
        // Normalize Traditional/Simplified so a Traditional query matches
        // Simplified results (and vice versa), e.g. 蘭亭序 vs 兰亭序.
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(strippedArtist)
        let normArtistFull = normalizedForMatch(artist)

        let matchingByTitle = songs.filter {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let matchingByBoth = matchingByTitle.filter {
            normalizedForMatch($0.singer).containsInsensitive(normArtist)
                || normalizedForMatch($0.singer).containsInsensitive(normArtistFull)
        }

        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        // Swapped: the result's name is the artist and its singer is the title.
        let matchingSwapped = matchingByTitle.filter {
            (normalizedForMatch($0.name).containsInsensitive(normArtist)
                || normArtist.containsInsensitive(normalizedForMatch($0.name)))
                && (normalizedForMatch($0.singer).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.singer)))
        }
        if !matchingSwapped.isEmpty { return matchingSwapped.first }
        return nil
    }

    /// QQ album cover image for an album mid (300x300).
    private func coverURL(forAlbumMid mid: String) -> String? {
        guard !mid.isEmpty else { return nil }
        return "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"
    }

    /// Lyrics for a known QQ songmid (used by the manual match override).
    /// Fetches the LRC via the Seoul QQ API directly, no search.
    func lyricsForSongmid(_ songmid: String) throws -> LyricsDto {
        let (lines, timeSynced) = meting.parseLRC(try directQQLyricsText(songmid: songmid))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "QQ音乐",
            coverArtURL: nil
        )
    }

    /// Search candidates for the manual match UI. Meting LRC is
    /// line-timed only, so hasWordTiming is false here.
    func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let songs = try searchSongs(keyword)
        return songs.map { song in
            ManualMatchCandidate(
                provider: .qqmusic,
                providerTrackId: song.songmid,
                title: song.name,
                artist: song.singer,
                hasWordTiming: false
            )
        }
    }

    private func qqLyrics(_ query: LyricsSearchQuery) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            var songs: [QQSong]
            do {
                songs = try searchSongs(keyword)
            } catch {
                if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                writeDebugLog("[QQ音乐] Direct search failed for '\(keyword)': \(error)")
                throw LyricsError.noSuchSong
            }

            // QQ's search sometimes answers with an empty list and
            // recovers a moment later. Retry once before moving on.
            if songs.isEmpty {
                Thread.sleep(forTimeInterval: 0.8)
                do {
                    songs = try searchSongs(keyword)
                } catch {
                    if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                    throw LyricsError.noSuchSong
                }
            }

            guard let song = bestMatch(songs: songs, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            let (lines, timeSynced) = meting.parseLRC(try directQQLyricsText(songmid: song.songmid))
            guard !lines.isEmpty else {
                throw LyricsError.noSuchSong
            }

            return LyricsDto(
                lines: lines,
                timeSynced: timeSynced,
                romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                providerCredit: "QQ音乐",
                coverArtURL: coverURL(forAlbumMid: song.albumMid)
            )
        }

        throw LyricsError.noSuchSong
    }

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            return try qqLyrics(query)
        } catch LyricsError.noSuchSong {
            // QQ Music has no match (or its search is unreachable from this
            // network) — fall back to NetEase for this track so Chinese
            // lyrics still load. The credit names the platform that supplied them.
            writeDebugLog("[QQ音乐] No QQ match for '\(query.title)' / '\(query.primaryArtist)', falling back to NetEase")
            return try neteaseFallback.getLyrics(query, options: options)
    }
}
}
