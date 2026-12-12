import Foundation
import ObjectiveC.runtime

/// Tracks live playback position and the current track's Spotify ID, for the
/// karaoke overlay's animation loop.
///
/// Kept as its own observer/store (registered separately, see
/// KaraokeHooks.x.swift) rather than reading through SponsorBlockSkipper
/// directly, so the karaoke feature has no dependency on SponsorBlock being
/// enabled or its internal state machine.
final class KaraokePlaybackTracker {
    static let shared = KaraokePlaybackTracker()

    private let queue = DispatchQueue(label: "com.eevee.karaoke.playback")

    private var lastPosition: Double = 0
    private var lastPositionStamp: TimeInterval = 0
    private var lastPlaybackSpeed: Double = 1.0
    private var lastIsPlaying: Bool = false
    /// Highest position handed out since the last snap (seek / track
    /// change / pause). While playing, the reported position never
    /// moves backwards — a backwards step is what made the word fill
    /// visibly stutter (Brandy 2026-12-12: 逐字滚动不自然).
    private var monotonicFloor: Double = 0
    private var lastTrackId: String?
    // Only ever set from the player observer, unlike lastTrackId (which a lyrics fetch also sets).
    private var observedTrackId: String?

    private var didDumpStateShape = false

    private init() {}

    /// Call from the player-state-change observer with the raw state object.
    ///
    /// The key names below ("track"/"URI"/"position"/"playbackSpeed"/
    /// "isPlaying") were the assumed shape of the OLD SPTPlayerServiceImplementation
    /// -addPlayerObserver: callback's state object. As of the 9.1.78 IPA I
    /// inspected, that whole registration path doesn't exist anymore — the
    /// real one is SPTEsperantoPlayer (obtained via provideStateObservable(),
    /// see KaraokeHooks.x.swift) calling didChangeState: with an SPTPlayerState
    /// object, which is a DIFFERENT class than whatever the old assumed shape
    /// was modeled on, and its actual property names haven't been confirmed
    /// yet.
    ///
    /// Every value(forKey:) below is now guarded with responds(to:) first —
    /// calling value(forKey:) with a key the object doesn't actually have
    /// raises an uncatchable NSException (an actual crash, not a Swift nil),
    /// so guessing these key names unguarded against a still-unconfirmed
    /// class would be a real regression risk now that this is actually being
    /// called (previously safe purely because the broken hook meant this
    /// function was never invoked in practice). If any of these keys turn
    /// out wrong, this just silently keeps the previous/default value for
    /// that field rather than crashing — see the one-time dump below for
    /// getting the REAL key names for a proper follow-up fix.
    func processStateChange(state: AnyObject) {
        if !didDumpStateShape {
            didDumpStateShape = true
            karaokeDumpClassMethods("playerState", of: state)
        }

        func safeValue(_ key: String) -> Any? {
            guard state.responds(to: Selector(key)) else { return nil }
            return state.value(forKey: key)
        }

        let trackObj = safeValue("track") as AnyObject?
        let uriObj: Any? = trackObj.flatMap { obj -> Any? in
            guard obj.responds(to: Selector("URI")) else { return nil }
            return obj.value(forKey: "URI")
        }
        let uriString: String = {
            if let s = uriObj as? String { return s }
            if let u = uriObj as? URL { return u.absoluteString }
            return ""
        }()

        let isAdFlag = ( trackObj?.responds(to: Selector(("isAd"))) == true )
            ? (trackObj?.value(forKey: "isAd") as? Bool ?? false)
            : false
        if isAdFlag || uriString.hasPrefix("spotify:ad:") {
            writeDebugLog("[ORACLE][AD_LEAK] Player entered ad track! uri=\(uriString) isAd=\(isAdFlag)")
        }

        // spotify:track:<id> — same extraction style used elsewhere in the
        // codebase for episode URIs (extractEpisodeID in SponsorBlockSkipper).
        let trackId: String? = uriString.hasPrefix("spotify:track:")
            ? String(uriString.dropFirst("spotify:track:".count))
            : nil

        let positionRaw: Double = (safeValue("position") as? NSNumber)?.doubleValue ?? lastPosition
        let playbackSpeed: Double = (safeValue("playbackSpeed") as? NSNumber)?.doubleValue ?? lastPlaybackSpeed
        // SPTPlayerState carries BOTH isPlaying and isPaused, and they can
        // be true at once: pausing does not clear isPlaying (SpeedPitch's
        // clock, verified against the same class, computes
        // playing = isPlaying && !isPaused). Reading isPlaying alone left
        // lastIsPlaying true after a pause, so the header icon flipped
        // back to "pause" on the next refresh even though playback had
        // stopped. Missing keys keep the old behaviour (no isPaused key
        // reads as not paused).
        let rawIsPlaying = safeValue("isPlaying") as? Bool
        let rawIsPaused = safeValue("isPaused") as? Bool
        let isPlaying: Bool = (rawIsPlaying ?? lastIsPlaying) && !(rawIsPaused ?? false)

        // A state whose item is not a music track (podcast episode, ad, local file)
        // means the previous track's lyrics no longer apply.
        let isNonTrackItem = trackId == nil && !uriString.isEmpty

        queue.async {
            // Smooth anchor correction: state callbacks report a
            // position that lags/jitters against the extrapolated
            // clock, and hard-resetting the anchor to it made the
            // native line's word fill jump backwards and forwards.
            // Small errors are absorbed gradually (35% per callback);
            // a seek or track change (>1.5s off) snaps immediately.
            let now = self.uptimeSec()
            let predicted = (self.lastPositionStamp == 0 || !self.lastIsPlaying)
                ? self.lastPosition
                : self.lastPosition + (now - self.lastPositionStamp) * self.lastPlaybackSpeed
            let error = positionRaw - predicted
            let trackChanged = trackId != nil && trackId != self.observedTrackId
            if self.lastPositionStamp == 0 || trackChanged || abs(error) > 1.5 || !isPlaying {
                self.lastPosition = positionRaw
                self.monotonicFloor = positionRaw
            } else {
                self.lastPosition = predicted + error * 0.35
            }
            self.lastPositionStamp = now
            self.lastPlaybackSpeed = playbackSpeed
            if self.lastIsPlaying != isPlaying {
                writeDebugLog("[Karaoke] tracker playing \(self.lastIsPlaying) -> \(isPlaying) (state isPlaying=\(String(describing: rawIsPlaying)) isPaused=\(String(describing: rawIsPaused)))")
            }
            self.lastIsPlaying = isPlaying

            let previousTrackId = self.lastTrackId
            let previousObservedTrackId = self.observedTrackId
            if let trackId = trackId, !trackId.isEmpty {
                self.lastTrackId = trackId
                self.observedTrackId = trackId
            } else if isNonTrackItem {
                self.lastTrackId = nil
                self.observedTrackId = nil
            }
            // Button visibility follows the track, so tell it when the track changes.
            if self.lastTrackId != previousTrackId || self.observedTrackId != previousObservedTrackId {
                KaraokeLyricsStore.shared.notify()
            }
            // Offline, the new song's saved lyrics fill the custom lyrics button and the
            // lyrics header (no-op online).
            if let trackId = self.observedTrackId, trackId != previousObservedTrackId {
                publishSavedLyrics(trackId: trackId)
            }
        }
    }

