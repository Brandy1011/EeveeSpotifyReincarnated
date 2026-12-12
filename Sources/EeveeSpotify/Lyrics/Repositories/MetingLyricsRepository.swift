import Foundation
import CommonCrypto

/// Normalize Chinese text for lyrics matching: convert Traditional to
/// Simplified, so a Traditional query (e.g. 蘭亭序 / 周杰倫 from Spotify)
/// matches Simplified results (e.g. 兰亭序 / 周杰伦 from NetEase/QQ).
/// Falls back to the original string when the transform is unavailable.
// Shared with QishuiLyricsRepository (same module).
func normalizedForMatch(_ s: String) -> String {
    let simplified = s.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? s
    return simplified.lowercased()
}

/// All four providers connect DIRECTLY from the phone (Brandy 2026-12-11:
/// "歌词服务器不要了" — the Seoul lyrics server is removed). Fixed chain:
/// Qishui -> QQ -> NetEase -> Kugou, each calling the platform's own
/// endpoints from China. Kugou tries its own endpoints first and keeps
/// the public Meting API only as a last-resort fallback.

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

/// One song from NetEase eapi cloudsearch (`result.songs[]`:
/// name/id/ar/al). The legacy detail endpoint uses artists/album instead,
/// so both shapes are accepted.
private struct NetEaseSong: Decodable {
    var name: String
    var id: Int
    private var ar: [NetEaseArtist]?
    private var artists: [NetEaseArtist]?
    var al: NetEaseAlbum?
    private var album: NetEaseAlbum?

    private struct NetEaseArtist: Decodable {
        var name: String
    }

    struct NetEaseAlbum: Decodable {
        var picUrl: String?
    }

    var artistNames: String {
        (ar ?? artists ?? []).map(\.name).joined(separator: "、")
    }

    var coverURL: String? {
        al?.picUrl ?? album?.picUrl
    }
}

private struct NetEaseSearchResponse: Decodable {
    var result: NetEaseSearchResult
}

private struct NetEaseSearchResult: Decodable {
    var songs: [NetEaseSong]
}

/// NetEase legacy lyric response (`music.163.com/api/song/lyric`).
/// `lrc` is absent when the track has no lyrics.
private struct NetEaseLyricResponse: Decodable {
    var lrc: NetEaseLrc?
}

private struct NetEaseLrc: Decodable {
    var lyric: String
}

/// NetEase legacy song detail (`music.163.com/api/song/detail`).
private struct NetEaseDetailResponse: Decodable {
    var songs: [NetEaseSong]
}

/// NetEase eapi lyric/v1 response. `yrc.lyric` carries REAL word-level
/// timing (verified 2026-12-11, 青花瓷 id 185811): JSON credit lines
/// first, then `[lineStart,lineDuration](wordStart,wordDur,0)word...`.
private struct NetEaseYrcResponse: Decodable {
    var yrc: NetEaseLrc?
}

/// NetEase Cloud Music lyrics + cover art, DIRECT from the phone
/// (Brandy 2026-12-11: no lyrics server). Search uses NetEase's eapi
/// cloudsearch with its AES-ECB encrypted `params` (the response is
/// plain JSON); lyrics and detail use the legacy plain endpoints.
/// Verified 2026-12-11: eapi search, legacy lyric and legacy detail all
/// return usable JSON without login.
final class NetEaseLyricsRepository: MetingLyricsRepository {
    static let shared = NetEaseLyricsRepository()

    private init() {
        super.init(server: .netease, providerCredit: "网易云音乐")
    }

    private static let neteaseHeaders = [
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36",
        "Referer": "https://music.163.com/",
        "Cookie": "os=pc; appver=3.0.0;",
    ]

    // MARK: eapi params encryption

