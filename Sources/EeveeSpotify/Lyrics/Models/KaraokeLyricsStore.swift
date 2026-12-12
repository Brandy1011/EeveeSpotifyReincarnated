import Foundation

/// Holds the most recently parsed karaoke (per-syllable) lyrics, keyed by
/// Spotify track ID. A word-timed provider populates this as a side effect
/// whenever it parses a Type=="Syllable" response — it's the bridge between
/// the existing LyricsRepository protocol (which only returns flattened
/// LyricsDto, matching Spotify's native line-only protobuf schema) and the
/// custom karaoke overlay view, which needs the richer per-syllable timing
/// that LyricsDto has nowhere to carry.
///
/// Not persisted, not thread-safety-hardened beyond a simple lock — this is
/// just a same-process handoff between "lyrics were fetched" and "the
/// overlay wants to render them," both of which happen on the main app
/// process during normal playback.
/// Holds the most recently parsed karaoke (per-syllable) lyrics, keyed by
/// Spotify track ID. A word-timed provider populates this as a side effect
/// whenever it parses a Type=="Syllable" response — it's the bridge between
/// the existing LyricsRepository protocol (which only returns flattened
/// LyricsDto, matching Spotify's native line-only protobuf schema) and the
/// custom karaoke overlay view, which needs the richer per-syllable timing
/// that LyricsDto has nowhere to carry.
///
/// Not persisted, not thread-safety-hardened beyond a simple lock — this is
/// just a same-process handoff between "lyrics were fetched" and "the
/// overlay wants to render them," both of which happen on the main app
/// process during normal playback.
final class KaraokeLyricsStore {
    static let shared = KaraokeLyricsStore()

    private let lock = NSLock()
    private var cache: [String: KaraokeLyricsDto] = [:]
    private var order: [String] = []
    private let capacity = 8
    /// Counts `set` calls; `written` keeps the count of each track's last one.
    private var serial = 0
    private var written: [String: Int] = [:]
    /// Key the open custom lyrics view is displaying (real track id, or
    /// the synthetic "nowplaying:…" key when no real id was reported),
    /// plus the stale real id it is ignoring in synthetic mode. Manual
    /// match must save/publish against THIS key: it used to key off the
    /// tracker alone, so after the Now Playing follow (be474ae) a pick
    /// published under the real/stale id while the view read only the
    /// synthetic key — 选择不生效 again.
    private var displayKey: String?
    private var displayStaleTrackId: String?

    private init() {}

    func set(trackId: String, lyrics: KaraokeLyricsDto) {
        guard !trackId.isEmpty else { return }
        lock.lock()
        cache[trackId] = lyrics
        serial += 1
        written[trackId] = serial
        order.removeAll { $0 == trackId }
        order.append(trackId)
        if order.count > capacity {
            let evicted = order.removeFirst()
            cache[evicted] = nil
            written[evicted] = nil
        }
        lock.unlock()
        notify()
    }

    /// Where a provider fetch starts. The track's lyrics stay in place while it runs, so
    /// Spotify asking again for the same song never hides the button in between.
    func mark() -> Int {
        lock.lock(); defer { lock.unlock() }
        return serial
    }

    /// Whether the track's lyrics were set after `mark`.
    func wasSet(trackId: String, since mark: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (written[trackId] ?? 0) > mark
    }

    /// Serial of the track's latest `set` (0 when none). The open lyrics
    /// view compares it against what it last applied, so a manual-match
    /// pick for the SAME playing track swaps the shown lyrics instead of
    /// being ignored until the track changes.
    func writtenSerial(forTrackId trackId: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return written[trackId] ?? 0
    }

    /// Ends a provider fetch: the button shows only lyrics a fetch actually produced, so a
    /// track keeps its entry only if it was set after `mark`.
    func settle(trackId: String, since mark: Int) {
        guard !wasSet(trackId: trackId, since: mark) else { return }
        remove(trackId: trackId)
    }

    /// Drops a track's entry, so a result from an earlier source can never keep the
    /// button alive for a track whose current fetch found nothing.
    func remove(trackId: String) {
        guard !trackId.isEmpty else { return }
        lock.lock()
        let hadEntry = cache.removeValue(forKey: trackId) != nil
        written[trackId] = nil
        order.removeAll { $0 == trackId }
        lock.unlock()
        if hadEntry { notify() }
    }

    func lyrics(forTrackId trackId: String) -> KaraokeLyricsDto? {
        lock.lock()
        defer { lock.unlock() }
        return cache[trackId]
    }

    func clear() {
        lock.lock()
        cache = [:]
        order = []
        written = [:]
        lock.unlock()
        notify()
    }

    func noteDisplayKey(_ key: String?, staleTrackId: String?) {
        lock.lock()
        displayKey = key
        displayStaleTrackId = staleTrackId
        lock.unlock()
    }

    func clearDisplayKey(ifMatches key: String?) {
        lock.lock()
        if displayKey == key {
            displayKey = nil
            displayStaleTrackId = nil
        }
        lock.unlock()
    }

    func currentDisplayKey() -> String? {
        lock.lock(); defer { lock.unlock() }
        return displayKey
    }

    func currentDisplayStaleTrackId() -> String? {
        lock.lock(); defer { lock.unlock() }
        return displayStaleTrackId
    }

    /// Display key only while it still describes the playing song:
    /// the tracker reports it, reports nothing, or is still stuck
    /// on the stale previous-song id the custom view ignored when
    /// it followed Now Playing onto the synthetic key. Once the
    /// tracker reports any other id it has caught up (or moved
    /// on), and the remembered display key must not drag readers
    /// back to an earlier song. The key deliberately survives the
    /// custom view closing: returning to the native player, the
    /// single-line overlay reads lyrics by this key — keyed off
    /// the stale tracker id alone it kept showing the previous
    /// song's line (Brandy 2026-12-12: 自定义视图歌词封面随歌切了，
    /// 回原生单行逐字没切).
    func liveDisplayKey(trackerTrackId: String?) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let displayKey else { return nil }
        if trackerTrackId == nil || trackerTrackId == displayKey
            || trackerTrackId == displayStaleTrackId {
            return displayKey
        }
        return nil
    }

    func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .eeveeKaraokeLyricsChanged, object: nil) }
    }
}