    /// A lyrics request names the playing track only while the player observer has reported
    /// none: Spotify also asks lyrics for the songs around the playing one.
    func updateTrackIdFromLyricsFetch(_ trackId: String) {
        guard !trackId.isEmpty else { return }
        queue.async {
            guard self.lastTrackId != trackId else { return }
            self.lastTrackId = trackId
            if self.observedTrackId == nil { KaraokeLyricsStore.shared.notify() }
        }
    }

    /// The custom lyrics view polls the stateful player directly once a
    /// second (see KaraokeLyricsViewModel.sync): the observer callback
    /// alone can miss a track change while the full-screen view is up,
    /// leaving observedTrackId on the previous song — the header (read
    /// from MPNowPlayingInfoCenter on its own timer) showed the new
    /// title while cover and lyrics stayed on the old track (Brandy
    /// 2026-12-12, redesign-93: 落了白 title, 牡丹亭 cover/lyrics).
    /// A polled id is the player's own current track, so it replaces
    /// the observed id outright and notifies like a state change.
    func notePolledPlayingTrackId(_ trackId: String) {
        guard !trackId.isEmpty else { return }
        queue.async {
            guard self.observedTrackId != trackId || self.lastTrackId != trackId else { return }
            writeDebugLog("[Karaoke] tracker track corrected by poll: \(self.observedTrackId ?? "nil") -> \(trackId)")
            self.observedTrackId = trackId
            self.lastTrackId = trackId
            KaraokeLyricsStore.shared.notify()
            publishSavedLyrics(trackId: trackId)
        }
    }

    /// Estimated current playback position in milliseconds, interpolated
    /// between actual state-change callbacks the same way SponsorBlockSkipper
    /// does — needed because callbacks don't fire every frame, but the
    /// karaoke animation needs a smooth value every frame.
    func currentPositionMs() -> Int {
        queue.sync {
            let elapsed = (lastPositionStamp == 0) ? 0 : (uptimeSec() - lastPositionStamp)
            var estSeconds = lastIsPlaying
                ? lastPosition + elapsed * lastPlaybackSpeed
                : lastPosition
            if lastIsPlaying {
                // Never hand out a position behind one already shown:
                // residual anchor jitter would otherwise rewind the
                // fill for a frame or two.
                estSeconds = max(estSeconds, monotonicFloor)
                monotonicFloor = estSeconds
            }
            return Int(max(0, estSeconds) * 1000)
        }
    }

    /// The track the player itself reports as playing, or nil when the observer hasn't reported one.
    func playerReportedTrackId() -> String? {
        queue.sync { observedTrackId }
    }

    /// The player's own track, or the one a lyrics request last named when the player reports none.
    func currentTrackId() -> String? {
        queue.sync { observedTrackId ?? lastTrackId }
    }

    func isPlaying() -> Bool {
        queue.sync { lastIsPlaying }
    }

    private func uptimeSec() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
    }
}