    private static func md5Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func aesECBEncrypt(_ data: Data, key: String) -> Data? {
        let keyData = Data(key.utf8)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCount = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { inputBuffer in
                keyData.withUnsafeBytes { keyBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyBuffer.baseAddress, keyData.count, nil,
                        inputBuffer.baseAddress, data.count,
                        outputBuffer.baseAddress, outputCount, &moved
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = moved
        return output
    }

    /// NetEase eapi `params`: AES-128-ECB (key e82ckenh8dichen8) over
    /// "<url>-36cd479b6b5-<json>-36cd479b6b5-<md5>", hex uppercase.
    private func eapiParams(urlPath: String, object: [String: Any]) -> String? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: jsonData, encoding: .utf8) else {
            return nil
        }
        let digest = Self.md5Hex("nobody\(urlPath)use\(text)md5forencrypt")
        let plain = "\(urlPath)-36cd479b6b5-\(text)-36cd479b6b5-\(digest)"
        guard let encrypted = Self.aesECBEncrypt(Data(plain.utf8), key: "e82ckenh8dichen8") else {
            return nil
        }
        return encrypted.map { String(format: "%02X", $0) }.joined()
    }

    /// Search NetEase directly via eapi cloudsearch.
    private func searchSongs(_ keyword: String) throws -> [NetEaseSong] {
        guard let params = eapiParams(
                urlPath: "/api/cloudsearch/pc",
                object: ["s": keyword, "type": 1, "limit": 10, "offset": 0, "total": true]
              ),
              let url = URL(string: "https://interface.music.163.com/eapi/cloudsearch/pc") else {
            throw LyricsError.decodingError
        }

        let data = try postForm(to: url, fields: ["params": params], headers: Self.neteaseHeaders)
        do {
            return try JSONDecoder().decode(NetEaseSearchResponse.self, from: data)
                .result.songs
        } catch {
            let bodyText = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            writeDebugLog("[网易云音乐] Direct search decode error for '\(keyword)': \(error). Body: \(bodyText.prefix(300))")
            throw LyricsError.decodingError
        }
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected. Exact title+artist wins
    /// over a contains match (NetEase search loves "（正式版）" variants).
    private func bestMatch(
        songs: [NetEaseSong],
        title: String,
        artist: String
    ) -> NetEaseSong? {
        let strippedArtist = artist.strippedTrackTitle
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(strippedArtist)
        let normArtistFull = normalizedForMatch(artist)

        func artistMatches(_ song: NetEaseSong) -> Bool {
            normalizedForMatch(song.artistNames).containsInsensitive(normArtist)
                || normalizedForMatch(song.artistNames).containsInsensitive(normArtistFull)
        }

        let exact = songs.filter {
            normalizedForMatch($0.name) == normTitle && artistMatches($0)
        }
        if let first = exact.first { return first }

        let matchingByTitle = songs.filter {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let matchingByBoth = matchingByTitle.filter(artistMatches)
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

    /// LRC text for a NetEase song id via the legacy plain endpoint.
    /// Throws noSuchSong when there is no lyric.
    private func directLyricsText(songId: Int) throws -> String {
        var components = URLComponents(string: "https://music.163.com/api/song/lyric")!
        components.queryItems = [
            URLQueryItem(name: "os", value: "pc"),
            URLQueryItem(name: "id", value: String(songId)),
            URLQueryItem(name: "lv", value: "-1"),
            URLQueryItem(name: "kv", value: "-1"),
            URLQueryItem(name: "tv", value: "-1"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }

        let data = try fetchData(from: url, headers: Self.neteaseHeaders)
        let response = try JSONDecoder().decode(NetEaseLyricResponse.self, from: data)
        guard let lyric = response.lrc?.lyric, !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LyricsError.noSuchSong
        }
        return lyric
    }

    /// Parses YRC text into line DTOs plus a word-timed karaoke DTO.
    /// Credit lines (JSON objects) are skipped. Word timing is REAL
    /// (absolute ms from NetEase) — never averaged from a line duration.
    private func parseYRC(_ content: String) -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto?) {
        let linePattern = #"\[(\d+),(\d+)\]"#
        let wordPattern = #"\((\d+),(\d+),\d+\)([^(]*)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern),
              let wordRegex = try? NSRegularExpression(pattern: wordPattern) else {
            return ([], nil)
        }

        var lines: [LyricsLineDto] = []
        var karaokeLines: [KaraokeLineDto] = []

        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[") else { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let lineMatch = lineRegex.firstMatch(in: line, range: fullRange),
                  lineMatch.range.location == 0 else { continue }
            let lineStart = Int(nsLine.substring(with: lineMatch.range(at: 1))) ?? 0
            let lineDuration = Int(nsLine.substring(with: lineMatch.range(at: 2))) ?? 0

            var syllables: [KaraokeSyllableDto] = []
            for match in wordRegex.matches(in: line, range: fullRange) {
                let start = Int(nsLine.substring(with: match.range(at: 1))) ?? lineStart
                let duration = Int(nsLine.substring(with: match.range(at: 2))) ?? 0
                let text = nsLine.substring(with: match.range(at: 3))
                guard !text.isEmpty else { continue }
                syllables.append(KaraokeSyllableDto(
                    text: text,
                    startMs: start,
                    endMs: max(start + duration, start + 1),
                    // A trailing space ends the word; otherwise glue to
                    // the next syllable (Chinese lines have no spaces).
                    isPartOfWord: !text.hasSuffix(" ")
                ))
            }
            guard !syllables.isEmpty else { continue }
            if var last = syllables.last {
                last.isPartOfWord = false
                syllables[syllables.count - 1] = last
            }

            let lineText = syllables.map(\.text).joined()
                .trimmingCharacters(in: .whitespaces)
            guard !lineText.isEmpty else { continue }
            lines.append(LyricsLineDto(content: lineText.lyricsNoteIfEmpty, offsetMs: lineStart))
            karaokeLines.append(KaraokeLineDto(
                syllables: syllables,
                startMs: lineStart,
                endMs: max(lineStart + lineDuration, syllables.map(\.endMs).max() ?? lineStart)
            ))
        }

        lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
        karaokeLines.sort { $0.startMs < $1.startMs }
        guard !lines.isEmpty, !karaokeLines.isEmpty else { return ([], nil) }
        let karaoke = KaraokeLyricsDto(
            lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "网易云音乐"
        )
        return (lines, karaoke)
    }

    /// Word-timed YRC for a NetEase song id via eapi lyric/v1.
    /// Throws noSuchSong when the song has no YRC (line-only songs do
    /// NOT count as a hit under Brandy's word-first rule).
    private func directWordLyrics(songId: Int) throws -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto) {
        guard let params = eapiParams(
                urlPath: "/api/song/lyric/v1",
                object: ["id": songId, "lv": 0, "kv": 0, "tv": 0, "yv": 0]
              ),
              let url = URL(string: "https://interface.music.163.com/eapi/song/lyric/v1") else {
            throw LyricsError.decodingError
        }
        let data = try postForm(to: url, fields: ["params": params], headers: Self.neteaseHeaders)
        guard let response = try? JSONDecoder().decode(NetEaseYrcResponse.self, from: data),
              let yrc = response.yrc?.lyric, !yrc.isEmpty else {
            writeDebugLog("[网易云音乐] No YRC word lyrics for song \(songId) (\(data.count) bytes)")
            throw LyricsError.noSuchSong
        }
        let (lines, karaoke) = parseYRC(yrc)
        guard let karaoke, !lines.isEmpty else {
            writeDebugLog("[网易云音乐] YRC for song \(songId) parsed to no word lines")
            throw LyricsError.noSuchSong
        }
        return (lines, karaoke)
    }

    /// Album cover URL for a NetEase song id via the legacy detail
    /// endpoint. Best effort: nil when it fails.
    private func directCoverURL(songId: Int) -> String? {
        var components = URLComponents(string: "https://music.163.com/api/song/detail")!
        components.queryItems = [URLQueryItem(name: "ids", value: "[\(songId)]")]
        guard let url = components.url,
              let data = try? fetchData(from: url, headers: Self.neteaseHeaders),
              let response = try? JSONDecoder().decode(NetEaseDetailResponse.self, from: data) else {
            return nil
        }
        return response.songs.first?.coverURL
    }

    /// Word-timed lyrics for one matched NetEase song (YRC only — a
    /// line-only NetEase result is not a hit and falls through to
    /// Kugou). Publishes the karaoke DTO for the custom view.
    private func lyrics(for song: NetEaseSong, spotifyTrackId: String) throws -> LyricsDto {
        let (lines, karaoke) = try directWordLyrics(songId: song.id)
        let cover = song.coverURL ?? directCoverURL(songId: song.id)
        var karaokeWithCover = karaoke
        if karaokeWithCover.coverArtURL == nil {
            karaokeWithCover.coverArtURL = cover
        }
        KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaokeWithCover)
        writeDebugLog("[网易云音乐] YRC word lyrics for '\(song.name)' (\(lines.count) lines)")

        return LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "网易云音乐",
            coverArtURL: cover
        )
    }

    /// Search candidates for the manual match UI. The candidate id is the
    /// NetEase song id; `lyricsForTrackId` below resolves it directly.
    /// NetEase serves YRC word timing for most songs, so candidates sort
    /// with the word-timed group; the manual fetch falls back to LRC
    /// when a chosen song turns out to have no YRC.
    override func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let songs = try searchSongs(keyword)
        return songs.map { song in
            ManualMatchCandidate(
                provider: .netease,
                providerTrackId: String(song.id),
                title: song.name,
                artist: song.artistNames,
                hasWordTiming: true
            )
        }
    }

    /// Lyrics for a known NetEase song id (manual match override).
    /// YRC word timing first, published for the custom view; LRC only
    /// when the user-picked song has no YRC (manual choice wins).
    func lyricsForTrackId(_ id: String, spotifyTrackId: String) throws -> LyricsDto {
        guard let songId = Int(id) else {
            throw LyricsError.noSuchSong
        }
        let cover = directCoverURL(songId: songId)
        if let (lines, karaoke) = try? directWordLyrics(songId: songId) {
            var karaokeWithCover = karaoke
            if karaokeWithCover.coverArtURL == nil {
                karaokeWithCover.coverArtURL = cover
            }
            KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaokeWithCover)
            return LyricsDto(
                lines: lines,
                timeSynced: true,
                romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                providerCredit: "网易云音乐",
                coverArtURL: cover
            )
        }
        let (lines, timeSynced) = parseLRC(try directLyricsText(songId: songId))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "网易云音乐",
            coverArtURL: cover
        )
    }

    override func lyricsForTrackId(_ id: String) throws -> LyricsDto {
        try lyricsForTrackId(id, spotifyTrackId: "")
    }

    /// Direct search + match + lyric. Throws noSuchSong on a miss.
    private func directGetLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            var songs: [NetEaseSong]
            do {
                songs = try searchSongs(keyword)
            } catch {
                if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                writeDebugLog("[网易云音乐] Direct search failed for '\(keyword)': \(error)")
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

            return try lyrics(for: song, spotifyTrackId: query.spotifyTrackId)
        }

        throw LyricsError.noSuchSong
    }

    /// NetEase has no match — fall back to Kugou, the last provider in the
    /// fixed chain (Qishui -> QQ -> NetEase -> Kugou).
    override func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        try getLyrics(query, options: options, lineFallback: nil)
    }

    /// Word-first chain with a stashed line-only fallback (Qishui
    /// 整行兜底, Brandy 2026-12-12): NetEase YRC word timing still wins;
    /// with no word timing anywhere, the stash serves ahead of Kugou
    /// line lyrics. The stash is line-timed only — the caller publishes
    /// it via lineSynced, no word timing is synthesized.
    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions, lineFallback: LyricsDto?) throws -> LyricsDto {
        do {
            return try directGetLyrics(query, options: options)
        } catch LyricsError.noSuchSong {
            if let lineFallback {
                writeDebugLog("[汽水音乐] No word timing from QQ/NetEase for '\(query.title)' / '\(query.primaryArtist)'; using stashed Qishui line lyrics as 整行兜底 (\(lineFallback.lines.count) lines) ahead of 酷狗音乐")
                return lineFallback
            }
            writeDebugLog("[网易云音乐] No NetEase match for '\(query.title)' / '\(query.primaryArtist)', falling back to 酷狗音乐")
            return try KugouLyricsRepository.shared.getLyrics(query, options: options)
        }
    }
}

