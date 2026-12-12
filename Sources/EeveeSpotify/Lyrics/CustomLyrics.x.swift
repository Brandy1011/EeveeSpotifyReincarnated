import Orion
import SwiftUI
import MediaPlayer

struct BaseLyricsGroup: HookGroup { }

struct LegacyLyricsGroup: HookGroup { }
struct ModernLyricsGroup: HookGroup { }
struct V91LyricsGroup: HookGroup { }            // 9.1.x-safe subset
struct LyricsErrorHandlingGroup: HookGroup { }  // not activated on 9.1.x
struct LyricsAvailabilityGroup: HookGroup { }   // 9.1.x+: has_lyrics forcing only (CustomLyrics+AllTracksLyrics)

var lyricsState = LyricsLoadingState()

// MARK: - In-flight fetch coalescing
// Prefetch and the real playback request used to run the whole provider
// chain twice for the same track: prefetchingTrackId only deduped
// prefetch-vs-prefetch, so a playback request arriving while a prefetch
// was still in flight started a second chain (on-device log 2026-12-12:
// Qishui searched 15x per chain, twice). Concurrent callers for the same
// track now share one fetch: the first caller leads, the rest wait for
// its result (or its error).
private final class InFlightLyricsFetch {
    private let condition = NSCondition()
    private var result: Result<Lyrics, Error>?

    func finish(_ result: Result<Lyrics, Error>) {
        condition.lock()
        self.result = result
        condition.broadcast()
        condition.unlock()
    }

    func waitForResult() throws -> Lyrics {
        condition.lock()
        while result == nil {
            condition.wait()
        }
        let finished = result!
        condition.unlock()
        return try finished.get()
    }
}

private let inFlightLyricsLock = NSLock()
private var inFlightLyricsFetches: [String: InFlightLyricsFetch] = [:]

/// Coalescing entry point: one chain run per track at a time.
private func loadCustomLyricsForTrackId(_ trackId: String) throws -> Lyrics {
    inFlightLyricsLock.lock()
    if let existing = inFlightLyricsFetches[trackId] {
        inFlightLyricsLock.unlock()
        writeDebugLog("[Lyrics] \(trackId): coalesced with in-flight fetch (prefetch/playback dedup)")
        return try existing.waitForResult()
    }
    let fetch = InFlightLyricsFetch()
    inFlightLyricsFetches[trackId] = fetch
    inFlightLyricsLock.unlock()

    do {
        let lyrics = try loadCustomLyricsForTrackIdUncoalesced(trackId)
        fetch.finish(.success(lyrics))
        inFlightLyricsLock.lock()
        if inFlightLyricsFetches[trackId] === fetch {
            inFlightLyricsFetches[trackId] = nil
        }
        inFlightLyricsLock.unlock()
        return lyrics
    } catch {
        fetch.finish(.failure(error))
        inFlightLyricsLock.lock()
        if inFlightLyricsFetches[trackId] === fetch {
            inFlightLyricsFetches[trackId] = nil
        }
        inFlightLyricsLock.unlock()
        throw error
    }
}


