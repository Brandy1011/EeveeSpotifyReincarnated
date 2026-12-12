import SwiftUI
import MediaPlayer

/// Keeps the open custom lyrics view in step with the playing track. When a song ends and the
/// next one starts, it swaps in that song's lyrics (fetching them if Spotify hasn't), and gives up
/// — closing the view — only if none turn up.
@available(iOS 15.0, *)
final class KaraokeLyricsViewModel: ObservableObject {
    @Published private(set) var trackId: String?
    @Published private(set) var lyrics: KaraokeLyricsDto?
    @Published private(set) var layouts: [KaraokeLineLayout] = []
    /// True while the playing track's lyrics are being fetched after a
    /// track change — the view shows a loading state instead of the
    /// previous song's lyrics (or a blank background).
    @Published private(set) var isLoading = false

    /// Title/artist/duration of a song, for Now Playing comparison.
    /// KaraokeLyricsDto carries none of these, so the view model keeps
    /// the identity of the song whose lyrics are on screen itself.
    private struct SongIdentity {
        var title: String
        var artist: String
        var duration: Double?
    }

    private let onNoLyrics: () -> Void
    /// The lyrics as fetched (original script). The display copy is
    /// derived from this, so toggling 繁转简 in the "..." menu can
    /// re-derive without refetching.
    private var originalLyrics: KaraokeLyricsDto?
    private var observer: NSObjectProtocol?
    private var pollTimer: Timer?
    private var retryWork: DispatchWorkItem?
    private var attempts = 0
    /// Store serial of the lyrics currently applied. A newer serial for
    /// the same track (manual-match pick, refetch) must replace the
    /// shown lyrics — previously sync() only applied same-track lyrics
    /// when none were shown yet, so a manual pick never took effect
    /// while the song kept playing.
    private var appliedSerial = 0

    // MARK: Now Playing track-change detection
    // The observer callback AND the statefulPlayer poll both failed to
    // report a track change on-device (redesign-94: header showed
    // 等待花开春去春又来/Nan极光 while cover/lyrics stayed on
    // 像冬夜/蒋雪儿Snow.J). The header is refreshed from
    // MPNowPlayingInfoCenter every second and demonstrably stays
    // live, so Now Playing title+artist+duration is now the signal:
    // when it stops matching the song on screen for two consecutive
    // polls, the view follows it directly, fetching by title/artist
    // if no real track id is available.
    /// Identity of the song whose lyrics/cover are on screen, and the
    /// trackId it belongs to. Comparison only runs while the two
    /// agree, so a real-id track change whose identity hasn't been
    /// re-established yet can't false-trigger.
    private var displayedIdentity: SongIdentity?
    private var identityTrackId: String?
    /// Last Now Playing identity seen (normalized key), for change logs.
    private var lastNowPlayingKey: String?
    /// A mismatching Now Playing identity must repeat on the next
    /// poll before it counts as a track change (transition states
    /// where title updates before artist/duration settle).
    private var candidateKey: String?
    private var candidateCount = 0
    /// Real track id the tracker/statefulPlayer were stuck on when a
    /// Now Playing change fired without a real id. While they keep
    /// reporting it, it is stale and must not drag the view back to
    /// the previous song; lyrics are keyed by a synthetic
    /// "nowplaying:…" id in the meantime. The tracker itself is
    /// never poisoned with the synthetic id (the native line reads
    /// the store by real id).
    private var staleTrackIdBeforeNowPlaying: String?

    private let maxAttempts = 12
    private let retryInterval: TimeInterval = 2.0

