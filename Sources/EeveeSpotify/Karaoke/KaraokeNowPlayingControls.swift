import EeveeSpotifyC
import UIKit

/// Playback actions for the karaoke view's header controls, using only
/// mechanisms this tweak already uses elsewhere — no guessed APIs.
///
/// Pause/play: the SPTNowPlayingPlaybackControllerImplementation captured by
/// PlayerGestures (Player/PlayerGestures.x.swift), via the same
/// setPaused(!isPaused) call, falling back to tapping Spotify's own
/// SPTNowPlayingPlayButton in the main window (the same fallback
/// PlayerGestures uses). The controller is only captured while the player
/// gestures hook group is active, so the fallback covers the rest.
///
/// Heart: the Now Playing heart button, found by the same
/// accessibilityIdentifier convention as the play button — the binary's UBI
/// logger for it is SPTNowPlayingHeartButtonUBILogger, matching
/// SPTNowPlayingPlayButtonUBILogger ↔ SPTNowPlayingPlayButton. The
/// identifier itself is inferred from that pairing, not confirmed on-device:
/// if it isn't found the tap is a silent no-op and a debug line is written.
///
/// More: no verified target exists (the binary has no Now Playing "more"
/// button), so this only writes the main window's button identifiers to
/// the debug log, so the real one can be wired from a phone log.
enum KaraokeNowPlayingControls {
    @objc private protocol NowPlayingPlaybackControl {
        func setPaused(_ paused: Bool)
        var isPaused: Bool { get }
        func seekForwardBySeconds(_ seconds: Double)
        func seekBackwardBySeconds(_ seconds: Double)
        var seekingAllowed: Bool { get }
    }

    static var isPlaying: Bool { KaraokePlaybackTracker.shared.isPlaying() }

    static func togglePlayPause() {
        PlayerHaptics.impact()
        if let object = PlayerGestures.playback {
            let player = unsafeBitCast(object, to: NowPlayingPlaybackControl.self)
            player.setPaused(!player.isPaused)
            writeDebugLog("[Karaoke] pause toggled via playback controller")
            return
        }
        if tapNowPlayingButton(id: "SPTNowPlayingPlayButton") {
            writeDebugLog("[Karaoke] pause toggled via SPTNowPlayingPlayButton")
        } else {
            writeDebugLog("[Karaoke] pause failed: no playback controller and no SPTNowPlayingPlayButton found")
        }
    }

    static func toggleHeart() {
        PlayerHaptics.impact()
        if tapNowPlayingButton(id: "SPTNowPlayingHeartButton") {
            writeDebugLog("[Karaoke] heart toggled via SPTNowPlayingHeartButton")
        } else {
            writeDebugLog("[Karaoke] heart button not found (SPTNowPlayingHeartButton) — no-op")
        }
    }

    /// Tap-to-seek: jump playback to an absolute timestamp (a lyric line's
    /// start) and play from there. The controller only offers relative
    /// seeks (the same seekForward/BackwardBySeconds the double-tap
    /// gesture uses), so this steps forward/backward by the delta between
    /// the target and the tracker's current position, then resumes if the
    /// player was paused. No absolute-seek selector exists on this
    /// controller, so the delta step is the only path — it is the same
    /// mechanism the tweak already uses for ±10s seeks. If the playback
    /// controller was never captured (PlayerGestures.playback is nil),
    /// there is no button fallback for an absolute seek, so this is a
    /// no-op and writes a debug line.
    static func seek(toMs ms: Int) {
        PlayerHaptics.impact()
        guard let object = PlayerGestures.playback else {
            writeDebugLog("[Karaoke] seek failed: no playback controller captured")
            return
        }
        let player = unsafeBitCast(object, to: NowPlayingPlaybackControl.self)
        guard player.seekingAllowed else {
            writeDebugLog("[Karaoke] seek not allowed for this track")
            return
        }
        let current = KaraokePlaybackTracker.shared.currentPositionMs()
        let deltaSec = Double(ms - current) / 1000.0
        if deltaSec > 0.05 {
            player.seekForwardBySeconds(deltaSec)
        } else if deltaSec < -0.05 {
            player.seekBackwardBySeconds(-deltaSec)
        }
        if player.isPaused { player.setPaused(false) }
        writeDebugLog("[Karaoke] seek to \(ms)ms (delta \(deltaSec)s)")
    }

    static func showMore() {
        PlayerHaptics.impact()
        // No verified "more" target: log the main window's button
        // identifiers so the real one can be wired from a phone log.
        var ids: [String] = []
        func walk(_ view: UIView) {
            if view is UIControl, let id = view.accessibilityIdentifier, !id.isEmpty {
                ids.append(id)
            }
            for subview in view.subviews { walk(subview) }
        }
        walk(WindowHelper.shared.window)
        writeDebugLog("[Karaoke] more tapped — window buttons: \(ids.prefix(40).joined(separator: ", "))")
    }

    @discardableResult
    private static func tapNowPlayingButton(id: String) -> Bool {
        guard let button = WindowHelper.shared.window.eeveeFirst(UIView.self, where: { $0.accessibilityIdentifier == id }) else {
            return false
        }
        return EeveeFireTap(button)
    }
}
