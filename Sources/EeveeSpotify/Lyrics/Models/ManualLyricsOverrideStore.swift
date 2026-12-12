import Foundation

/// One manual lyrics match, cached by Spotify track ID. When a song was
/// matched to the wrong lyrics, the user picks the correct one once; the
/// choice is stored here and used directly on the next play, before the
/// automatic chain runs.
struct ManualLyricsOverride: Codable {
    var provider: LyricsSource
    var providerTrackId: String
    var title: String
    var artist: String
}

/// A candidate from a manual search, shown so the user can pick the
/// correct match. Sorted with real word-timed (karaoke) results first.
struct ManualMatchCandidate: Identifiable, Hashable {
    var id: String { "\(provider.rawValue):\(providerTrackId)" }
    var provider: LyricsSource
    var providerTrackId: String
    var title: String
    var artist: String
    /// True when the lyrics carry real word-level timing (Qishui
    /// seo_track). Line-timed-only results (plain LRC) are false.
    var hasWordTiming: Bool
}

/// Persists manual lyrics matches (Spotify track ID -> chosen provider
/// and provider track id) in UserDefaults. The lookup runs BEFORE the
/// automatic provider chain, so a manual correction always wins.
final class ManualLyricsOverrideStore {
    static let shared = ManualLyricsOverrideStore()

    private static let key = "manualLyricsOverrides"
    private var overrides: [String: ManualLyricsOverride] = [:]

    private init() {
        if let data = UserDefaults.container.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([String: ManualLyricsOverride].self, from: data) {
            overrides = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.container.set(data, forKey: Self.key)
        }
    }

    func override(forTrackId trackId: String) -> ManualLyricsOverride? {
        guard !trackId.isEmpty else { return nil }
        return overrides[trackId]
    }

    func setOverride(_ override: ManualLyricsOverride, forTrackId trackId: String) {
        guard !trackId.isEmpty else { return }
        overrides[trackId] = override
        persist()
        writeDebugLog("[Lyrics] manual match saved for \(trackId): \(override.provider.description) / \(override.title) - \(override.artist)")
    }

    func removeOverride(forTrackId trackId: String) {
        guard !trackId.isEmpty else { return }
        overrides.removeValue(forKey: trackId)
        persist()
    }

    /// Fetches lyrics for a stored manual override (no search, no
    /// matching — the user already chose this exact track).
    func fetchOverrideLyrics(_ override: ManualLyricsOverride, spotifyTrackId: String) throws -> LyricsDto {
        switch override.provider {
        case .qishui:
            return try QishuiLyricsRepository.shared.lyricsForTrackId(
                override.providerTrackId, spotifyTrackId: spotifyTrackId
            )
        case .qqmusic:
            return try QQMusicLyricsRepository.shared.lyricsForSongmid(
                override.providerTrackId, spotifyTrackId: spotifyTrackId
            )
        case .netease:
            return try NetEaseLyricsRepository.shared.lyricsForTrackId(
                override.providerTrackId, spotifyTrackId: spotifyTrackId
            )
        case .kugou:
            return try KugouLyricsRepository.shared.lyricsForTrackId(override.providerTrackId)
        case .notReplaced:
            throw LyricsError.invalidSource
        }
    }
}

/// Searches every provider for manual-match candidates. Results are
/// sorted with real word-timed (karaoke) lyrics first, then by the fixed
/// chain order (Qishui -> QQ -> NetEase -> Kugou).
enum ManualLyricsMatcher {
    static func search(title: String, artist: String) -> [ManualMatchCandidate] {
        let keyword = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return [] }
        var candidates: [ManualMatchCandidate] = []
        // Per-source results/errors are logged: a silently swallowed
        // throw here looked exactly like "manual match doesn't work".
        func collect(_ provider: LyricsSource, _ search: () throws -> [ManualMatchCandidate]) {
            do {
                let found = try search()
                writeDebugLog("[Lyrics] manual match candidates \(provider.description): \(found.count)")
                candidates.append(contentsOf: found)
            } catch {
                writeDebugLog("[Lyrics] manual match candidates \(provider.description) failed: \(error)")
            }
        }
        collect(.qishui) { try QishuiLyricsRepository.shared.searchCandidates(keyword: keyword) }
        collect(.qqmusic) { try QQMusicLyricsRepository.shared.searchCandidates(keyword: keyword) }
        collect(.netease) { try NetEaseLyricsRepository.shared.searchCandidates(keyword: keyword) }
        collect(.kugou) { try KugouLyricsRepository.shared.searchCandidates(keyword: keyword) }
        let chainOrder: [LyricsSource] = [.qishui, .qqmusic, .netease, .kugou]
        return candidates.sorted { a, b in
            if a.hasWordTiming != b.hasWordTiming { return a.hasWordTiming }
            let ai = chainOrder.firstIndex(of: a.provider) ?? 99
            let bi = chainOrder.firstIndex(of: b.provider) ?? 99
            if ai != bi { return ai < bi }
            return a.title < b.title
        }
    }
}