    init(trackId: String?, lyrics: KaraokeLyricsDto, onNoLyrics: @escaping () -> Void) {
        self.trackId = trackId
        self.onNoLyrics = onNoLyrics
        if let trackId {
            appliedSerial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: trackId)
        }
        apply(lyrics)
        // Baseline identity: Now Playing describes the song the view
        // just opened on (the header reads the same source). If it is
        // empty right now, establishIdentityIfNeeded() fills it from
        // id-verified metadata on a later poll.
        if let nowPlaying = Self.readNowPlayingIdentity() {
            displayedIdentity = nowPlaying
            identityTrackId = trackId
            lastNowPlayingKey = Self.identityKey(nowPlaying)
            writeDebugLog("[Karaoke] custom view opened on nowplaying \(nowPlaying.title) / \(nowPlaying.artist) (duration \(nowPlaying.duration.map { String(Int($0)) } ?? "nil"), trackId \(trackId ?? "nil"))")
        }
        observer = NotificationCenter.default.addObserver(
            forName: .eeveeKaraokeLyricsChanged, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        // Poll as a safety net: sync() used to run ONLY on the store
        // notification, so a single missed notify (track change while
        // the full-screen view is up, observer callback coalesced,
        // store entry settled away) left the view stuck on the
        // previous song forever (Brandy: 自定义歌词视图不会自动进入
        // 下一首歌). A 1s poll re-checks the playing track directly;
        // sync() is cheap when nothing changed.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sync()
        }
        noteDisplayKey()
    }

    /// Publish the display key so manual match saves/publishes against
    /// the key this view actually reads (synthetic Now Playing key
    /// included), not just the tracker's possibly stale real id.
    private func noteDisplayKey() {
        KaraokeLyricsStore.shared.noteDisplayKey(trackId, staleTrackId: staleTrackIdBeforeNowPlaying)
    }

    deinit {
        // Display key intentionally NOT cleared: back on the native
        // player, the single-line overlay reads lyrics by it while
        // the tracker is still stuck on the stale previous-song id.
        // liveDisplayKey(trackerTrackId:) stops honouring it once
        // the tracker reports a different song.
        pollTimer?.invalidate()
        retryWork?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Re-derive the display copy after the 繁转简 menu toggle flips.
    func refreshDisplayCopy() {
        apply(originalLyrics)
    }

    private func apply(_ lyrics: KaraokeLyricsDto?) {
        originalLyrics = lyrics
        // Display copy: Traditional lyrics show as Simplified (Brandy:
        // "歌词繁体自动转换简体"), unless the user turned 繁转简 off in
        // the "..." menu. Converted once here, when the lyrics load —
        // not per frame — and only this displayed copy changes;
        // matching and the stored/cache copy keep the original text.
        let display = UserDefaults.karaokeOptions.simplifyChinese
            ? lyrics?.simplifiedForDisplay
            : lyrics
        self.lyrics = display
        let songIsRTL = display?.isRTL ?? false
        layouts = display?.lines.map { line in
            let direction = line.strongDirection
            return KaraokeLineLayout(words: line.words, isRTL: direction.map { $0 == .rightToLeft } ?? songIsRTL)
        } ?? []
    }

    // MARK: Identity helpers

    private static func readNowPlayingIdentity() -> SongIdentity? {
        guard let info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
              let title = info[MPMediaItemPropertyTitle] as? String, !title.isEmpty,
              let artist = info[MPMediaItemPropertyArtist] as? String, !artist.isEmpty
        else { return nil }
        let duration = (info[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue
        return SongIdentity(title: title, artist: artist, duration: (duration ?? 0) > 0 ? duration : nil)
    }

    /// 繁转简 + lowercase + drop whitespace/punctuation/symbols, so
    /// 蘭亭序/周杰倫 vs 兰亭序/周杰伦 and spacing variants compare
    /// equal instead of reading as a track change.
    private static func normalizedIdentity(_ s: String) -> String {
        let dropped = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        return String(String.UnicodeScalarView(
            s.simplifiedChinese.lowercased().unicodeScalars.filter { !dropped.contains($0) }
        ))
    }

    private static func identityKey(_ identity: SongIdentity) -> String {
        let duration = identity.duration.map { String(Int($0.rounded())) } ?? "-"
        return "\(normalizedIdentity(identity.title))|\(normalizedIdentity(identity.artist))|\(duration)"
    }

    /// Same song? Title must match exactly (normalized); artist must
    /// match or contain the other side (Now Playing may list
    /// collaborators the capture doesn't, or vice versa); duration,
    /// when both sides know it, must agree within 3s — that is what
    /// separates same-title/same-artist different versions.
    private static func identitiesMatch(_ a: SongIdentity, _ b: SongIdentity) -> Bool {
        guard normalizedIdentity(a.title) == normalizedIdentity(b.title) else { return false }
        let artistA = normalizedIdentity(a.artist)
        let artistB = normalizedIdentity(b.artist)
        guard artistA == artistB || artistA.contains(artistB) || artistB.contains(artistA) else { return false }
        if let durationA = a.duration, let durationB = b.duration, abs(durationA - durationB) > 3 {
            return false
        }
        return true
    }

    private var isSyntheticTrackId: Bool {
        trackId?.hasPrefix("nowplaying:") == true
    }

    /// Fill displayedIdentity from id-verified metadata (the lyrics
    /// capture, or the stateful player's track when its id is the one
    /// on screen) after a real-id track change reset it. Now Playing
    /// is deliberately NOT used here: if it lagged the tracker, its
    /// old-song identity would become the baseline and the update to
    /// the new song would then false-trigger a fetch.
    private func establishIdentityIfNeeded() {
        guard displayedIdentity == nil || identityTrackId != trackId, let trackId else { return }
        if capturedTrackId == trackId,
           let title = capturedTrackTitle, !title.isEmpty,
           let artist = capturedArtistName, !artist.isEmpty {
            displayedIdentity = SongIdentity(title: title, artist: artist, duration: nil)
            identityTrackId = trackId
            writeDebugLog("[Karaoke] displayed identity established from capture: \(title) / \(artist) (trackId \(trackId))")
        } else if let track = statefulPlayer?.currentTrack(),
                  track.trackIdentifier == trackId,
                  !track.trackTitle().isEmpty, !track.artistName().isEmpty {
            displayedIdentity = SongIdentity(title: track.trackTitle(), artist: track.artistName(), duration: nil)
            identityTrackId = trackId
            writeDebugLog("[Karaoke] displayed identity established from statefulPlayer: \(track.trackTitle()) / \(track.artistName()) (trackId \(trackId))")
        }
    }

    /// Confirmed Now Playing track change: clear the old lyrics into
    /// the loading state, rekey the view (real id when the player
    /// supplied one, synthetic Now Playing key otherwise) so the
    /// cover reloads from Now Playing artwork, and fetch the new
    /// song's lyrics by title/artist.
    private func handleNowPlayingTrackChange(_ nowPlaying: SongIdentity, polledTrackId: String?) {
        let previous = displayedIdentity
        writeDebugLog("[Karaoke] nowplaying track change confirmed: \(previous?.title ?? "nil") / \(previous?.artist ?? "nil") -> \(nowPlaying.title) / \(nowPlaying.artist) (duration \(nowPlaying.duration.map { String(Int($0)) } ?? "nil"))")
        candidateKey = nil
        candidateCount = 0
        retryWork?.cancel()
        retryWork = nil
        attempts = 0

        let realTrackId = (polledTrackId?.isEmpty == false && polledTrackId != trackId) ? polledTrackId : nil
        if let realTrackId {
            // The player did report the new track after all: correct
            // the tracker with the real id like the poll path does.
            KaraokePlaybackTracker.shared.notePolledPlayingTrackId(realTrackId)
            staleTrackIdBeforeNowPlaying = nil
        } else if !isSyntheticTrackId {
            staleTrackIdBeforeNowPlaying = trackId
        }
        let newKey = realTrackId ?? "nowplaying:\(Self.identityKey(nowPlaying))"

        displayedIdentity = nowPlaying
        identityTrackId = newKey
        let stored = KaraokeLyricsStore.shared.lyrics(forTrackId: newKey)
        appliedSerial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: newKey)
        // Lyrics first, trackId last (same ordering as the real-id
        // path): the view's onChange(trackId) reloads the cover, and
        // with lyrics cleared it falls to Now Playing artwork instead
        // of keeping the previous song's cover.
        apply(stored)
        trackId = newKey
        noteDisplayKey()
        isLoading = lyrics == nil
        writeDebugLog("[Karaoke] nowplaying follow: key=\(newKey) stored lyrics=\(stored?.lines.count ?? 0) lines, cover source=\(stored?.coverArtURL != nil ? "provider URL" : "now playing artwork")")
        if lyrics == nil {
            fetchMissingLyrics()
        }
    }

    private func sync() {
        // Now Playing first: it is the one signal proven live while
        // this view is open (the header follows it). Log every change
        // so a stuck view leaves evidence of what it saw.
        let nowPlaying = Self.readNowPlayingIdentity()
        if let nowPlaying {
            let key = Self.identityKey(nowPlaying)
            if key != lastNowPlayingKey {
                writeDebugLog("[Karaoke] nowplaying changed: \(nowPlaying.title) / \(nowPlaying.artist) (duration \(nowPlaying.duration.map { String(Int($0)) } ?? "nil"))")
                lastNowPlayingKey = key
            }
        }
        establishIdentityIfNeeded()

        // The statefulPlayer poll from redesign-94 stays as a second
        // signal: when it does report a new id, the tracker (and the
        // native line) get corrected with the real id.
        let polled = statefulPlayer?.currentTrack()?.trackIdentifier
        if let polled, !polled.isEmpty {
            KaraokePlaybackTracker.shared.notePolledPlayingTrackId(polled)
        }
        let playing = (polled?.isEmpty == false ? polled : nil)
            ?? KaraokePlaybackTracker.shared.currentTrackId()

        // Now Playing mismatch: candidate first, trigger on the
        // second consecutive identical poll.
        if let nowPlaying, let displayed = displayedIdentity, identityTrackId == trackId {
            if Self.identitiesMatch(nowPlaying, displayed) {
                candidateKey = nil
                candidateCount = 0
                // Learn the duration from Now Playing once title and
                // artist agree, so a same-name different-length
                // version later still reads as a change.
                if displayedIdentity?.duration == nil, let duration = nowPlaying.duration {
                    displayedIdentity?.duration = duration
                }
            } else {
                let key = Self.identityKey(nowPlaying)
                if key == candidateKey {
                    candidateCount += 1
                } else {
                    candidateKey = key
                    candidateCount = 1
                    writeDebugLog("[Karaoke] nowplaying mismatch candidate: displayed \(displayed.title) / \(displayed.artist), nowplaying \(nowPlaying.title) / \(nowPlaying.artist) — waiting for a second identical poll")
                }
                if candidateCount >= 2 {
                    handleNowPlayingTrackChange(nowPlaying, polledTrackId: polled)
                    return
                }
            }
        }

        // Synthetic-key mode: the player signals are still reporting
        // the previous song. Only the store entry under the synthetic
        // key (the title/artist fetch publishing) may update the
        // view; the stale real id must not drag it back.
        if isSyntheticTrackId, let trackId,
           playing == nil || playing == staleTrackIdBeforeNowPlaying || playing == trackId {
            let stored = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId)
            let serial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: trackId)
            if let stored, lyrics == nil || serial != appliedSerial {
                writeDebugLog("[Karaoke] nowplaying lyrics arrived for \(displayedIdentity?.title ?? trackId) (\(stored.lines.count) lines, provider \(stored.providerName ?? "nil"), cover \(stored.coverArtURL ?? "nil"))")
                appliedSerial = serial
                apply(stored)
            }
            isLoading = lyrics == nil
            if lyrics == nil {
                fetchMissingLyrics()
            } else {
                retryWork?.cancel()
                retryWork = nil
            }
            return
        }

        guard let playing else { return }

        let stored = KaraokeLyricsStore.shared.lyrics(forTrackId: playing)
        let serial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: playing)
        if playing != trackId {
            // The real id finally arrived for the song Now Playing
            // already moved us to, and its lyrics aren't in the store
            // yet: rekey without clearing, so the view doesn't flash
            // back into loading for a song already on screen. A later
            // store write for the real id replaces via serial below.
            if isSyntheticTrackId, stored == nil, lyrics != nil,
               let nowPlaying, let displayed = displayedIdentity,
               Self.identitiesMatch(nowPlaying, displayed) {
                writeDebugLog("[Karaoke] real trackId \(playing) arrived for nowplaying song \(displayed.title) — rekeying, keeping shown lyrics")
                trackId = playing
                identityTrackId = playing
                appliedSerial = serial
                staleTrackIdBeforeNowPlaying = nil
                noteDisplayKey()
                isLoading = false
                return
            }
            writeDebugLog("[Karaoke] custom view track change \(trackId ?? "nil") -> \(playing) (stored lyrics: \(stored?.lines.count ?? 0) lines, serial \(serial), cover: \(stored?.coverArtURL ?? "nil"))")
            retryWork?.cancel()
            retryWork = nil
            attempts = 0
            appliedSerial = serial
            candidateKey = nil
            candidateCount = 0
            staleTrackIdBeforeNowPlaying = nil
            // Identity belongs to the old song until id-verified
            // metadata for the new one shows up; comparison pauses
            // meanwhile (identityTrackId != trackId).
            displayedIdentity = nil
            identityTrackId = nil
            // Lyrics first, trackId last: the view's onChange(trackId)
            // reloads the cover from model.lyrics, so publishing the id
            // before the lyrics could pair the new track with the old
            // song's cover URL for a frame (or longer if the cover
            // loader's same-URL no-op then kept it).
            apply(stored)
            trackId = playing
            noteDisplayKey()
            establishIdentityIfNeeded()
        } else if let stored, lyrics == nil || serial != appliedSerial {
            // Same track, newer lyrics (manual-match pick or refetch):
            // swap them in now instead of waiting for the next song.
            if lyrics != nil {
                writeDebugLog("[Karaoke] same-track lyrics replaced for \(playing) (serial \(appliedSerial) -> \(serial), provider \(stored.providerName ?? "nil"))")
            }
            appliedSerial = serial
            apply(stored)
        }

        isLoading = lyrics == nil
        if lyrics == nil {
            fetchMissingLyrics()
        } else {
            retryWork?.cancel()
            retryWork = nil
        }
    }

    private func fetchMissingLyrics() {
        guard retryWork == nil, let trackId else { return }
        guard attempts < maxAttempts else {
            writeDebugLog("[Karaoke] no lyrics for \(trackId) after \(attempts) attempts, closing custom lyrics view")
            onNoLyrics()
            return
        }
        attempts += 1
        if isSyntheticTrackId, let identity = displayedIdentity {
            // No real track id: run the chain on the Now Playing
            // title/artist and publish under the synthetic key.
            writeDebugLog("[Karaoke] fetching lyrics by nowplaying title/artist \(identity.title) / \(identity.artist) (attempt \(attempts), key \(trackId))")
            fetchLyricsForNowPlaying(title: identity.title, artist: identity.artist, storeKey: trackId)
        } else {
            writeDebugLog("[Karaoke] track changed to \(trackId) with the custom lyrics view open, fetching lyrics (attempt \(attempts))")
            prefetchLyricsIfNeeded(trackId: trackId)
        }

        let work = DispatchWorkItem { [weak self] in
            self?.retryWork = nil
            self?.sync()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryInterval, execute: work)
    }
}
