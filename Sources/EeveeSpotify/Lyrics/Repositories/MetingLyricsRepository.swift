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

/// NetEase Cloud Music lyrics + cover art (via the Meting API,
/// `server=netease`). Verified end to end: search, time-synced LRC and
/// cover URL all return for Chinese songs.
final class NetEaseLyricsRepository: MetingLyricsRepository {
    static let shared = NetEaseLyricsRepository()

    private init() {
        super.init(server: .netease, providerCredit: "网易云音乐")
    }

    /// NetEase has no match — fall back to Kugou, the last provider in the
    /// fixed chain (Qishui -> QQ -> NetEase -> Kugou).
    override func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            return try super.getLyrics(query, options: options)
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

// MARK: - QQ Music (musicu search + Meting lyrics)

/// One song from QQ's musicu search response. `singer` is a plain string
/// in the desktop search response, but an array of singer objects in some
/// variants, so both shapes are accepted.
private struct QQSong: Decodable {
    var name: String
    var songmid: String
    var singer: String
    var albumMid: String

    private enum CodingKeys: String, CodingKey {
        case name, songmid, singer, album
    }

    private struct QQAlbum: Decodable {
        var mid: String?
    }

    private struct QQSinger: Decodable {
        var name: String
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        songmid = try container.decode(String.self, forKey: .songmid)

        if let singerString = try? container.decode(String.self, forKey: .singer) {
            singer = singerString
        } else if let singers = try? container.decode([QQSinger].self, forKey: .singer) {
            singer = singers.map(\.name).joined(separator: "、")
        } else {
            singer = ""
        }

        let album = try? container.decode(QQAlbum.self, forKey: .album)
        albumMid = album?.mid ?? ""
    }
}

private struct QQSearchResponse: Decodable {
    var req_0: QQSearchReq
}

private struct QQSearchReq: Decodable {
    var data: QQSearchData
}

private struct QQSearchData: Decodable {
    var body: QQSearchBody
}

private struct QQSearchBody: Decodable {
    var song: QQSongList
}

private struct QQSongList: Decodable {
    var list: [QQSong]
}

/// QQ Music lyrics + cover art. This is the DEFAULT lyrics provider.
///
/// Search uses QQ's own musicu search API (`u.y.qq.com/cgi-bin/musicu.fcg`)
/// because the public Meting deployment does not implement Tencent search.
/// Lyrics come from the Meting API (`server=tencent&type=lrc`), which does
/// serve Tencent lyrics for a known song id, and the cover is QQ's album
/// image (`y.gtimg.cn`).
///
/// If QQ Music has no match for a track (or its search is unreachable), the
/// provider falls back to NetEase Cloud Music for that track, so Chinese
/// lyrics still load. `providerCredit` always names the platform that
/// actually supplied the lyrics.
final class QQMusicLyricsRepository: LyricsRepository {
    static let shared = QQMusicLyricsRepository()

    private static let musicuURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
    private let neteaseFallback = NetEaseLyricsRepository.shared
    private let meting = MetingLyricsRepository(server: .tencent, providerCredit: "QQ音乐")

    private init() {}

    private func searchSongs(_ keyword: String) throws -> [QQSong] {
        let body: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req_0": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": [
                    "remoteplace": "txt.yqq.song",
                    "searchid": UUID().uuidString,
                    "query": keyword,
                    "page_num": 1,
                    "num_per_page": 10,
                ] as [String: Any],
            ] as [String: Any],
        ]

        let data = try meting.postJSON(to: Self.musicuURL, body: body)
        do {
            return try JSONDecoder().decode(QQSearchResponse.self, from: data)
                .req_0.data.body.song.list
        } catch {
            let bodyText = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[QQ音乐] Search decode error for '\(keyword)': \(error). Body: \(bodyText.prefix(300))")
            throw LyricsError.decodingError
        }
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
    /// Fetches the LRC via Meting directly, no search.
    func lyricsForSongmid(_ songmid: String) throws -> LyricsDto {
        var components = URLComponents(string: MetingLyricsRepository.metingApiBase)!
        components.queryItems = [
            URLQueryItem(name: "server", value: "tencent"),
            URLQueryItem(name: "type", value: "lrc"),
            URLQueryItem(name: "id", value: songmid),
        ]
        guard let lrcURL = components.url else {
            throw LyricsError.noSuchSong
        }
        let (lines, timeSynced) = meting.parseLRC(try meting.lyricsText(from: lrcURL))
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

            var components = URLComponents(string: MetingLyricsRepository.metingApiBase)!
            components.queryItems = [
                URLQueryItem(name: "server", value: "tencent"),
                URLQueryItem(name: "type", value: "lrc"),
                URLQueryItem(name: "id", value: song.songmid),
            ]
            guard let lrcURL = components.url else {
                throw LyricsError.noSuchSong
            }

            let (lines, timeSynced) = meting.parseLRC(try meting.lyricsText(from: lrcURL))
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
