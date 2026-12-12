import SwiftUI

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

    private let maxAttempts = 12
    private let retryInterval: TimeInterval = 2.0

    init(trackId: String?, lyrics: KaraokeLyricsDto, onNoLyrics: @escaping () -> Void) {
        self.trackId = trackId
        self.onNoLyrics = onNoLyrics
        if let trackId {
            appliedSerial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: trackId)
        }
        apply(lyrics)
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
    }

    deinit {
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

    private func sync() {
        // Ask the player itself first: the tracker only learns about a
        // track change from the observer callback, and a missed callback
        // left it (and this view's cover/lyrics) on the previous song
        // while the header — refreshed from MPNowPlayingInfoCenter —
        // already showed the new title. statefulPlayer.currentTrack()
        // is the same live source the lyrics fetch trusts for metadata.
        let polled = statefulPlayer?.currentTrack()?.trackIdentifier
        if let polled, !polled.isEmpty {
            KaraokePlaybackTracker.shared.notePolledPlayingTrackId(polled)
        }
        guard let playing = (polled?.isEmpty == false ? polled : nil)
            ?? KaraokePlaybackTracker.shared.currentTrackId() else { return }

        let stored = KaraokeLyricsStore.shared.lyrics(forTrackId: playing)
        let serial = KaraokeLyricsStore.shared.writtenSerial(forTrackId: playing)
        if playing != trackId {
            writeDebugLog("[Karaoke] custom view track change \(trackId ?? "nil") -> \(playing) (stored lyrics: \(stored?.lines.count ?? 0) lines, serial \(serial), cover: \(stored?.coverArtURL ?? "nil"))")
            retryWork?.cancel()
            retryWork = nil
            attempts = 0
            appliedSerial = serial
            // Lyrics first, trackId last: the view's onChange(trackId)
            // reloads the cover from model.lyrics, so publishing the id
            // before the lyrics could pair the new track with the old
            // song's cover URL for a frame (or longer if the cover
            // loader's same-URL no-op then kept it).
            apply(stored)
            trackId = playing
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
        writeDebugLog("[Karaoke] track changed to \(trackId) with the custom lyrics view open, fetching lyrics (attempt \(attempts))")
        prefetchLyricsIfNeeded(trackId: trackId)

        let work = DispatchWorkItem { [weak self] in
            self?.retryWork = nil
            self?.sync()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryInterval, execute: work)
    }
}
