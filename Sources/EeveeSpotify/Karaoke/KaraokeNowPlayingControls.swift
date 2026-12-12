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
/// identifier itself is inferred from that pairing, not confirmed
/// on-device. The liked state is read back from that button when it is
/// found (selected state / accessibility value / traits); when it is
/// not found the view keeps a local toggle state and the tap is a
/// no-op with a debug line — the log says which path ran, so a phone
/// log settles whether the identifier is real.
///
/// More: opens the custom view's own settings sheet (lyric size, blur,
/// 繁转简， translation, sync offset, manual match) — handled in the
/// view, not here.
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

    /// The Now Playing heart button, if it exists in the main window.
    private static var heartButton: UIView? {
        WindowHelper.shared.window.eeveeFirst(UIView.self, where: { $0.accessibilityIdentifier == "SPTNowPlayingHeartButton" })
    }

    /// Liked state read from Spotify's own heart button: a UIControl's
    /// isSelected, an accessibility value, or the selected trait.
    /// Nil when the button (or any readable state on it) is absent —
    /// the caller then falls back to its local toggle state.
    static func heartIsLiked() -> Bool? {
        guard let button = heartButton else { return nil }
        if let control = button as? UIControl, control.isSelected {
            return true
        }
        if button.accessibilityTraits.contains(.selected) {
            return true
        }
        if let value = button.accessibilityValue?.lowercased(), !value.isEmpty {
            if value.contains("liked") || value.contains("已收藏") || value == "1" || value == "true" {
                return true
            }
            if value.contains("not liked") || value.contains("未收藏") || value == "0" || value == "false" {
                return false
            }
        }
        // Button found but no positive state: treat as not liked only
        // when it is a control whose isSelected we can trust as false.
        if button is UIControl {
            return false
        }
        return nil
    }

    /// Toggles like via Spotify's heart button. Returns true when the
    /// button was found and tapped.
    @discardableResult
    static func toggleHeart() -> Bool {
        PlayerHaptics.impact()
        if tapNowPlayingButton(id: "SPTNowPlayingHeartButton") {
            writeDebugLog("[Karaoke] heart toggled via SPTNowPlayingHeartButton")
            return true
        }
        writeDebugLog("[Karaoke] heart button not found (SPTNowPlayingHeartButton) — no-op")
        return false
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

    /// Kept for diagnostics: dumps window button identifiers to the log.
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