// Overload for 9.1.6 where we only have track ID from URL.
// The actual chain run; callers go through the coalescing wrapper above.
private func loadCustomLyricsForTrackIdUncoalesced(_ trackId: String) throws -> Lyrics {

    // Fixed automatic chain (Qishui -> QQ -> NetEase -> Kugou); the source
    // picker is removed. Only the on/off toggle (notReplaced) still applies.
    let replacementEnabled = UserDefaults.lyricsSource.isReplacingLyrics

    var currentTitle: String? = nil
    var currentArtist: String? = nil
    var hasMetadata = false
    // Which resolution step produced the metadata, and what the player
    // observer last reported as the playing track. Both are recorded in the
    // success log: a title/artist pair is only as trustworthy as the step
    // that supplied it, and the misattribution fixed below was only visible
    // in hindsight because neither was logged.
    var metadataStep = "none"
    let reportedTrackId = KaraokePlaybackTracker.shared.playerReportedTrackId()

    let needsMetadata = replacementEnabled

    // 1. Use cached metadata if it's for the same track
    if capturedTrackId == trackId, let title = capturedTrackTitle, let artist = capturedArtistName {
        currentTitle = title
        currentArtist = artist
        hasMetadata = true
        metadataStep = "captured"
    }

    // 2. Try statefulPlayer (most reliable on modern Spotify)
    if !hasMetadata {
        if let player = statefulPlayer,
           let track = player.currentTrack() {
            let currentId = track.URI().spt_trackIdentifier()

            if currentId == trackId {
                currentTitle = track.trackTitle()
                currentArtist = track.artistName()
                hasMetadata = true
                metadataStep = "statefulPlayer"
                capturedTrackId = trackId
                capturedTrackTitle = currentTitle
                capturedArtistName = currentArtist
            }
        }
    }

    // 3. MPNowPlayingInfoCenter — must be read on the main thread.
    // It always describes the playing track, so it must not be used for another track
    // (Spotify also loads lyrics for tracks that aren't playing yet).
    // Adoption therefore requires a *positive* ID match: the player observer
    // must have reported this request's track as the playing one. Treating a
    // missing report (nil) as a match filed the playing track's lyrics under
    // whatever other track ID was being requested (and poisoned the capture
    // with that pairing), so nil is now a non-match and resolution falls
    // through to the ID-keyed Web API step instead.
    let nowPlayingIsThisTrack = reportedTrackId == trackId
    if !hasMetadata && nowPlayingIsThisTrack {
        var npTitle: String? = nil
        var npArtist: String? = nil
        if Thread.isMainThread {
            npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
            npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
        } else {
            DispatchQueue.main.sync {
                npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
            }
        }
        if let title = npTitle, let artist = npArtist, !title.isEmpty, !artist.isEmpty {
            currentTitle = title
            currentArtist = artist
            hasMetadata = true
            metadataStep = "nowPlaying"
            // Only reached on a confirmed ID match (see the guard above), so
            // this pairing is safe to promote into the capture.
            capturedTrackId = trackId
            capturedTrackTitle = title
            capturedArtistName = artist
        }
    }

    // 4. Spotify Web API fallback using captured Bearer token
    if !hasMetadata, let token = spotifyAccessToken {
        if let info = fetchTrackDetails(trackId: trackId, token: token) {
            currentTitle = info.title
            currentArtist = info.artist
            hasMetadata = true
            metadataStep = "webAPI"
            capturedTrackId = trackId
            capturedTrackTitle = currentTitle
            capturedArtistName = currentArtist
        }
    }

    if needsMetadata && !hasMetadata {
        writeDebugLog("[Lyrics] \(trackId): no title/artist for automatic chain, cannot search (reportedId=\(reportedTrackId ?? "nil"))")
        throw LyricsError.noSuchSong
    }

    let searchQuery = LyricsSearchQuery(
        title: currentTitle ?? "",
        primaryArtist: currentArtist ?? "",
        spotifyTrackId: trackId
    )
    
    let options = UserDefaults.lyricsOptions

    guard replacementEnabled else {
        throw LyricsError.invalidSource
    }

    let lyricsDto: LyricsDto

    lyricsState = LyricsLoadingState()

    // The custom lyrics button shows only lyrics this fetch produced; whatever it had
    // stays until the fetch ends, so asking again for the same song never hides it.
    let karaokeMark = KaraokeLyricsStore.shared.mark()
    defer { KaraokeLyricsStore.shared.settle(trackId: searchQuery.spotifyTrackId, since: karaokeMark) }

    // Manual override first: a user-picked match for this track wins over
    // the automatic chain. A stale override falls through to the chain.
    // The chain head is Qishui; QQ -> NetEase -> Kugou are fallbacks inside
    // the repositories.
    do {
        lyricsDto = try {
            if let manual = ManualLyricsOverrideStore.shared.override(forTrackId: trackId) {
                do {
                    let dto = try ManualLyricsOverrideStore.shared.fetchOverrideLyrics(manual, spotifyTrackId: trackId)
                    writeDebugLog("[Lyrics] \(trackId): manual match (\(manual.provider.description))")
                    return dto
                } catch {
                    writeDebugLog("[Lyrics] manual match for \(trackId) failed (\(error)), falling back to automatic chain")
                }
            }
            return try QishuiLyricsRepository.shared.getLyrics(searchQuery, options: options)
        }()
    }
    catch let error {
        if let lyricsError = error as? LyricsError {
            lyricsState.fallbackError = lyricsError
        } else {
            lyricsState.fallbackError = .unknownError
        }
        SelectedProviderFailure.shared.record(trackId: searchQuery.spotifyTrackId, error: lyricsState.fallbackError)
        throw error
    }

    // The provider that actually supplied the lyrics (from the chain or
    // the manual override) labels the result.
    let source = LyricsSource.fromProviderCredit(lyricsDto.providerCredit)
    
    lyricsState.isEmpty = lyricsDto.lines.isEmpty
    
    lyricsState.wasRomanized = lyricsDto.romanization == .romanized
        || (lyricsDto.romanization == .canBeRomanized && UserDefaults.lyricsOptions.romanization)
    
    lyricsState.loadedSuccessfully = true

    writeDebugLog("[Lyrics] \(trackId): \(source.description), \(lyricsDto.lines.count) lines, synced=\(lyricsDto.timeSynced), metadata=\(metadataStep), reportedId=\(reportedTrackId ?? "nil")")
    publishLineSyncedKaraokeLyrics(lyricsDto, trackId: searchQuery.spotifyTrackId, source: source, since: karaokeMark)
    // Foreign song whose winner has no translation (Qishui first in
    // the chain, no translation field): merge NetEase/QQ translation
    // in the background without touching word timing.
    TranslationSupplement.scheduleIfNeeded(
        trackId: searchQuery.spotifyTrackId, title: searchQuery.title, artist: searchQuery.primaryArtist)
    savePlaybackLyrics(trackId: searchQuery.spotifyTrackId, dto: lyricsDto, source: source)

    let lyrics = Lyrics.with {
        $0.data = lyricsDto.toSpotifyLyricsData(source: source.description)
    }

    return lyrics
}