/// Kugou Music lyrics + cover art. The last provider in the fixed chain;
/// a miss here is a miss overall. Direct Kugou endpoints first (search ->
/// lyric candidates -> LRC download, all from the phone); the public
/// Meting API stays only as a fallback if direct Kugou fails, so the
/// chain never loses its last resort. Manual match keeps using Meting
/// candidates/ids (inherited), which are known to work.
final class KugouLyricsRepository: MetingLyricsRepository {
    static let shared = KugouLyricsRepository()

    private init() {
        super.init(server: .kugou, providerCredit: "酷狗音乐")
    }

    private static let kugouHeaders = [
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
    ]

    private struct KugouSong {
        var name: String
        var singer: String
        var hash: String
        var durationSeconds: Int
        var coverURL: String?
    }

    private func directSearch(_ keyword: String) throws -> [KugouSong] {
        var components = URLComponents(string: "https://mobilecdn.kugou.com/api/v3/search/song")!
        components.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: "10"),
            URLQueryItem(name: "showtype", value: "1"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }
        let data = try fetchData(from: url, headers: Self.kugouHeaders)
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = (json["data"] as? [String: Any])?["info"] as? [[String: Any]] else {
            writeDebugLog("[酷狗音乐] Direct search for '\(keyword)' returned \(data.count) bytes, no usable info")
            throw LyricsError.decodingError
        }
        return info.compactMap { item in
            guard let name = item["songname"] as? String,
                  let hash = item["hash"] as? String, !hash.isEmpty else {
                return nil
            }
            let cover = (item["imgurl"] as? String)?
                .replacingOccurrences(of: "{size}", with: "400")
            return KugouSong(
                name: name,
                singer: (item["singername"] as? String) ?? "",
                hash: hash,
                durationSeconds: (item["duration"] as? NSNumber)?.intValue ?? 0,
                coverURL: cover
            )
        }
    }

    private func directLyricsText(for song: KugouSong) throws -> String {
        var searchComponents = URLComponents(string: "https://lyrics.kugou.com/search")!
        searchComponents.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: "\(song.name) \(song.singer)"),
            URLQueryItem(name: "duration", value: String(song.durationSeconds * 1000)),
            URLQueryItem(name: "hash", value: song.hash),
        ]
        guard let searchURL = searchComponents.url else {
            throw LyricsError.decodingError
        }
        let searchData = try fetchData(from: searchURL, headers: Self.kugouHeaders)
        guard let searchJSON = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let candidate = (searchJSON["candidates"] as? [[String: Any]])?.first,
              let candidateId = (candidate["id"] as? NSNumber)?.stringValue
                ?? candidate["id"] as? String,
              let accessKey = candidate["accesskey"] as? String else {
            writeDebugLog("[酷狗音乐] Direct lyric search for '\(song.name)' returned \(searchData.count) bytes, no candidate")
            throw LyricsError.noSuchSong
        }

        var downloadComponents = URLComponents(string: "https://lyrics.kugou.com/download")!
        downloadComponents.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: candidateId),
            URLQueryItem(name: "accesskey", value: accessKey),
            URLQueryItem(name: "fmt", value: "lrc"),
            URLQueryItem(name: "charset", value: "utf8"),
        ]
        guard let downloadURL = downloadComponents.url else {
            throw LyricsError.decodingError
        }
        let downloadData = try fetchData(from: downloadURL, headers: Self.kugouHeaders)
        guard let downloadJSON = try? JSONSerialization.jsonObject(with: downloadData) as? [String: Any],
              let content = downloadJSON["content"] as? String,
              let decoded = Data(base64Encoded: content),
              let text = String(data: decoded, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            writeDebugLog("[酷狗音乐] Direct lyric download for '\(song.name)' returned \(downloadData.count) bytes, no content")
            throw LyricsError.noSuchSong
        }
        return text
    }

    private func directGetLyrics(_ query: LyricsSearchQuery) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle
        let normTitle = normalizedForMatch(strippedTitle)
        let normArtist = normalizedForMatch(query.primaryArtist.strippedTrackTitle)
        let normArtistFull = normalizedForMatch(query.primaryArtist)

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
        ]
        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let songs = try directSearch(keyword)
            func artistMatches(_ song: KugouSong) -> Bool {
                normalizedForMatch(song.singer).containsInsensitive(normArtist)
                    || normalizedForMatch(song.singer).containsInsensitive(normArtistFull)
            }
            let exact = songs.filter {
                normalizedForMatch($0.name) == normTitle && artistMatches($0)
            }
            let contains = songs.filter {
                (normalizedForMatch($0.name).containsInsensitive(normTitle)
                    || normTitle.containsInsensitive(normalizedForMatch($0.name)))
                    && artistMatches($0)
            }
            guard let song = exact.first ?? contains.first else { continue }
            let (lines, timeSynced) = parseLRC(try directLyricsText(for: song))
            guard !lines.isEmpty else { throw LyricsError.noSuchSong }
            writeDebugLog("[酷狗音乐] Direct Kugou supplied lyrics for '\(song.name)' / '\(song.singer)'")
            return LyricsDto(
                lines: lines,
                timeSynced: timeSynced,
                romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
                providerCredit: "酷狗音乐",
                coverArtURL: song.coverURL
            )
        }
        throw LyricsError.noSuchSong
    }

    override func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            return try directGetLyrics(query)
        } catch {
            if LyricsDownloadHTTP.isDownloading { throw error }
            writeDebugLog("[酷狗音乐] Direct Kugou failed for '\(query.title)' (\(error)), falling back to Meting")
            return try super.getLyrics(query, options: options)
        }
    }
}

