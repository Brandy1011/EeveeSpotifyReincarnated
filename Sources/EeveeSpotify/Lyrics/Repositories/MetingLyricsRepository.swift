import Foundation
import CommonCrypto
import Compression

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

    /// Synchronous POST with a JSON body, for QQ's musicu API. An
    /// optional stage deadline clamps the request timeout to the
    /// remaining budget (nil for downloads/manual fetches).
    func postJSON(to url: URL, body: [String: Any], deadline: Date? = nil) throws -> Data {
        var request = URLRequest(url: url)
        if let deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw LyricsError.noSuchSong }
            request.timeoutInterval = remaining
        }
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

    /// Synchronous GET with extra headers and a stage deadline: the
    /// request timeout is clamped to the remaining budget so a slow
    /// stage cannot drag the whole chain past its total budget.
    /// A nil deadline (downloads) keeps the session timeout.
    func fetchData(from url: URL, headers: [String: String], deadline: Date?) throws -> Data {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw LyricsError.noSuchSong }
            request.timeoutInterval = remaining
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

    /// Attaches per-line Chinese translations to a karaoke DTO.
    /// `timed` entries (startMs, text) match lyric lines within 2s,
    /// greedily by smallest time delta, each entry used at most once
    /// (the old nearest-per-line pass could stamp the same translation
    /// under several adjacent lines). Lines without a close entry keep
    /// nil; lines that already carry a translation are left alone.
    /// Translation text comes only from the provider's own field
    /// (NetEase tlyric, QQ trans, Kugou language) — never fabricated.
    /// Returns how many lines got a translation.
    @discardableResult
    func attachTranslations(_ timed: [(startMs: Int, text: String)], to karaoke: inout KaraokeLyricsDto) -> Int {
        let usable = timed.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !usable.isEmpty else { return 0 }
        var pairs: [(delta: Int, line: Int, entry: Int)] = []
        for (lineIndex, line) in karaoke.lines.enumerated() where line.translation == nil {
            for (entryIndex, entry) in usable.enumerated() {
                let delta = abs(entry.startMs - line.startMs)
                if delta <= 2000 {
                    pairs.append((delta, lineIndex, entryIndex))
                }
            }
        }
        pairs.sort { $0.delta < $1.delta }
        var usedLines = Set<Int>()
        var usedEntries = Set<Int>()
        var attached = 0
        for pair in pairs where !usedLines.contains(pair.line) && !usedEntries.contains(pair.entry) {
            usedLines.insert(pair.line)
            usedEntries.insert(pair.entry)
            karaoke.lines[pair.line].translation =
                usable[pair.entry].text.trimmingCharacters(in: .whitespaces)
            attached += 1
        }
        return attached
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
    /// Chinese translation LRC (requested with tv=-1). Was previously
    /// not decoded at all, so the legacy endpoint's translation was
    /// silently dropped.
    var tlyric: NetEaseLrc?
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
    /// Chinese translation LRC, when the song has one.
    var tlyric: NetEaseLrc?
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

    /// Timed translation entries from a tlyric LRC string (empty when
    /// absent/untimed). Credit lines at 0ms are kept; the greedy
    /// unique attach decides what actually lands under a line.
    private static func timedTranslationLines(
        from tlyric: String?,
        parse: (String) -> (lines: [LyricsLineDto], timeSynced: Bool)
    ) -> [(startMs: Int, text: String)] {
        guard let tlyric, !tlyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        let (lines, _) = parse(tlyric)
        return lines.compactMap { line in
            line.offsetMs.map { (startMs: $0, text: line.content) }
        }
    }

    /// Chinese translation lines for a NetEase song id via the legacy
    /// endpoint (tv=-1). Empty when the song has no translation.
    private func directTranslationLines(songId: Int, deadline: Date? = nil) throws -> [(startMs: Int, text: String)] {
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
        let data = try fetchData(from: url, headers: Self.neteaseHeaders, deadline: deadline)
        let response = try JSONDecoder().decode(NetEaseLyricResponse.self, from: data)
        return Self.timedTranslationLines(from: response.tlyric?.lyric, parse: parseLRC)
    }

    /// Translation-only lookup for the supplement pass: search, match
    /// title+artist (same rule as the chain), fetch tlyric. Used when
    /// an earlier provider (Qishui has no translation field) won the
    /// word-timing chain for a foreign song. Empty on any miss.
    func translationLines(title: String, artist: String, deadline: Date?) -> [(startMs: Int, text: String)] {
        let strippedTitle = title.strippedTrackTitle
        for keyword in ["\(strippedTitle) \(artist)", strippedTitle] {
            if let deadline, deadline.timeIntervalSinceNow <= 0 { return [] }
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty,
                  let songs = try? searchSongs(keyword),
                  let song = bestMatch(songs: songs, title: strippedTitle, artist: artist) else {
                continue
            }
            let lines = (try? directTranslationLines(songId: song.id, deadline: deadline)) ?? []
            writeDebugLog("[网易云音乐] translation supplement match '\(song.name)' / '\(song.artistNames)' id=\(song.id) lines=\(lines.count)")
            return lines
        }
        writeDebugLog("[网易云音乐] translation supplement: no match for '\(title)' / '\(artist)'")
        return []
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
        // lv/kv/tv/yv are the client's cached lyric versions; -1 means
        // "send everything". The old 0s told the server translation
        // version 0 was already held, so `tlyric` came back absent
        // and foreign songs never showed a Chinese translation
        // (on-device report 2026-12-12). The legacy endpoint below
        // already used -1.
        guard let params = eapiParams(
                urlPath: "/api/song/lyric/v1",
                object: ["id": songId, "lv": -1, "kv": -1, "tv": -1, "yv": -1, "rv": -1]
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
        let (lines, parsed) = parseYRC(yrc)
        guard var karaoke = parsed, !lines.isEmpty else {
            writeDebugLog("[网易云音乐] YRC for song \(songId) parsed to no word lines")
            throw LyricsError.noSuchSong
        }
        var translation = Self.timedTranslationLines(from: response.tlyric?.lyric, parse: parseLRC)
        if translation.isEmpty {
            // eapi sometimes omits tlyric even with tv=-1; the legacy
            // endpoint is the same data with the translation decoded.
            translation = (try? directTranslationLines(songId: songId)) ?? []
            writeDebugLog("[网易云音乐] tlyric absent in eapi for song \(songId), legacy fallback lines=\(translation.count)")
        }
        if !translation.isEmpty {
            let attached = attachTranslations(translation, to: &karaoke)
            writeDebugLog("[网易云音乐] tlyric for song \(songId): translationLines=\(translation.count) attached=\(attached)/\(karaoke.lines.count)")
        } else {
            writeDebugLog("[网易云音乐] no tlyric for song \(songId)")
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
    /// 整行兜底, Brandy 2026-12-12): NetEase YRC word timing wins,
    /// then Kugou KRC word timing; with no word timing anywhere, the
    /// stash serves ahead of Kugou line lyrics. The stash is
    /// line-timed only — the caller publishes it via lineSynced, no
    /// word timing is synthesized.
    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions, lineFallback: LyricsDto?) throws -> LyricsDto {
        do {
            return try directGetLyrics(query, options: options)
        } catch LyricsError.noSuchSong {
            // Kugou KRC word timing still beats the stash; Kugou
            // applies the stash ahead of its own line lyrics.
            writeDebugLog("[网易云音乐] No NetEase YRC for '\(query.title)' / '\(query.primaryArtist)', falling back to 酷狗音乐 KRC")
            return try KugouLyricsRepository.shared.getLyrics(query, options: options, lineFallback: lineFallback)
        }
    }
}

/// Kugou Music lyrics + cover art. The last provider in the fixed chain;
/// a miss here is a miss overall. Word timing first (Brandy 2026-12-12:
/// 四个逐字): lyric candidates come straight from `krcs.kugou.com/search`
/// (the old song search on `mobilecdn.kugou.com` dies on a CDN
/// certificate mismatch on-device), then `lyrics.kugou.com/download`
/// with fmt=krc gives REAL word timing after the krc1 XOR + zlib
/// decode. Degradation is stepwise and logged: KRC word -> same
/// candidate LRC line -> public Meting line, so the chain never loses
/// its last resort. Manual match keeps using Meting candidates/ids
/// (inherited), which are known to work.
final class KugouLyricsRepository: MetingLyricsRepository {
    static let shared = KugouLyricsRepository()

    private init() {
        super.init(server: .kugou, providerCredit: "酷狗音乐")
    }

    private static let kugouHeaders = [
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
    ]

    /// Playback budget for the whole Kugou stage (candidate search +
    /// KRC download + possible LRC download). The chain's total budget
    /// is 12 s and Qishui/QQ/NetEase already spent part of it; without
    /// a stage cap, two sequential downloads could push the result
    /// past the point where Spotify's own lyrics take over. Downloads
    /// are not capped (no 12 s caller), mirroring the Qishui stage.
    private static let playbackBudget: TimeInterval = 6

    /// One lyric candidate from `krcs.kugou.com/search`. Field names
    /// are parsed defensively (song/singer vs songname/singername,
    /// duration in ms vs seconds): the exact candidate shape is
    /// unconfirmed on-device, so the first candidate's raw keys are
    /// logged for diagnosis.
    private struct KugouCandidate {
        var id: String
        var accessKey: String
        var song: String
        var singer: String
        var durationMs: Int
        var coverURL: String?
    }

    private func stringField(_ item: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = item[key] as? String, !value.isEmpty { return value }
            if let value = item[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private func intField(_ item: [String: Any], _ keys: [String]) -> Int {
        for key in keys {
            if let value = item[key] as? NSNumber { return value.intValue }
            if let value = item[key] as? String, let parsed = Int(value) { return parsed }
        }
        return 0
    }

    /// Lyric candidates straight from krcs, no song hash needed.
    /// Keyword form is "<歌手> - <歌名>" (the shape krcs expects);
    /// no duration is sent — the query carries no track duration, and
    /// candidate duration is only a sorting hint, never a filter.
    private func candidateSearch(_ keyword: String, deadline: Date?) throws -> [KugouCandidate] {
        var components = URLComponents(string: "https://krcs.kugou.com/search")!
        components.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: keyword),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }
        let data = try fetchData(from: url, headers: Self.kugouHeaders, deadline: deadline)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawCandidates = json["candidates"] as? [[String: Any]] else {
            writeDebugLog("[酷狗音乐] krcs search for '\(keyword)' returned \(data.count) bytes, no candidates array")
            throw LyricsError.decodingError
        }
        if let first = rawCandidates.first {
            writeDebugLog("[酷狗音乐] krcs search for '\(keyword)': \(rawCandidates.count) candidates, first keys=\(first.keys.sorted().joined(separator: ","))")
        } else {
            writeDebugLog("[酷狗音乐] krcs search for '\(keyword)': 0 candidates")
        }
        return rawCandidates.compactMap { item in
            guard let id = stringField(item, ["id"]),
                  let accessKey = stringField(item, ["accesskey", "accessKey"]) else {
                return nil
            }
            var durationMs = intField(item, ["duration", "timelength", "timeLength", "length"])
            // Seconds-shaped durations (< 3600) are scaled to ms; a
            // real ms duration is never that small for a full song.
            if durationMs > 0, durationMs < 3600 { durationMs *= 1000 }
            let cover = stringField(item, ["imgurl", "imgUrl", "pic", "cover"])?
                .replacingOccurrences(of: "{size}", with: "400")
            return KugouCandidate(
                id: id,
                accessKey: accessKey,
                song: stringField(item, ["song", "songname", "name", "title"]) ?? "",
                singer: stringField(item, ["singer", "singername", "artist", "author"]) ?? "",
                durationMs: durationMs,
                coverURL: cover
            )
        }
    }

    /// Best candidate: BOTH title and artist must match (exact first),
    /// same rule as every other provider — never a wrong song's lyrics.
    /// Candidate order is kept within each group (krcs ranks by
    /// relevance/duration already).
    private func bestCandidate(
        _ candidates: [KugouCandidate],
        title: String,
        artist: String
    ) -> KugouCandidate? {
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(artist.strippedTrackTitle)
        let normArtistFull = normalizedForMatch(artist)
        func artistMatches(_ candidate: KugouCandidate) -> Bool {
            normalizedForMatch(candidate.singer).containsInsensitive(normArtist)
                || normalizedForMatch(candidate.singer).containsInsensitive(normArtistFull)
        }
        let exact = candidates.filter {
            normalizedForMatch($0.song) == normTitle && artistMatches($0)
        }
        if let first = exact.first { return first }
        let contains = candidates.filter {
            (normalizedForMatch($0.song).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.song)))
                && artistMatches($0)
        }
        return contains.first
    }

    /// Raw lyric payload for one candidate: fmt=krc returns the
    /// encrypted binary, fmt=lrc the plain LRC text, both base64 in
    /// the JSON `content` field.
    private func downloadContent(_ candidate: KugouCandidate, fmt: String, deadline: Date?) throws -> Data {
        var components = URLComponents(string: "https://lyrics.kugou.com/download")!
        components.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: candidate.id),
            URLQueryItem(name: "accesskey", value: candidate.accessKey),
            URLQueryItem(name: "fmt", value: fmt),
            URLQueryItem(name: "charset", value: "utf8"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }
        let data = try fetchData(from: url, headers: Self.kugouHeaders, deadline: deadline)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? String,
              let decoded = Data(base64Encoded: content), !decoded.isEmpty else {
            writeDebugLog("[酷狗音乐] download fmt=\(fmt) for '\(candidate.song)' returned \(data.count) bytes, no content")
            throw LyricsError.noSuchSong
        }
        return decoded
    }

    /// KRC decode: skip the 4-byte `krc1` header, XOR with the fixed
    /// 16-byte key, zlib-inflate, UTF-8 (BOM tolerated). Returns nil
    /// on any failure; the first 16 bytes are logged as hex (never
    /// lyric content) so a format change is diagnosable on-device.
    private func decryptKRC(_ data: Data) -> String? {
        let key: [UInt8] = [
            0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
            0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69,
        ]
        func hexPrefix(_ bytes: [UInt8]) -> String {
            bytes.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        let raw = [UInt8](data)
        guard raw.count > 4, Array(raw.prefix(4)) == Array("krc1".utf8) else {
            writeDebugLog("[酷狗音乐] KRC decrypt failed: bad header, first bytes \(hexPrefix(raw))")
            return nil
        }
        var cipher = Array(raw.dropFirst(4))
        for index in cipher.indices {
            cipher[index] ^= key[index % key.count]
        }
        guard let inflated = Self.inflateZlib(Data(cipher)) else {
            writeDebugLog("[酷狗音乐] KRC decrypt failed: inflate error, first bytes \(hexPrefix(cipher))")
            return nil
        }
        var text = String(data: inflated, encoding: .utf8) ?? ""
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            writeDebugLog("[酷狗音乐] KRC decrypt failed: empty text after inflate")
            return nil
        }
        return text
    }

    /// zlib inflate via the system Compression framework. Apple's
    /// COMPRESSION_ZLIB is raw DEFLATE (no zlib wrapper), so the
    /// 2-byte zlib header and 4-byte Adler tail are stripped when the
    /// header looks like zlib (CM=8); the unstripped stream is tried
    /// as a fallback in case the payload is raw already.
    /// Internal (not private): QrcDecrypt reuses it for QRC payloads.
    static func inflateZlib(_ data: Data) -> Data? {
        var payloads: [Data] = []
        if data.count > 6, data[0] & 0x0F == 8 {
            payloads.append(data.subdata(in: 2..<(data.count - 4)))
        }
        payloads.append(data)
        for payload in payloads {
            if let inflated = inflateRawDeflate(payload) {
                return inflated
            }
        }
        return nil
    }

    private static func inflateRawDeflate(_ data: Data) -> Data? {
        var capacity = max(data.count * 4, 64 * 1024)
        for _ in 0..<6 {
            var destination = Data(count: capacity)
            let written = destination.withUnsafeMutableBytes { destinationBuffer -> Int in
                data.withUnsafeBytes { sourceBuffer -> Int in
                    compression_decode_buffer(
                        destinationBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        capacity,
                        sourceBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        data.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0, written < capacity {
                destination.count = written
                return destination
            }
            // 0 = error or output full; grow and retry. A genuinely
            // corrupt stream keeps returning 0 and falls out nil.
            capacity *= 4
        }
        return nil
    }

    /// Parses KRC text into line DTOs plus a word-timed karaoke DTO,
    /// mirroring parseYRC. KRC word offsets are RELATIVE to the line
    /// start (`<offset,duration,0>word`), unlike YRC's absolute ms.
    /// Header/metadata lines (`[ti:]`, `[language:]`, ...) carry no
    /// `[start,duration]` tag and are skipped. Word timing is REAL —
    /// never averaged from a line duration.
    private func parseKRC(_ content: String) -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto?) {
        let linePattern = #"\[(\d+),(\d+)\]"#
        let wordPattern = #"<(\d+),(\d+),\d+>([^<]*)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern),
              let wordRegex = try? NSRegularExpression(pattern: wordPattern) else {
            return ([], nil)
        }

        var lines: [LyricsLineDto] = []
        var karaokeLines: [KaraokeLineDto] = []
        // Ordinal of each kept line among ALL timed lines in the file.
        // The [language:] translation arrays are indexed by timed
        // line, including empty ones this parser skips — aligning by
        // kept-line index (or requiring equal counts) dropped every
        // translation whenever one timed line was empty.
        var sourceIndices: [Int] = []
        var timedLineCount = 0

        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[") else { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let lineMatch = lineRegex.firstMatch(in: line, range: fullRange),
                  lineMatch.range.location == 0 else { continue }
            let sourceIndex = timedLineCount
            timedLineCount += 1
            let lineStart = Int(nsLine.substring(with: lineMatch.range(at: 1))) ?? 0
            let lineDuration = Int(nsLine.substring(with: lineMatch.range(at: 2))) ?? 0

            var syllables: [KaraokeSyllableDto] = []
            for match in wordRegex.matches(in: line, range: fullRange) {
                let offset = Int(nsLine.substring(with: match.range(at: 1))) ?? 0
                let duration = Int(nsLine.substring(with: match.range(at: 2))) ?? 0
                let text = nsLine.substring(with: match.range(at: 3))
                guard !text.isEmpty else { continue }
                let start = lineStart + offset
                syllables.append(KaraokeSyllableDto(
                    text: text,
                    startMs: start,
                    endMs: max(start + duration, start + 1),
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
            sourceIndices.append(sourceIndex)
        }

        lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
        // Keep sourceIndices paired with their lines through the sort.
        let paired = zip(karaokeLines, sourceIndices).sorted { $0.0.startMs < $1.0.startMs }
        karaokeLines = paired.map { $0.0 }
        sourceIndices = paired.map { $0.1 }
        guard !lines.isEmpty, !karaokeLines.isEmpty else { return ([], nil) }
        // [language:<base64 JSON>] carries translation (type 1) and
        // romanization (type 0) as per-line word arrays, indexed by
        // timed line in the file. Attach by source index; a count
        // mismatch no longer discards everything (empty timed lines
        // the parser skipped used to break the exact-count check),
        // and indices past the array simply get nothing.
        if let translations = Self.krcTranslations(content) {
            var attached = 0
            for index in karaokeLines.indices where sourceIndices[index] < translations.count {
                let text = translations[sourceIndices[index]]
                    .trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    karaokeLines[index].translation = text
                    attached += 1
                }
            }
            writeDebugLog("[酷狗音乐] KRC language translation: entries=\(translations.count) timedLines=\(timedLineCount) attached=\(attached)/\(karaokeLines.count)")
        } else {
            writeDebugLog("[酷狗音乐] KRC has no [language:] translation (timedLines=\(timedLineCount))")
        }
        let karaoke = KaraokeLyricsDto(
            lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "酷狗音乐"
        )
        return (lines, karaoke)
    }

    /// Translation lines from a KRC `[language:]` header: base64 JSON
    /// `{"content":[{"type":1,"lyricContent":[[word,...],...]}]}`
    /// (type 1 = translation, type 0 = romanization). Nil when the
    /// header is absent or shaped differently.
    private static func krcTranslations(_ content: String) -> [String]? {
        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[language:") else { continue }
            let base64 = line.dropFirst("[language:".count).dropLast(line.hasSuffix("]") ? 1 : 0)
            guard let data = Data(base64Encoded: String(base64)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let blocks = json["content"] as? [[String: Any]] else {
                return nil
            }
            for block in blocks {
                // `type` arrives as Int or NSNumber depending on the
                // JSON bridge; lyricContent is per-line word arrays,
                // but flat string arrays are seen in the wild too.
                let type = (block["type"] as? NSNumber)?.intValue ?? block["type"] as? Int
                guard type == 1 else { continue }
                if let lyricContent = block["lyricContent"] as? [[String]] {
                    return lyricContent.map { $0.joined() }
                }
                if let lyricContent = block["lyricContent"] as? [String] {
                    return lyricContent
                }
                if let lyricContent = block["lyricContent"] as? [[Any]] {
                    return lyricContent.map { words in
                        words.compactMap { $0 as? String }.joined()
                    }
                }
            }
            return nil
        }
        return nil
    }

    /// Word-timed KRC for one matched candidate. Throws noSuchSong
    /// when KRC is absent/undecodable/unparseable so the caller can
    /// degrade to line lyrics. Publishes the karaoke DTO.
    private func wordLyrics(
        for candidate: KugouCandidate,
        spotifyTrackId: String,
        deadline: Date?
    ) throws -> LyricsDto {
        let payload = try downloadContent(candidate, fmt: "krc", deadline: deadline)
        guard let text = decryptKRC(payload) else {
            throw LyricsError.noSuchSong
        }
        let (lines, karaoke) = parseKRC(text)
        guard let karaoke, !lines.isEmpty else {
            writeDebugLog("[酷狗音乐] KRC for '\(candidate.song)' parsed to no word lines")
            throw LyricsError.noSuchSong
        }
        var karaokeWithCover = karaoke
        if karaokeWithCover.coverArtURL == nil {
            karaokeWithCover.coverArtURL = candidate.coverURL
        }
        KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaokeWithCover)
        writeDebugLog("[酷狗音乐] KRC word lyrics for '\(candidate.song)' / '\(candidate.singer)' (\(lines.count) lines)")
        return LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "酷狗音乐",
            coverArtURL: candidate.coverURL
        )
    }

    /// Line-timed LRC for one matched candidate (KRC degradation).
    private func lineLyrics(for candidate: KugouCandidate, deadline: Date?) throws -> LyricsDto {
        let payload = try downloadContent(candidate, fmt: "lrc", deadline: deadline)
        guard let text = String(data: payload, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LyricsError.noSuchSong
        }
        let (lines, timeSynced) = parseLRC(text)
        guard !lines.isEmpty else { throw LyricsError.noSuchSong }
        writeDebugLog("[酷狗音乐] LRC line lyrics for '\(candidate.song)' / '\(candidate.singer)' (\(lines.count) lines)")
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "酷狗音乐",
            coverArtURL: candidate.coverURL
        )
    }

    /// Candidate search + match across the two keyword forms.
    /// Returns the matched candidate, or nil when krcs has no
    /// title+artist match. Network/decode failures throw so the
    /// caller can degrade to Meting with a log line.
    private func matchedCandidate(_ query: LyricsSearchQuery, deadline: Date?) throws -> KugouCandidate? {
        let strippedTitle = query.title.strippedTrackTitle
        let keywords = [
            "\(query.primaryArtist) - \(strippedTitle)",
            strippedTitle,
        ]
        for keyword in keywords {
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[酷狗音乐] playback budget \(Self.playbackBudget)s exceeded before krcs search '\(keyword)'")
                throw LyricsError.noSuchSong
            }
            do {
                let candidates = try candidateSearch(keyword, deadline: deadline)
                if let candidate = bestCandidate(candidates, title: strippedTitle, artist: query.primaryArtist) {
                    return candidate
                }
            } catch {
                if LyricsDownloadHTTP.isDownloading { throw error }
                writeDebugLog("[酷狗音乐] krcs search failed for '\(keyword)' (\(error)); trying next keyword form")
            }
        }
        return nil
    }

    override func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        try getLyrics(query, options: options, lineFallback: nil)
    }

    /// Word-first tail of the chain (Brandy 2026-12-12): Kugou KRC
    /// word timing beats the stashed Qishui line lyrics; with no word
    /// timing anywhere the stash serves ahead of Kugou line lyrics;
    /// Meting line is the last resort. Every degradation is logged.
    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions, lineFallback: LyricsDto?) throws -> LyricsDto {
        let deadline = LyricsDownloadHTTP.isDownloading
            ? nil
            : Date().addingTimeInterval(Self.playbackBudget)

        var candidate: KugouCandidate?
        do {
            candidate = try matchedCandidate(query, deadline: deadline)
        } catch {
            if LyricsDownloadHTTP.isDownloading { throw error }
            writeDebugLog("[酷狗音乐] krcs candidate search failed for '\(query.title)' (\(error)); degrading past direct Kugou")
        }

        if let candidate {
            do {
                return try wordLyrics(for: candidate, spotifyTrackId: query.spotifyTrackId, deadline: deadline)
            } catch {
                if LyricsDownloadHTTP.isDownloading { throw error }
                writeDebugLog("[酷狗音乐] KRC word lyrics failed for '\(candidate.song)' (\(error)); degrading to line lyrics")
            }
        }

        if let lineFallback {
            writeDebugLog("[汽水音乐] No word timing from QQ/NetEase/Kugou KRC for '\(query.title)' / '\(query.primaryArtist)'; using stashed Qishui line lyrics as 整行兜底 (\(lineFallback.lines.count) lines) ahead of 酷狗整行")
            return lineFallback
        }

        if let candidate {
            do {
                return try lineLyrics(for: candidate, deadline: deadline)
            } catch {
                if LyricsDownloadHTTP.isDownloading { throw error }
                writeDebugLog("[酷狗音乐] Direct LRC failed for '\(candidate.song)' (\(error)), falling back to Meting")
            }
        } else {
            writeDebugLog("[酷狗音乐] No direct Kugou candidate for '\(query.title)' / '\(query.primaryArtist)', falling back to Meting")
        }
        return try super.getLyrics(query, options: options)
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

/// QQ Music lyrics + cover art. Second in the fixed word-first chain
/// (Qishui -> QQ -> NetEase -> Kugou).
///
/// Search and lyrics go DIRECTLY to QQ from the phone: search via QQ's
/// H5 endpoint (`shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp`), word
/// timing via the musicu `GetPlayLyricInfo` endpoint, whose QRC payload
/// is hex ciphertext decrypted locally by `QrcDecrypt` (QQ's
/// non-standard 3DES; no login, no signature). The cover is QQ's album
/// image (`y.gtimg.cn`). No middleman server.
///
/// Word-first rule (Brandy 2026-12-12, 四个逐字): a QQ hit only counts
/// with real QRC word timing. No match / no QRC / decrypt failure falls
/// through to NetEase YRC (carrying Qishui's stashed line fallback);
/// QQ line-only LRC never counts as a hit in the automatic chain. The
/// manual match still falls back to LRC — explicit user choice wins.
/// `providerCredit` always names the platform that actually supplied
/// the lyrics.
final class QQMusicLyricsRepository: LyricsRepository {
    static let shared = QQMusicLyricsRepository()

    private let neteaseFallback = NetEaseLyricsRepository.shared
    private let meting = MetingLyricsRepository(server: .tencent, providerCredit: "QQ音乐")

    private init() {}

    private static let qqHeaders = [
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        "Referer": "https://y.qq.com/",
    ]

    /// Playback budget for the whole QQ stage (search forms + QRC
    /// fetch). The chain's total budget is 12 s and Qishui already
    /// spent part of it; NetEase/Kugou still need their turn, so QQ
    /// gets ~4 s. Downloads and manual fetches are not capped,
    /// mirroring the Qishui/Kugou stages.
    private static let playbackBudget: TimeInterval = 4

    /// Search QQ directly (`shc.y.qq.com` H5 search, t=0) from the phone.
    /// No Seoul middleman: QQ is a Chinese service and the phone is in
    /// China, so this connects directly where Seoul could not be reached.
    private func searchSongs(_ keyword: String, deadline: Date? = nil) throws -> [QQSong] {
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

        let data = try meting.fetchData(from: url, headers: Self.qqHeaders, deadline: deadline)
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

    /// Integer field from a loosely-typed JSON object (NSNumber,
    /// numeric string or Bool), nil when absent/unparseable.
    private func intField(_ object: [String: Any]?, _ key: String) -> Int? {
        guard let value = object?[key] else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private func hexPrefix(_ bytes: [UInt8]) -> String {
        bytes.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// True when text already looks like QRC (XML wrapper or a timed
    /// word line), as opposed to hex/base64 ciphertext.
    private func looksLikeQrcText(_ text: String) -> Bool {
        if text.contains("LyricContent") || text.contains("<QrcInfos") {
            return true
        }
        return text.range(
            of: #"\[\d+,\d+\][^\n]*\(\d+,\d+\)"#,
            options: .regularExpression
        ) != nil
    }

    /// XML entity unescaping for the LyricContent attribute value.
    /// `&amp;` is replaced last so `&amp;lt;` stays literal `&lt;`.
    private func unescapeXmlEntities(_ text: String) -> String {
        var result = text
        if let regex = try? NSRegularExpression(pattern: #"&#(x[0-9A-Fa-f]+|\d+);"#) {
            let nsResult = result as NSString
            let matches = regex.matches(
                in: result,
                range: NSRange(location: 0, length: nsResult.length)
            )
            for match in matches.reversed() {
                let token = nsResult.substring(with: match.range(at: 1))
                let value: UInt32?
                if token.hasPrefix("x") {
                    value = UInt32(token.dropFirst(), radix: 16)
                } else {
                    value = UInt32(token)
                }
                guard let value, let scalar = UnicodeScalar(value) else { continue }
                result = (result as NSString).replacingCharacters(
                    in: match.range,
                    with: String(scalar)
                )
            }
        }
        return result
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Extracts the QRC text from decrypted XML: `Lyric_1`'s
    /// `LyricContent` attribute first (entity-unescaped), then any
    /// LyricContent attribute, then a CDATA payload, then bare QRC
    /// text. Nil when none of those is present.
    private func extractQrcText(_ text: String) -> String? {
        let patterns = [
            #"<Lyric_1\b[^>]*\bLyricContent="([^"]*)""#,
            #"\bLyricContent="([^"]*)""#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsText = text as NSString
            guard let match = regex.firstMatch(
                in: text,
                range: NSRange(location: 0, length: nsText.length)
            ) else { continue }
            let content = unescapeXmlEntities(nsText.substring(with: match.range(at: 1)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty { return content }
        }
        if let regex = try? NSRegularExpression(
            pattern: #"<!\[CDATA\[(.*?)\]\]>"#,
            options: [.dotMatchesLineSeparators]
        ) {
            let nsText = text as NSString
            if let match = regex.firstMatch(
                in: text,
                range: NSRange(location: 0, length: nsText.length)
            ) {
                let content = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if looksLikeQrcText(content) { return content }
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return looksLikeQrcText(trimmed) ? trimmed : nil
    }

    /// Decodes a musicu `lyric` payload into QRC text. crypt=1 is hex
    /// ciphertext for `QrcDecrypt`; crypt=0 is defended against in
    /// every shape seen in the wild (plain XML/QRC, base64 text,
    /// base64 zlib, or hex despite the flag). Nil when nothing yields
    /// QRC text.
    private func decodeQrcPayload(_ lyric: String, crypt: Int?) -> String? {
        let trimmed = lyric.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if looksLikeQrcText(trimmed) {
            return extractQrcText(trimmed)
        }
        if crypt != 0, let decrypted = QrcDecrypt.decryptHex(trimmed) {
            return extractQrcText(decrypted)
        }
        // Hex despite crypt=0 (flag lying / absent): try decrypt
        // before base64, whose alphabet also accepts hex strings.
        if let cipher = QrcDecrypt.hexDecode(trimmed), cipher.count % 8 == 0,
           let decrypted = QrcDecrypt.decrypt(cipher) {
            return extractQrcText(decrypted)
        }
        if let data = Data(base64Encoded: trimmed), !data.isEmpty {
            if let text = String(data: data, encoding: .utf8),
               looksLikeQrcText(text) {
                return extractQrcText(text)
            }
            if let inflated = KugouLyricsRepository.inflateZlib(data),
               let text = String(data: inflated, encoding: .utf8) {
                return extractQrcText(text)
            }
            if let decrypted = QrcDecrypt.decrypt([UInt8](data)) {
                return extractQrcText(decrypted)
            }
        }
        return nil
    }

    /// QRC text for a QQ songmid via musicu GetPlayLyricInfo
    /// (crypt=1, qrc=1; no login, no signature — verified 2026-12-12).
    /// Throws noSuchSong when QQ has no QRC for the song or the
    /// payload cannot be decrypted/extracted; transport errors
    /// propagate so download callers can retry instead of caching a
    /// fallback.
    private func qrcText(songmid: String, deadline: Date?) throws -> (text: String, translation: [(startMs: Int, text: String)]) {
        let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        let body: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474],
            "req_0": [
                "module": "music.musichallSong.PlayLyricInfo",
                "method": "GetPlayLyricInfo",
                "param": [
                    "crypt": 1,
                    "qrc": 1,
                    "type": 1,
                    "songMid": songmid,
                ] as [String: Any],
            ] as [String: Any],
        ]
        let data = try meting.postJSON(to: url, body: body, deadline: deadline)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let req = json?["req_0"] as? [String: Any]
        let payload = req?["data"] as? [String: Any]
        let crypt = intField(payload, "crypt") ?? intField(req, "crypt")
        let qrc = intField(payload, "qrc") ?? intField(req, "qrc")
        guard let lyric = payload?["lyric"] as? String,
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            writeDebugLog("[QQ音乐] QRC response for songmid=\(songmid): crypt=\(crypt.map(String.init) ?? "nil") qrc=\(qrc.map(String.init) ?? "nil") bytes=\(data.count), no lyric payload")
            throw LyricsError.noSuchSong
        }
        writeDebugLog("[QQ音乐] QRC response for songmid=\(songmid): crypt=\(crypt.map(String.init) ?? "nil") qrc=\(qrc.map(String.init) ?? "nil") lyricChars=\(lyric.count)")
        guard let text = decodeQrcPayload(lyric, crypt: crypt) else {
            let cipher = QrcDecrypt.hexDecode(lyric) ?? Array(lyric.utf8)
            writeDebugLog("[QQ音乐] QRC decrypt/extract failed for songmid=\(songmid): crypt=\(crypt.map(String.init) ?? "nil") qrc=\(qrc.map(String.init) ?? "nil") cipherBytes=\(cipher.count), first bytes \(hexPrefix(cipher))")
            throw LyricsError.noSuchSong
        }
        // Chinese translation rides in the same payload's `trans`
        // field (empty for most Chinese songs). Same encodings as
        // `lyric` are defended against; an undecodable trans simply
        // means no translation lines, never a failed fetch.
        var translation: [(startMs: Int, text: String)] = []
        if let trans = payload?["trans"] as? String,
           !trans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let transText = decodeQrcPayload(trans, crypt: crypt) {
                translation = parseQRC(transText).lines.compactMap { line in
                    line.offsetMs.map { (startMs: $0, text: line.content) }
                }
            }
            if translation.isEmpty {
                // Plain LRC, or base64 LRC (decodeQrcPayload only
                // accepts base64 that yields QRC text, so a base64
                // LRC translation used to fall through both parsers).
                let candidates = [trans,
                                  Data(base64Encoded: trans.trimmingCharacters(in: .whitespacesAndNewlines))
                                      .flatMap { String(data: $0, encoding: .utf8) }].compactMap { $0 }
                for candidate in candidates where translation.isEmpty {
                    let (lrcLines, _) = meting.parseLRC(candidate)
                    translation = lrcLines.compactMap { line in
                        line.offsetMs.map { (startMs: $0, text: line.content) }
                    }
                }
            }
            writeDebugLog("[QQ音乐] trans for songmid=\(songmid): chars=\(trans.count) translationLines=\(translation.count)")
        } else {
            writeDebugLog("[QQ音乐] no trans for songmid=\(songmid) (payload keys=\(payload?.keys.sorted().joined(separator: ",") ?? "nil"))")
        }
        return (text, translation)
    }

    /// Parses QRC text into line DTOs plus a word-timed karaoke DTO,
    /// mirroring NetEase parseYRC. QRC lines are
    /// `[lineStart,lineDuration]word(wordStart,wordDuration)...` with
    /// ABSOLUTE word ms. Word timing is REAL — never averaged from a
    /// line duration.
    private func parseQRC(_ content: String) -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto?) {
        let linePattern = #"\[(\d+),(\d+)\]"#
        let wordPattern = #"(.*?)\((\d+),(\d+)\)"#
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
                // The lazy text group also swallows the line tag on
                // the first match; word text starts after it.
                let textRange = match.range(at: 1)
                let textStart = max(textRange.location, lineMatch.range.length)
                guard textStart < textRange.location + textRange.length else { continue }
                let text = nsLine.substring(with: NSRange(
                    location: textStart,
                    length: textRange.location + textRange.length - textStart
                ))
                guard !text.isEmpty else { continue }
                let start = Int(nsLine.substring(with: match.range(at: 2))) ?? lineStart
                let duration = Int(nsLine.substring(with: match.range(at: 3))) ?? 0
                syllables.append(KaraokeSyllableDto(
                    text: text,
                    startMs: start,
                    endMs: max(start + duration, start + 1),
                    // A trailing space ends the word; otherwise glue
                    // to the next syllable (Chinese lines have no
                    // spaces), same rule as parseYRC/parseKRC.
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
            lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "QQ音乐"
        )
        return (lines, karaoke)
    }

    /// Word-timed QRC lyrics for one QQ song. Publishes the karaoke
    /// DTO for the custom view, cover carried from the album mid.
    /// Throws noSuchSong when the song has no usable QRC.
    private func wordLyrics(
        songmid: String,
        title: String,
        artist: String,
        albumMid: String,
        spotifyTrackId: String,
        deadline: Date?
    ) throws -> LyricsDto {
        let (text, translation) = try qrcText(songmid: songmid, deadline: deadline)
        let (lines, parsed) = parseQRC(text)
        guard var karaoke = parsed, !lines.isEmpty else {
            writeDebugLog("[QQ音乐] QRC for '\(title)' / '\(artist)' (songmid=\(songmid)) parsed to no word lines")
            throw LyricsError.noSuchSong
        }
        if !translation.isEmpty {
            let attached = meting.attachTranslations(translation, to: &karaoke)
            writeDebugLog("[QQ音乐] trans attached=\(attached)/\(karaoke.lines.count) for '\(title)'")
        }
        let cover = coverURL(forAlbumMid: albumMid)
        var karaokeWithCover = karaoke
        if karaokeWithCover.coverArtURL == nil {
            karaokeWithCover.coverArtURL = cover
        }
        if !spotifyTrackId.isEmpty {
            KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaokeWithCover)
        }
        writeDebugLog("[QQ音乐] QRC word lyrics for '\(title)' / '\(artist)' (\(lines.count) lines)")
        return LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "QQ音乐",
            coverArtURL: cover
        )
    }

    /// Translation-only lookup for the supplement pass: search, match
    /// title+artist, fetch the musicu payload and keep only its
    /// `trans` lines. Used when an earlier provider (Qishui has no
    /// translation field) won the word-timing chain for a foreign
    /// song. Empty on any miss.
    func translationLines(title: String, artist: String, deadline: Date?) -> [(startMs: Int, text: String)] {
        let strippedTitle = title.strippedTrackTitle
        for keyword in ["\(strippedTitle) \(artist)", strippedTitle] {
            if let deadline, deadline.timeIntervalSinceNow <= 0 { return [] }
            guard !keyword.trimmingCharacters(in: .whitespaces).isEmpty,
                  let songs = try? searchSongs(keyword, deadline: deadline),
                  let song = bestMatch(songs: songs, title: strippedTitle, artist: artist) else {
                continue
            }
            let lines = (try? qrcText(songmid: song.songmid, deadline: deadline))?.translation ?? []
            writeDebugLog("[QQ音乐] translation supplement match '\(song.name)' / '\(song.singer)' songmid=\(song.songmid) lines=\(lines.count)")
            return lines
        }
        writeDebugLog("[QQ音乐] translation supplement: no match for '\(title)' / '\(artist)'")
        return []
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

    /// Lyrics for a known QQ songmid (used by the manual match
    /// override). QRC word timing first, published for the custom
    /// view; LRC only when the user-picked song has no usable QRC
    /// (manual choice wins, mirroring NetEase lyricsForTrackId). The
    /// stored override carries no album mid, so the cover is nil here
    /// unless a caller passes one.
    func lyricsForSongmid(
        _ songmid: String,
        spotifyTrackId: String = "",
        albumMid: String = ""
    ) throws -> LyricsDto {
        if let dto = try? wordLyrics(
            songmid: songmid,
            title: songmid,
            artist: "",
            albumMid: albumMid,
            spotifyTrackId: spotifyTrackId,
            deadline: nil
        ) {
            return dto
        }
        writeDebugLog("[QQ音乐] Manual match songmid=\(songmid) has no usable QRC, falling back to LRC")
        let (lines, timeSynced) = meting.parseLRC(try directQQLyricsText(songmid: songmid))
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }
        return LyricsDto(
            lines: lines,
            timeSynced: timeSynced,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "QQ音乐",
            coverArtURL: coverURL(forAlbumMid: albumMid)
        )
    }

    /// Search candidates for the manual match UI. QQ serves QRC word
    /// timing for most songs, so candidates sort with the word-timed
    /// group; the manual fetch falls back to LRC when a chosen song
    /// turns out to have no QRC.
    func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let songs = try searchSongs(keyword)
        return songs.map { song in
            ManualMatchCandidate(
                provider: .qqmusic,
                providerTrackId: song.songmid,
                title: song.name,
                artist: song.singer,
                hasWordTiming: true
            )
        }
    }

    /// Automatic-chain QQ stage: search + title/artist match, then
    /// QRC word timing for the matched song. Throws noSuchSong on no
    /// match / no QRC / decrypt failure / stage budget exceeded, so
    /// the caller falls through to NetEase; transport errors during
    /// downloads propagate (retry later instead of caching a
    /// fallback), mirroring the NetEase/Kugou stages.
    private func qqWordLyrics(_ query: LyricsSearchQuery, deadline: Date?) throws -> LyricsDto {
        let strippedTitle = query.title.strippedTrackTitle

        let keywords = [
            "\(strippedTitle) \(query.primaryArtist)",
            strippedTitle,
            query.primaryArtist,
        ]

        var seenKeywords = Set<String>()
        for keyword in keywords {
            let keyword = keyword.trimmingCharacters(in: .whitespaces)
            guard !keyword.isEmpty, seenKeywords.insert(keyword).inserted else { continue }
            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[QQ音乐] playback budget \(Self.playbackBudget)s exceeded before search '\(keyword)'; falling through to 网易云音乐 YRC")
                throw LyricsError.noSuchSong
            }

            var songs: [QQSong]
            do {
                songs = try searchSongs(keyword, deadline: deadline)
            } catch {
                if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                writeDebugLog("[QQ音乐] Direct search failed for '\(keyword)': \(error)")
                continue
            }

            // QQ's search sometimes answers with an empty list and
            // recovers a moment later. Retry once before moving on,
            // when the stage budget still allows it.
            if songs.isEmpty,
               deadline == nil || deadline!.timeIntervalSinceNow > 1.5 {
                Thread.sleep(forTimeInterval: 0.8)
                do {
                    songs = try searchSongs(keyword, deadline: deadline)
                } catch {
                    if LyricsDownloadHTTP.isDownloading, !(error is DecodingError) { throw error }
                    writeDebugLog("[QQ音乐] Direct search retry failed for '\(keyword)': \(error)")
                    continue
                }
            }

            guard let song = bestMatch(songs: songs, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[QQ音乐] playback budget \(Self.playbackBudget)s exceeded before QRC fetch for '\(song.name)'; falling through to 网易云音乐 YRC")
                throw LyricsError.noSuchSong
            }
            // A matched song with no usable QRC ends the QQ stage:
            // QQ line-only lyrics do not count as a hit, NetEase YRC
            // is next (word-first rule).
            return try wordLyrics(
                songmid: song.songmid,
                title: song.name,
                artist: song.singer,
                albumMid: song.albumMid,
                spotifyTrackId: query.spotifyTrackId,
                deadline: deadline
            )
        }

        throw LyricsError.noSuchSong
    }

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        try getLyrics(query, options: options, lineFallback: nil)
    }

    /// QQ QRC word timing wins outright at chain position two. No
    /// match / no QRC / decrypt failure / budget exceeded falls
    /// through to NetEase YRC, carrying Qishui's stashed line-only
    /// fallback untouched so it can still serve ahead of Kugou line
    /// lyrics when no provider has word timing.
    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions, lineFallback: LyricsDto?) throws -> LyricsDto {
        let deadline = LyricsDownloadHTTP.isDownloading
            ? nil
            : Date().addingTimeInterval(Self.playbackBudget)
        do {
            return try qqWordLyrics(query, deadline: deadline)
        } catch {
            if LyricsDownloadHTTP.isDownloading,
               !(error is LyricsError), !(error is DecodingError) {
                throw error
            }
            writeDebugLog("[QQ音乐] No QQ QRC word lyrics for '\(query.title)' / '\(query.primaryArtist)' (\(error)), falling through to 网易云音乐 YRC")
            return try neteaseFallback.getLyrics(query, options: options, lineFallback: lineFallback)
        }
    }
}