/// Feeds the custom lyrics view for sources that only have line-level timing.
/// Spicy Lyrics publishes its own (word/syllable) data while parsing, so what it
/// set during this fetch is never overwritten.
private func publishLineSyncedKaraokeLyrics(_ dto: LyricsDto, trackId: String, source: LyricsSource, since mark: Int) {
    guard source.supportsCustomLyricsView, !trackId.isEmpty,
          !KaraokeLyricsStore.shared.wasSet(trackId: trackId, since: mark) else { return }
    guard let karaoke = KaraokeLyricsDto.lineSynced(from: dto, providerName: source.description) else { return }
    KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: karaoke)
}

private func loadCustomLyricsForCurrentTrack() throws -> Lyrics {
    
    guard
        let track = statefulPlayer?.currentTrack() ??
                    nowPlayingScrollViewController?.loadedTrack
        else {
            throw LyricsError.noCurrentTrack
        }
    
    let trackTitle = track.trackTitle()
    let artistName = track.artistName()

    let searchQuery = LyricsSearchQuery(
        title: trackTitle,
        primaryArtist: artistName,
        spotifyTrackId: track.trackIdentifier
    )
    
    let options = UserDefaults.lyricsOptions

    guard UserDefaults.lyricsSource.isReplacingLyrics else {
        throw LyricsError.invalidSource
    }

    let lyricsDto: LyricsDto

    lyricsState = LyricsLoadingState()

    // The custom lyrics button shows only lyrics this fetch produced; whatever it had
    // stays until the fetch ends, so asking again for the same song never hides it.
    let karaokeMark = KaraokeLyricsStore.shared.mark()
    defer { KaraokeLyricsStore.shared.settle(trackId: searchQuery.spotifyTrackId, since: karaokeMark) }

    // Manual override first, then the fixed chain (Qishui -> QQ -> NetEase -> Kugou).
    do {
        lyricsDto = try {
            if let manual = ManualLyricsOverrideStore.shared.override(forTrackId: searchQuery.spotifyTrackId) {
                do {
                    let dto = try ManualLyricsOverrideStore.shared.fetchOverrideLyrics(manual, spotifyTrackId: searchQuery.spotifyTrackId)
                    writeDebugLog("[Lyrics] \(searchQuery.spotifyTrackId): manual match (\(manual.provider.description))")
                    return dto
                } catch {
                    writeDebugLog("[Lyrics] manual match for \(searchQuery.spotifyTrackId) failed (\(error)), falling back to automatic chain")
                }
            }
            return try QishuiLyricsRepository.shared.getLyrics(searchQuery, options: options)
        }()
    }
    catch let error {
        if let error = error as? LyricsError {
            lyricsState.fallbackError = error
        }
        else {
            lyricsState.fallbackError = .unknownError
        }

        throw error
    }

    // The provider that actually supplied the lyrics labels the result.
    let source = LyricsSource.fromProviderCredit(lyricsDto.providerCredit)
    
    lyricsState.isEmpty = lyricsDto.lines.isEmpty
    
    lyricsState.wasRomanized = lyricsDto.romanization == .romanized
        || (lyricsDto.romanization == .canBeRomanized && UserDefaults.lyricsOptions.romanization)
    
    lyricsState.loadedSuccessfully = true

    publishLineSyncedKaraokeLyrics(lyricsDto, trackId: searchQuery.spotifyTrackId, source: source, since: karaokeMark)
    TranslationSupplement.scheduleIfNeeded(
        trackId: searchQuery.spotifyTrackId, title: searchQuery.title, artist: searchQuery.primaryArtist)

    let lyrics = Lyrics.with {
        $0.data = lyricsDto.toSpotifyLyricsData(source: source.description)
    }
    
    return lyrics
}