// MARK: - QQ Music (direct)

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
/// Search and lyrics go DIRECTLY to QQ from the phone: search via QQ's
/// H5 endpoint (`shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp`), lyrics
/// via `c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg`. The cover
/// is QQ's album image (`y.gtimg.cn`). No middleman server.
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
        // Word-first rule (Brandy 2026-12-11): 汽水/QQ/网易云优先逐字歌词，
        // 酷狗兜底. QQ's reachable lyric endpoint
        // (fcg_query_lyric_new) returns line-timed LRC only, even with
        // qrc=1. The musicu GetPlayLyricInfo endpoint does return QRC,
        // but as encrypted hex; the standard 3DES key
        // ("!@#)(*$%123ZXC!@!@#)(NHL") does NOT decrypt it (verified
        // from the VM 2026-12-11 — garbage, no zlib header), and QQ's
        // real QRC cipher is a modified DES that is not verified here.
        // Shipping unverified decryption is worse than skipping, and a
        // QQ line-only result must not count as a hit, so QQ keeps its
        // chain position but passes to NetEase YRC until QRC is cracked.
        // Manual QQ matches still fetch LRC (explicit user choice).
        writeDebugLog("[QQ音乐] QQ word timing (QRC) not cracked; line-only QQ does not count as a hit, falling through to 网易云音乐 YRC")
        return try neteaseFallback.getLyrics(query, options: options)
    }

    /// Same pass-through, carrying Qishui's stashed line-only fallback
    /// so NetEase can serve it ahead of Kugou when no word timing hits.
    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions, lineFallback: LyricsDto?) throws -> LyricsDto {
        writeDebugLog("[QQ音乐] QQ word timing (QRC) not cracked; line-only QQ does not count as a hit, falling through to 网易云音乐 YRC")
        return try neteaseFallback.getLyrics(query, options: options, lineFallback: lineFallback)
    }
}