/// Translation supplement for foreign songs whose word-timing winner
/// carries no Chinese translation. Qishui sits first in the chain and
/// has no translation field at all, so a foreign song it wins never
/// reached NetEase tlyric / QQ trans — the structural reason the
/// menu's 外文附加翻译 toggle appeared to do nothing (on-device
/// report 2026-12-12). This pass runs AFTER the chain, in the
/// background: it keeps the winning provider's word timing untouched,
/// only merges translation lines from NetEase, then QQ, into the
/// published karaoke DTO and re-publishes it (the store serial bump
/// makes the open view swap same-track lyrics, like manual match).
/// Any failure leaves the main lyrics exactly as they were.
enum TranslationSupplement {
    private static let lock = NSLock()
    private static var inFlight = Set<String>()

    /// Schedules the supplement when it can help: toggle on, karaoke
    /// lyrics published for the track, mostly non-Han text, and
    /// translations missing on most lines. Cheap checks run inline;
    /// the network part is backgrounded with an 8s deadline.
    static func scheduleIfNeeded(trackId: String, title: String, artist: String) {
        guard !trackId.isEmpty, UserDefaults.karaokeOptions.showTranslation,
              let karaoke = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId),
              !karaoke.lines.isEmpty else {
            return
        }
        let translated = karaoke.lines.filter { $0.translation != nil }.count
        guard translated * 4 < karaoke.lines.count else { return }
        let (han, other) = scriptCounts(in: karaoke)
        guard other >= 20, other > han else {
            writeDebugLog("[翻译补查] skip '\(title)': not foreign (han=\(han) other=\(other) translated=\(translated)/\(karaoke.lines.count))")
            return
        }
        lock.lock()
        let inserted = inFlight.insert(trackId).inserted
        lock.unlock()
        guard inserted else { return }
        let provider = karaoke.providerName ?? ""
        writeDebugLog("[翻译补查] start '\(title)' / '\(artist)' provider=\(provider) han=\(han) other=\(other) translated=\(translated)/\(karaoke.lines.count)")
        DispatchQueue.global(qos: .utility).async {
            defer {
                lock.lock()
                inFlight.remove(trackId)
                lock.unlock()
            }
            run(trackId: trackId, title: title, artist: artist, provider: provider)
        }
    }

    private static func run(trackId: String, title: String, artist: String, provider: String) {
        let deadline = Date().addingTimeInterval(8)
        // NetEase tlyric first (most complete for foreign songs),
        // then QQ trans; skip the provider that already won without
        // a translation — re-asking it cannot help.
        var timed: [(startMs: Int, text: String)] = []
        var source = ""
        if provider != "网易云音乐" {
            timed = NetEaseLyricsRepository.shared.translationLines(
                title: title, artist: artist, deadline: deadline)
            source = "网易云音乐"
        }
        if timed.isEmpty, provider != "QQ音乐", deadline.timeIntervalSinceNow > 0 {
            timed = QQMusicLyricsRepository.shared.translationLines(
                title: title, artist: artist, deadline: deadline)
            source = "QQ音乐"
        }
        guard !timed.isEmpty else {
            writeDebugLog("[翻译补查] no translation found for '\(title)' / '\(artist)'")
            return
        }
        // Merge into whatever is published NOW (the track may have
        // been re-fetched or manually re-matched meanwhile); only
        // touch it if it is still the same lyrics shape.
        guard var karaoke = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) else {
            writeDebugLog("[翻译补查] lyrics gone for \(trackId), dropping \(timed.count) lines from \(source)")
            return
        }
        let attacher = MetingLyricsRepository(server: .netease, providerCredit: source)
        let attached = attacher.attachTranslations(timed, to: &karaoke)
        guard attached > 0 else {
            writeDebugLog("[翻译补查] \(source) gave \(timed.count) lines for '\(title)' but none aligned within 2s")
            return
        }
        KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: karaoke)
        writeDebugLog("[翻译补查] merged \(source) translation into '\(title)': attached=\(attached)/\(karaoke.lines.count)")
    }

    /// Han vs other-script letter counts over all lyric lines.
    /// Kana/Hangul/Latin/Cyrillic/Greek/Hebrew/Arabic count as other;
    /// punctuation, digits and spaces count as neither.
    private static func scriptCounts(in karaoke: KaraokeLyricsDto) -> (han: Int, other: Int) {
        var han = 0
        var other = 0
        for line in karaoke.lines {
            for scalar in line.plainText.unicodeScalars {
                switch scalar.value {
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                    han += 1
                case 0x0041...0x005A, 0x0061...0x007A,   // Latin
                     0x00C0...0x024F,                     // Latin extended
                     0x0370...0x03FF,                     // Greek
                     0x0400...0x04FF,                     // Cyrillic
                     0x0590...0x05FF,                     // Hebrew
                     0x0600...0x06FF,                     // Arabic
                     0x3040...0x30FF,                     // Hiragana/Katakana
                     0xAC00...0xD7AF:                     // Hangul
                    other += 1
                default:
                    break
                }
            }
        }
        return (han, other)
    }
}