/// Extracts the Spotify track ID from a `/color-lyrics/v2/track/{trackId}` URL path.
/// Returns nil if the path doesn't match the expected format.
func extractTrackId(from path: String) -> String? {
    guard let range = path.range(of: #"/track/([a-zA-Z0-9]+)"#, options: .regularExpression) else {
        return nil
    }
    let trackId = String(path[range].split(separator: "/").last ?? "")
    return trackId.isEmpty ? nil : trackId
}

// MARK: - Lyrics prefetch
// Holds the result of the most recently completed prefetch. It's consumed (and
// cleared) by the next getLyricsDataForCurrentTrack call for the same track. If
// the real request arrives before prefetch finishes, or is for a different
// track, the prefetch result is simply ignored — this is a best-effort handoff,
// not a general cache.
private struct PrefetchedLyrics {
    let trackId: String
    let source: LyricsSource
    let data: Data
}
private var prefetchedResult: PrefetchedLyrics?

// Track ID currently being prefetched, to avoid duplicate background fetches.
private var prefetchingTrackId: String?

/// Drops everything remembered from the previous provider. Call when the lyrics
/// source changes so the next visit to any track fetches from the new one.
func invalidateLyricsForSourceChange() {
    prefetchedResult = nil
    prefetchingTrackId = nil
    KaraokeLyricsStore.shared.clear()
    writeDebugLog("[Lyrics] provider changed — cleared prefetch and custom lyrics view caches")
}

/// Kicks off a background lyrics fetch for `trackId` so the result is ready
/// before Spotify fires its `/color-lyrics/v2` request.
/// Safe to call multiple times — duplicate calls for the same track are ignored.
func prefetchLyricsIfNeeded(trackId: String) {
    // Fixed chain: only the on/off toggle matters now.
    guard UserDefaults.lyricsSource.isReplacingLyrics else { return }
    // Already have a result waiting, or already fetching — nothing to do.
    if prefetchedResult?.trackId == trackId { return }
    if prefetchingTrackId == trackId { return }

    prefetchingTrackId = trackId
    writeDebugLog("[Lyrics] prefetch start for \(trackId)")

    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            if prefetchingTrackId == trackId {
                prefetchingTrackId = nil
            }
        }
        do {
            var lyrics = try loadCustomLyricsForTrackId(trackId)

            // Apply color so the prefetched payload is fully valid on its own.
            // Mirrors the logic in getLyricsDataForCurrentTrack; prefetch has no
            // access to Spotify's original lyrics object, so displayOriginalColors
            // can't be honored here — falls back to the static/bg/gray logic.
            let lyricsColorsSettings = UserDefaults.lyricsColors
            if !lyricsColorsSettings.displayOriginalColors {
                let color: Color
                if lyricsColorsSettings.useStaticColor {
                    color = Color(hex: lyricsColorsSettings.staticColor)
                } else if let uiColor = backgroundViewModel?.color() {
                    color = Color(uiColor).normalized(lyricsColorsSettings.normalizationFactor)
                } else {
                    color = Color.gray
                }
                lyrics.colors = LyricsColors.with {
                    $0.backgroundColor = color.uInt32
                    $0.lineColor = Color.black.uInt32
                    $0.activeLineColor = Color.white.uInt32
                }
            }

            // Lyrics replacement may have been switched off while this was in flight.
            guard UserDefaults.lyricsSource.isReplacingLyrics else {
                writeDebugLog("[Lyrics] prefetch for \(trackId) discarded: lyrics replacement switched off")
                KaraokeLyricsStore.shared.remove(trackId: trackId)
                return
            }

            if let data = try? lyrics.serializedData() {
                prefetchedResult = PrefetchedLyrics(trackId: trackId, source: .defaultSource, data: data)
                writeDebugLog("[Lyrics] prefetch complete for \(trackId)")
            }
        } catch {
            writeDebugLog("[Lyrics] prefetch failed for \(trackId): \(error)")
        }
    }
}

