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
/// Heart: Like / Liked Songs — NOT a generic favourite/collection action.
/// The guessed identifier SPTNowPlayingHeartButton does not exist on-device
/// (phone log: "heart button not found … no-op"), so the button is now
/// found by scored multi-strategy matching over the same traversal the play
/// button uses (breadth-first over the main window), preferring the subtree
/// of the play button's view controller (the Now Playing screen) when the
/// play button is found. Like-related identifiers/labels score highest,
/// Spotify's newer "+" Add button next, favourite/collection only as a
/// last resort. When nothing matches, one summary debug line dumps the
/// button-like views in scope (identifier/label/traits, first 40) so the
/// real button can be identified from a phone log. The liked state is read
/// back from the matched button (selected state / accessibility label /
/// value / traits) so the header icon follows Spotify's own state.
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

    /// Toggles play/pause. Returns the playing state the icon should show
    /// (true = now playing, show the pause glyph; false = now paused, show
    /// the play glyph), or nil when neither path could act — the caller
    /// must not flip its icon then. On the controller path the target comes
    /// from the controller's own isPaused; on the button path it is the
    /// opposite of what the icon currently shows, since the tracker can lag
    /// the tap.
    @discardableResult
    static func togglePlayPause(currentIconPlaying: Bool) -> Bool? {
        PlayerHaptics.impact()
        if let object = PlayerGestures.playback {
            let player = unsafeBitCast(object, to: NowPlayingPlaybackControl.self)
            let wasPaused = player.isPaused
            player.setPaused(!wasPaused)
            writeDebugLog("[Karaoke] pause toggled via playback controller (wasPaused=\(wasPaused) targetPlaying=\(wasPaused) trackerPlaying=\(isPlaying))")
            return wasPaused
        }
        if tapNowPlayingButton(id: "SPTNowPlayingPlayButton") {
            let target = !currentIconPlaying
            writeDebugLog("[Karaoke] pause toggled via SPTNowPlayingPlayButton (targetPlaying=\(target) trackerPlaying=\(isPlaying))")
            return target
        }
        writeDebugLog("[Karaoke] pause failed: no playback controller and no SPTNowPlayingPlayButton found (trackerPlaying=\(isPlaying))")
        return nil
    }

    // MARK: - Heart (Like / Liked Songs)

    /// Last matched heart button, reused while it stays in the window so
    /// the once-a-second state refresh does not re-walk the whole window.
    private static weak var cachedHeartButton: UIView?
    /// How the cached button matched (strategy + score), for the tap log.
    private static var cachedHeartMatchInfo = "cached"

    /// The Now Playing Like/Add button, if one can be matched. Scoped to
    /// the play button's view-controller subtree first (that is the Now
    /// Playing screen; the rest of the window holds playlist rows with
    /// their own Like/Add buttons), then the whole main window — the same
    /// breadth-first traversal that finds SPTNowPlayingPlayButton. Our own
    /// karaoke overlay subtree is always excluded: its SwiftUI heart icon
    /// would otherwise match itself.
    private static func findHeartButton() -> UIView? {
        if let cached = cachedHeartButton, cached.window != nil {
            return cached
        }
        cachedHeartButton = nil
        let window = WindowHelper.shared.window
        // Both scopes are searched and the higher score wins, with a
        // bonus for the Now Playing scope: a low-scoring fallback inside
        // it must not shadow a real Like button elsewhere, and a Like
        // button on a playlist row behind must not beat the Now Playing
        // screen's own Add button.
        let scoped = nowPlayingScope(in: window).flatMap { bestHeartMatch(in: $0) }
        let global = bestHeartMatch(in: window)
        let match: HeartMatch?
        switch (scoped, global) {
        case let (scoped?, global?):
            match = scoped.score + 15 >= global.score ? scoped : global
        case let (scoped?, nil):
            match = scoped
        case let (nil, global?):
            match = global
        case (nil, nil):
            match = nil
        }
        cachedHeartButton = match?.view
        if let match {
            cachedHeartMatchInfo = "\(match.reason) score=\(match.score)"
        }
        return match?.view
    }

    /// View of the view controller that owns the play button — the Now
    /// Playing screen's subtree. Nil when the play button is absent.
    private static func nowPlayingScope(in window: UIWindow) -> UIView? {
        guard let play = window.eeveeFirst(UIView.self, where: { $0.accessibilityIdentifier == "SPTNowPlayingPlayButton" }) else {
            return nil
        }
        var responder: UIResponder? = play
        while let next = responder?.next {
            if let viewController = next as? UIViewController {
                return viewController.view
            }
            responder = next
        }
        return nil
    }

    private struct HeartMatch {
        let view: UIView
        let score: Int
        let reason: String
    }

    /// Breadth-first over `root` (same order as eeveeFirst), skipping the
    /// karaoke overlay subtree, scoring every button-like view.
    private static func bestHeartMatch(in root: UIView) -> HeartMatch? {
        var best: HeartMatch?
        var queue: [UIView] = [root]
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            if isKaraokeOverlayView(view) { continue }
            queue += view.subviews
            guard isButtonLike(view), let scored = heartScore(view) else { continue }
            if best == nil || scored.score > best!.score {
                best = HeartMatch(view: view, score: scored.score, reason: scored.reason)
            }
        }
        return best
    }

    private static func isKaraokeOverlayView(_ view: UIView) -> Bool {
        if NSStringFromClass(type(of: view)).contains("Karaoke") { return true }
        if let viewController = view.next as? UIViewController,
           NSStringFromClass(type(of: viewController)).contains("Karaoke") {
            return true
        }
        return false
    }

    private static func isButtonLike(_ view: UIView) -> Bool {
        view is UIControl || view.accessibilityTraits.contains(.button)
    }

    /// Score for a Like/Liked-Songs button, nil when the view does not look
    /// like one at all. Like beats Add ("+") beats favourite/collection.
    /// The selected trait is only a tie-breaker and a state signal — on its
    /// own it matches any selected tab or toggle, so it never qualifies a
    /// view by itself.
    private static func heartScore(_ view: UIView) -> (score: Int, reason: String)? {
        let id = (view.accessibilityIdentifier ?? "").lowercased()
        let label = (view.accessibilityLabel ?? "").lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A dislike button is a different action; never tap it as Like.
        if id.contains("dislike") || label == "dislike" { return nil }

        var score: Int?
        var reason = ""
        func offer(_ value: Int, _ why: String) {
            if score == nil || value > score! { score = value; reason = why }
        }

        if id == "sptnowplayingheartbutton" { offer(200, "exact-id") }
        if label.contains("liked songs") || label.contains("点赞的歌曲") || label.contains("喜欢的歌曲") {
            offer(190, "label-liked-songs")
        }
        if id.contains("liked") || id.contains("like") { offer(180, "id-like") }
        if label == "like" || label == "liked" || label == "unlike"
            || label.hasPrefix("like ") || label.contains("点赞") || label.contains("喜欢") {
            offer(170, "label-like")
        }
        if id.contains("heart") { offer(160, "id-heart") }
        // Spotify's newer "+" button: tapping it adds to Liked Songs.
        if label == "add" || label == "added" || label == "添加" || label == "已添加"
            || (id.contains("nowplaying") && id.contains("add")) {
            offer(140, "add-button")
        }
        // Last resort only: a generic favourite/collection button is not
        // necessarily Like, so it must lose to every strategy above.
        if id.contains("favorite") || id.contains("favourite") || id.contains("collection")
            || label.contains("favorite") || label.contains("favourite")
            || label.contains("收藏") {
            offer(80, "favorite-collection-fallback")
        }

        guard var total = score else { return nil }
        if id.contains("nowplaying") { total += 10 }
        if !view.isHidden && view.alpha > 0.01 && view.bounds.width > 0 { total += 5 }
        if view.accessibilityTraits.contains(.selected) { total += 2 }
        return (total, reason)
    }

    /// Liked state read from Spotify's own Like/Add button: a UIControl's
    /// isSelected, the selected trait, an accessibility value, or the label
    /// wording ("Remove from Liked Songs"/"Added" vs "Add to Liked
    /// Songs"/"Add"). Nil when the button (or any readable state on it) is
    /// absent — the caller then keeps its local toggle state.
    static func heartIsLiked() -> Bool? {
        guard let button = findHeartButton() else { return nil }
        return likedState(of: button)
    }

    /// Drops the cached Like button so the next lookup re-searches.
    /// Called on track change and when a post-tap read-back disagrees
    /// with the optimistic icon: Spotify may swap the button instance
    /// (per track or on state change), and a stale cached instance
    /// keeps reporting its old state forever, which pinned the header
    /// icon to one glyph.
    static func invalidateHeartButtonCache() {
        cachedHeartButton = nil
        cachedHeartMatchInfo = "cached"
    }

    /// Raw read-back values for the debug log, so a phone log shows
    /// exactly which signal (isSelected / selected trait / label /
    /// value) produced the liked state — or that none of them move
    /// when the button is tapped.
    static func heartStateDescription() -> String {
        guard let button = findHeartButton() else { return "no matched button" }
        let isSelected = (button as? UIControl).map { "\($0.isSelected)" } ?? "n/a"
        let value = button.accessibilityValue ?? "-"
        return "\(describe(button)) isSelected=\(isSelected) value=\(value) likedState=\(String(describing: likedState(of: button))) match=(\(cachedHeartMatchInfo))"
    }

    private static func likedState(of button: UIView) -> Bool? {
        // Strong label wording first: "Added"/"Remove from Liked Songs"
        // vs "Add to Liked Songs" is unambiguous, while isSelected / the
        // selected trait can be sticky on Spotify's button (the icon
        // never changed glyph even though taps registered). Weak wording
        // ("Like"/"Add") stays below isSelected: a static "Like" label
        // with a toggling isSelected is the other common pattern, and
        // reading it as not-liked would pin the icon empty.
        // Add-wording before liked-wording: "Add to Liked Songs"
        // contains "liked" but means NOT liked yet.
        let label = (button.accessibilityLabel ?? "").lowercased()
        if label.contains("remove from liked") || label == "unlike" || label == "added"
            || label.contains("已点赞") || label.contains("已添加") || label.contains("取消喜欢") {
            return true
        }
        if label.contains("add to liked") || label.contains("未点赞") {
            return false
        }
        if let control = button as? UIControl, control.isSelected {
            return true
        }
        if button.accessibilityTraits.contains(.selected) {
            return true
        }
        if label == "like" || label == "add"
            || label.contains("点赞") && !label.contains("已点赞")
            || label == "添加" || label.contains("喜欢") && !label.contains("取消") {
            return false
        }
        if let value = button.accessibilityValue?.lowercased(), !value.isEmpty {
            if value.contains("not liked") || value.contains("未点赞") || value == "0" || value == "false" {
                return false
            }
            if value.contains("liked") || value.contains("已点赞") || value == "1" || value == "true" {
                return true
            }
        }
        // Button found but no positive state: treat as not liked only
        // when it is a control whose isSelected we can trust as false.
        if button is UIControl {
            return false
        }
        return nil
    }

    /// Toggles Like via Spotify's own Like/Add button. Returns true when a
    /// button was matched and tapped; on no match it dumps the button-like
    /// views in scope to the debug log (one summary line) and returns
    /// false so the caller does not flip its icon for a no-op.
    @discardableResult
    static func toggleHeart() -> Bool {
        PlayerHaptics.impact()
        if let button = findHeartButton() {
            let description = describe(button)
            if EeveeFireTap(button) {
                writeDebugLog("[Karaoke] heart toggled via matched button (\(cachedHeartMatchInfo)) \(description) likedBefore=\(String(describing: likedState(of: button)))")
                return true
            }
            writeDebugLog("[Karaoke] heart button matched but tap did not fire \(description) — re-searching")
            cachedHeartButton = nil
            if let retry = findHeartButton(), retry !== button, EeveeFireTap(retry) {
                writeDebugLog("[Karaoke] heart toggled via re-matched button \(describe(retry))")
                return true
            }
        }
        writeDebugLog("[Karaoke] heart button not found — no-op; buttons in scope: \(buttonDump())")
        return false
    }

    private static func describe(_ view: UIView) -> String {
        let id = view.accessibilityIdentifier ?? "-"
        let label = view.accessibilityLabel ?? "-"
        return "id=\(id) label=\(label) class=\(NSStringFromClass(type(of: view))) traits=\(traitsDescription(view.accessibilityTraits)) hidden=\(view.isHidden)"
    }

    private static func traitsDescription(_ traits: UIAccessibilityTraits) -> String {
        var parts: [String] = []
        if traits.contains(.button) { parts.append("button") }
        if traits.contains(.selected) { parts.append("selected") }
        if traits.contains(.notEnabled) { parts.append("notEnabled") }
        if traits.contains(.image) { parts.append("image") }
        if traits.contains(.staticText) { parts.append("staticText") }
        return parts.isEmpty ? "-" : parts.joined(separator: "+")
    }

    /// One-line dump of the first 40 button-like views in the Now Playing
    /// scope (whole window when the play button is absent), for identifying
    /// the real Like button from a phone log after a failed match.
    private static func buttonDump() -> String {
        let window = WindowHelper.shared.window
        let root = nowPlayingScope(in: window) ?? window
        var entries: [String] = []
        var queue: [UIView] = [root]
        var index = 0
        while index < queue.count && entries.count < 40 {
            let view = queue[index]
            index += 1
            if isKaraokeOverlayView(view) { continue }
            queue += view.subviews
            guard isButtonLike(view) else { continue }
            let id = view.accessibilityIdentifier ?? ""
            let label = view.accessibilityLabel ?? ""
            guard !id.isEmpty || !label.isEmpty else { continue }
            entries.append("[\(describe(view))]")
        }
        return entries.isEmpty ? "(none)" : entries.joined(separator: " ")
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