// Store keys with a Now Playing title/artist fetch in flight, so the
// custom view's 2s retry doesn't stack duplicate chain runs.
private let nowPlayingFetchLock = NSLock()
private var nowPlayingFetchesInFlight: Set<String> = []

/// Runs the automatic chain (Qishui -> QQ -> NetEase -> Kugou) on an
/// explicit title/artist and publishes the result to KaraokeLyricsStore
/// under `storeKey`. For the custom lyrics view following a track
/// change it detected via MPNowPlayingInfoCenter when neither the
/// player observer nor statefulPlayer reported the new track id
/// (redesign-94: header moved to the next song, cover/lyrics didn't).
/// The id-keyed fetch can't serve this: its metadata resolution
/// rightly refuses Now Playing metadata for an unconfirmed id, and a
/// synthetic key is not a Spotify id the Web API could resolve.
/// A manual-match override saved under `storeKey` (the display key)
/// wins over the chain here too — previously this path ignored
/// overrides entirely, so a pick made while the view was on the
/// synthetic key never showed. Nothing is saved to the offline store
/// under a synthetic key. `force` bypasses the in-flight dedupe
/// (manual-match clear re-running the chain on purpose).
func fetchLyricsForNowPlaying(title: String, artist: String, storeKey: String,
                              force: Bool = false,
                              completion: ((Bool) -> Void)? = nil) {
    guard UserDefaults.lyricsSource.isReplacingLyrics,
          !title.isEmpty, !artist.isEmpty, !storeKey.isEmpty else {
        if let completion { DispatchQueue.main.async { completion(false) } }
        return
    }
    nowPlayingFetchLock.lock()
    guard force || !nowPlayingFetchesInFlight.contains(storeKey) else {
        nowPlayingFetchLock.unlock()
        writeDebugLog("[Lyrics] nowplaying fetch already in flight for \(title) / \(artist) (key \(storeKey))")
        if let completion { DispatchQueue.main.async { completion(false) } }
        return
    }
    nowPlayingFetchesInFlight.insert(storeKey)
    nowPlayingFetchLock.unlock()

    writeDebugLog("[Lyrics] nowplaying fetch triggered: \(title) / \(artist) (key \(storeKey), force=\(force))")
    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            nowPlayingFetchLock.lock()
            nowPlayingFetchesInFlight.remove(storeKey)
            nowPlayingFetchLock.unlock()
        }
        let searchQuery = LyricsSearchQuery(title: title, primaryArtist: artist, spotifyTrackId: storeKey)
        let karaokeMark = KaraokeLyricsStore.shared.mark()
        defer { KaraokeLyricsStore.shared.settle(trackId: storeKey, since: karaokeMark) }
        do {
            let lyricsDto: LyricsDto
            if let manual = ManualLyricsOverrideStore.shared.override(forTrackId: storeKey),
               let dto = try? ManualLyricsOverrideStore.shared.fetchOverrideLyrics(manual, spotifyTrackId: storeKey) {
                writeDebugLog("[Lyrics] \(storeKey): manual match (\(manual.provider.description)) via nowplaying fetch")
                lyricsDto = dto
            } else {
                lyricsDto = try QishuiLyricsRepository.shared.getLyrics(searchQuery, options: UserDefaults.lyricsOptions)
            }
            let source = LyricsSource.fromProviderCredit(lyricsDto.providerCredit)
            // Word-timed providers publish to the store during the
            // fetch; line-only results need the line-synced publish.
            publishLineSyncedKaraokeLyrics(lyricsDto, trackId: storeKey, source: source, since: karaokeMark)
            TranslationSupplement.scheduleIfNeeded(trackId: storeKey, title: title, artist: artist)
            let karaoke = KaraokeLyricsStore.shared.lyrics(forTrackId: storeKey)
            writeDebugLog("[Lyrics] nowplaying fetch complete: \(title) / \(artist), \(source.description), \(lyricsDto.lines.count) lines, karaoke lines=\(karaoke?.lines.count ?? 0) (key \(storeKey))")
            if let completion { DispatchQueue.main.async { completion(karaoke != nil) } }
        } catch {
            writeDebugLog("[Lyrics] nowplaying fetch failed: \(title) / \(artist): \(error) (key \(storeKey))")
            if let completion { DispatchQueue.main.async { completion(false) } }
        }
    }
}

/// Every store key a manual-match result must be published under so
/// the open view refreshes immediately: the pick key, the view's
/// display key (synthetic Now Playing key included), and the tracker
/// real id — minus the stale previous-song id the view is ignoring.
private func manualMatchPublishKeys(pickKey: String) -> [String] {
    let reported = KaraokePlaybackTracker.shared.currentTrackId()
    let displayKey = KaraokeLyricsStore.shared.liveDisplayKey(trackerTrackId: reported)
    let stale = KaraokeLyricsStore.shared.currentDisplayStaleTrackId()
    var keys: [String] = []
    for key in [pickKey, displayKey, reported] {
        if let key, !key.isEmpty, key != stale, !keys.contains(key) {
            keys.append(key)
        }
    }
    return keys
}

/// Copy the karaoke entry published under `primary` to every other
/// publish key (serial bump per key, so the view's same-track serial
/// check swaps the shown lyrics). Returns the entry, if any.
private func publishKaraokeToManualMatchKeys(primary: String, keys: [String]) -> KaraokeLyricsDto? {
    guard let karaoke = KaraokeLyricsStore.shared.lyrics(forTrackId: primary) else { return nil }
    for key in keys where key != primary {
        KaraokeLyricsStore.shared.set(trackId: key, lyrics: karaoke)
    }
    writeDebugLog("[Lyrics] manual match published: pick=\(primary) keys=\(keys) lines=\(karaoke.lines.count) provider=\(karaoke.providerName ?? "nil")")
    return karaoke
}

/// Manual-match pick/clear: fetch and publish NOW under every live
/// key (display/synthetic + real id), instead of only persisting the
/// override and waiting for Spotify to ask again (it caches lyrics
/// per track, so the pick appeared to do nothing — on-device report
/// 2026-12-12; recurred after be474ae when the view displayed the
/// synthetic Now Playing key while the pick published under the
/// tracker id). A pick fetches the override directly (no metadata
/// resolution to fail); a clear re-runs the automatic chain — via
/// the Now Playing title/artist when the display key is synthetic,
/// since the id-keyed fetch can't resolve a synthetic key.
/// Completion runs on the main queue with whether lyrics were
/// published to the display key.
func forceRefreshLyricsAfterManualMatch(trackId: String, title: String = "", artist: String = "",
                                        completion: @escaping (Bool) -> Void) {
    guard !trackId.isEmpty else {
        DispatchQueue.main.async { completion(false) }
        return
    }
    let keys = manualMatchPublishKeys(pickKey: trackId)
    // Any prefetched payload for these keys predates the pick.
    if let prefetched = prefetchedResult, keys.contains(prefetched.trackId) {
        prefetchedResult = nil
    }
    let override = keys.lazy.compactMap {
        ManualLyricsOverrideStore.shared.override(forTrackId: $0)
    }.first
    writeDebugLog("[Lyrics] manual match change: pick=\(trackId) publish keys=\(keys) override=\(override?.provider.description ?? "none (clear)")")
    DispatchQueue.global(qos: .userInitiated).async {
        if let manual = override {
            // Pick: direct override fetch first. Word-timed providers
            // publish under trackId during the fetch; line-only picks
            // need the line-synced publish. Then copy to every key.
            let karaokeMark = KaraokeLyricsStore.shared.mark()
            do {
                let dto = try ManualLyricsOverrideStore.shared.fetchOverrideLyrics(manual, spotifyTrackId: trackId)
                let source = LyricsSource.fromProviderCredit(dto.providerCredit)
                if !KaraokeLyricsStore.shared.wasSet(trackId: trackId, since: karaokeMark),
                   let karaoke = KaraokeLyricsDto.lineSynced(from: dto, providerName: source.description) {
                    KaraokeLyricsStore.shared.set(trackId: trackId, lyrics: karaoke)
                }
                // Native lyrics payload for the next Spotify request,
                // when the pick key is a real track id.
                if !trackId.hasPrefix("nowplaying:") {
                    let lyrics = Lyrics.with {
                        $0.data = dto.toSpotifyLyricsData(source: source.description)
                    }
                    if let data = try? lyrics.serializedData() {
                        prefetchedResult = PrefetchedLyrics(trackId: trackId, source: .defaultSource, data: data)
                    }
                }
                let karaoke = publishKaraokeToManualMatchKeys(primary: trackId, keys: keys)
                writeDebugLog("[Lyrics] manual match applied for \(trackId): karaoke lines=\(karaoke?.lines.count ?? 0) provider=\(karaoke?.providerName ?? "nil")")
                DispatchQueue.main.async { completion(karaoke != nil) }
                return
            } catch {
                writeDebugLog("[Lyrics] manual match direct override fetch failed for \(trackId): \(error), falling back to full refresh")
            }
        }
        // Clear (or direct fetch failed): re-run the automatic chain.
        if trackId.hasPrefix("nowplaying:") {
            fetchLyricsForNowPlaying(title: title, artist: artist, storeKey: trackId, force: true) { applied in
                DispatchQueue.global(qos: .userInitiated).async {
                    let karaoke = publishKaraokeToManualMatchKeys(primary: trackId, keys: keys)
                    DispatchQueue.main.async { completion(applied && karaoke != nil) }
                }
            }
            return
        }
        do {
            let lyrics = try loadCustomLyricsForTrackId(trackId)
            if let data = try? lyrics.serializedData() {
                prefetchedResult = PrefetchedLyrics(trackId: trackId, source: .defaultSource, data: data)
            }
            let karaoke = publishKaraokeToManualMatchKeys(primary: trackId, keys: keys)
            writeDebugLog("[Lyrics] manual match applied for \(trackId): karaoke lines=\(karaoke?.lines.count ?? 0) provider=\(karaoke?.providerName ?? "nil")")
            DispatchQueue.main.async { completion(karaoke != nil) }
        } catch {
            writeDebugLog("[Lyrics] manual match force-refresh failed for \(trackId): \(error)")
            DispatchQueue.main.async { completion(false) }
        }
    }
}

/// Returns a serialized empty `Lyrics` protobuf payload.
/// Used as a fallback when every lyrics source (including Genius fallback) fails,
/// so we show "no lyrics" instead of leaking Spotify's own response.
func emptyLyricsData(originalLyrics: Lyrics? = nil) -> Data? {
    let emptyDto = LyricsDto(lines: [], timeSynced: false, romanization: .original, translation: nil)
    var lyrics = Lyrics.with {
        $0.data = emptyDto.toSpotifyLyricsData(source: "")
    }
    if let originalLyrics = originalLyrics {
        lyrics.colors = originalLyrics.colors
    }
    return try? lyrics.serializedData()
}

func getLyricsDataForCurrentTrack(_ originalPath: String, originalLyrics: Lyrics? = nil) throws -> Data {
    
    // track id from URL path; player objects are nil on 9.1.6
    // path: /color-lyrics/v2/track/{trackId}
    guard let trackIdentifier = extractTrackId(from: originalPath), !trackIdentifier.isEmpty else {
        throw LyricsError.noCurrentTrack
    }

    // The current-track signal until the player observer reports one.
    KaraokePlaybackTracker.shared.updateTrackIdFromLyricsFetch(trackIdentifier)

    if capturedTrackId != trackIdentifier {
        capturedTrackTitle = nil
        capturedArtistName = nil
        capturedTrackId = nil
    }

    // Use a prefetched result if one finished in time for this track.
    // Note: if displayOriginalColors is on, the prefetched payload won't carry
    // Spotify's true original colors (prefetch has no access to `originalLyrics`),
    // so it falls back to static/bg/gray coloring in that case — see the caveat
    // in prefetchLyricsIfNeeded.
    if let prefetched = prefetchedResult, prefetched.trackId == trackIdentifier,
       UserDefaults.lyricsSource.isReplacingLyrics {
        prefetchedResult = nil
        writeDebugLog("[Lyrics] using prefetched result for \(trackIdentifier)")
        return prefetched.data
    }

    // Bounded wait around the synchronous fallback fetch, specifically
    // because a track stuck "queued" (503) on SpicyLyrics has a retry loop
    // (performQuery) that can legitimately run for up to ~26s — and this
    // function runs on whatever thread Spotify itself calls it from, not a
    // background one. Without a bound, skipping through several
    // back-to-back queued tracks could each block that thread for a long
    // stretch, one after another. This is the leading theory for lyrics
    // "breaking" after rapid skipping and needing an app restart to
    // recover — a real, reachable blocking path — though I don't have a
    // direct log capture of that exact failure to confirm the mechanism
    // beyond this.
    //
    // The underlying fetch keeps running in the background past the
    // timeout — its result still reaches KaraokeLyricsStore (and, via
    // whatever the next prefetch/fetch for the same track does,
    // prefetchedResult) through loadCustomLyricsForTrackId itself; only
    // THIS caller stops waiting on it. A slow fetch isn't wasted, it's just
    // no longer something Spotify's own thread sits through.
    let fallbackTimeout: TimeInterval = 12.0
    let semaphore = DispatchSemaphore(value: 0)
    var fetchedLyrics: Lyrics?
    var fetchedError: Error?
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            fetchedLyrics = try loadCustomLyricsForTrackId(trackIdentifier)
        } catch {
            fetchedError = error
        }
        semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + fallbackTimeout) == .success else {
        writeDebugLog("[Lyrics] \(trackIdentifier): automatic chain took longer than \(fallbackTimeout)s — Spotify's own lyrics are used for this song")
        throw LyricsError.noSuchSong
    }
    if let fetchedError = fetchedError {
        writeDebugLog("[Lyrics] \(trackIdentifier): automatic chain failed: \(fetchedError)")
        throw fetchedError
    }
    guard var lyrics = fetchedLyrics else {
        throw LyricsError.noSuchSong
    }

    applyLyricsColors(&lyrics, originalLyrics: originalLyrics)
    return try lyrics.serializedData()
}

/// The colors Spotify's lyrics view gets with a provider's lyrics. Shared with the saved
/// lyrics that answer a request online (OfflineLyricsSupport), so both look the same.
func applyLyricsColors(_ lyrics: inout Lyrics, originalLyrics: Lyrics?) {
    let lyricsColorsSettings = UserDefaults.lyricsColors
    
    if lyricsColorsSettings.displayOriginalColors, let originalLyrics = originalLyrics {
        lyrics.colors = originalLyrics.colors
    }
    else {
        // no track object on 9.1.6: static color, else background color, else gray
        var color: Color
        
        if lyricsColorsSettings.useStaticColor {
            color = Color(hex: lyricsColorsSettings.staticColor)
        }
        else if let uiColor = backgroundViewModel?.color() {
            color = Color(uiColor)
                .normalized(lyricsColorsSettings.normalizationFactor)
        }
        else {
            color = Color.gray
        }
        
        lyrics.colors = LyricsColors.with {
            $0.backgroundColor = color.uInt32
            $0.lineColor = Color.black.uInt32
            $0.activeLineColor = Color.white.uInt32
        }
    }
}
