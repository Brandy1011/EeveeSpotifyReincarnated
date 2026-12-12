import Foundation
import Orion
import UIKit
import SwiftUI
import ObjectiveC.runtime

private var karaokeObserverRegistered = false
private let karaokeObserver = EeveeKaraokeObserver()

// didChangeState: is the confirmed real SPTPlayerObserver protocol method —
// found via binary string inspection (the type-encoding string
// `v24@0:8@"<SPTPlayerObserver>"16` next to it confirms the argument is
// exactly one object conforming to SPTPlayerObserver, matching this single-
// argument signature). This does NOT match the old, previously-assumed
// `player(_:stateDidChange:)` shape (two arguments) kept just below for
// backward compatibility with whatever older Spotify version that
// convention was originally written for — if this build's real object calls
// didChangeState:, the two-argument variants below simply never fire, which
// is harmless (extra unused @objc methods, not a conflict).
@objc final class EeveeKaraokeObserver: NSObject {
    @objc func didChangeState(_ newState: AnyObject) {
        KaraokePlaybackTracker.shared.processStateChange(state: newState)
        DispatchQueue.main.async {
            KaraokeGestureTrigger.shared.attachIfNeeded()
        }
    }

    @objc func player(_ player: AnyObject, stateDidChange newState: AnyObject) {
        KaraokePlaybackTracker.shared.processStateChange(state: newState)
        DispatchQueue.main.async {
            KaraokeGestureTrigger.shared.attachIfNeeded()
        }
    }

    @objc func player(_ player: AnyObject, stateDidChange newState: AnyObject, fromState oldState: AnyObject) {
        KaraokePlaybackTracker.shared.processStateChange(state: newState)
        DispatchQueue.main.async {
            KaraokeGestureTrigger.shared.attachIfNeeded()
        }
    }

    @objc func player(_ player: AnyObject, didEncounterError error: AnyObject) {}
    @objc func player(_ player: AnyObject, didMoveToRelativeTrack relativeIndex: Int) {}
    @objc func player(_ player: AnyObject, queueDidChange queue: AnyObject) {}
}

// Separate hook (not reusing SponsorBlock's PlayerServiceObserverHook) so the
// karaoke overlay's playback tracking works independently of whether
// SponsorBlock is enabled/active. addPlayerObserver supports multiple
// observers being registered, so this is additive and doesn't interfere
// with SponsorBlock's own observer registration.
//
// Kept as a fallback for older Spotify versions where
// SPTPlayerServiceImplementation itself might still have addPlayerObserver:
// directly (the shape this hook was originally written against). On the
// 9.1.78 IPA I inspected it doesn't — see KaraokeStateObservableProbeHook
// below for what actually replaced it on this build — so on that build this
// hook now just fails to attach (logged, harmless), the same outcome as
// before this was diagnosed.
class KaraokePlayerServiceObserverHook: ClassHook<NSObject> {
    typealias Group = KaraokeGroup

    // "SPTPlayerServiceImplementation" alone stopped resolving as of the
    // 9.1.78 IPA I was given to inspect — `NSClassFromString` on that bare
    // name returned nil, which meant this hook silently never attached, the
    // karaoke observer never registered, KaraokePlaybackTracker's
    // currentTrackId() stayed nil forever, and the Word-Synced button never
    // showed even with syllable lyrics confirmed fetched and stored (its own
    // "hasData" gate depends on that trackId). Binary inspection turned up
    // the class still present, just now apparently exported under Swift's
    // older mangled ObjC name instead of the plain one — the same situation
    // this codebase already has a precedent for elsewhere (see
    // "_TtC21Settings_PlatformImpl26SettingsListViewController" in
    // Tweak.x.swift, a different class hitting the same kind of rename).
    // Trying the legacy name first preserves whatever older Spotify version
    // this originally targeted; falling back to the mangled one is what
    // should recover it on 9.1.78. If NEITHER resolves on some future
    // version, this returns the legacy name as the last resort — same
    // silent-no-op outcome as before, not a new failure mode.
    static var targetName: String {
        if NSClassFromString("SPTPlayerServiceImplementation") != nil {
            return "SPTPlayerServiceImplementation"
        }
        if NSClassFromString("_TtC17Player_CommonImpl30SPTPlayerServiceImplementation") != nil {
            return "_TtC17Player_CommonImpl30SPTPlayerServiceImplementation"
        }
        return "SPTPlayerServiceImplementation"
    }

    func addPlayerObserver(_ observer: AnyObject) {
        orig.addPlayerObserver(observer)
        if !karaokeObserverRegistered {
            karaokeObserverRegistered = true
            writeDebugLog("[Karaoke] registering playback observer on service")
            orig.addPlayerObserver(karaokeObserver)
        }
    }
}

struct KaraokeGroup: HookGroup {}

private var didDumpStateObservable = false

// provideStateObservable() is the real, currently-used method on this class
// (confirmed via the [KaraokeProbe] PlayerService(...) dump from
// activateKaraokeHooks below) — addPlayerObserver:/removePlayerObserver:
// don't exist on SPTPlayerServiceImplementation itself at all anymore.
// What it returns is a live SPTEsperantoPlayer instance (confirmed via the
// [KaraokeProbe] stateObservable dump this hook produces below), and THAT
// object is what actually has addPlayerObserver:/removePlayerObserver: —
// registering directly on it here, rather than waiting for Spotify's own UI
// to call addPlayerObserver: on it first, since there's no guarantee of
// exactly when (or whether, e.g. if the relevant screen is never opened)
// that would happen on its own.
//
// .perform(_:with:) rather than a typed method call: we only have this as
// AnyObject (Orion's own generic capture, matching provideStatefulPlayer's
// pattern elsewhere), and addPlayerObserver: is confirmed (via the dump) to
// exist and take exactly one object argument, so this is a safe, ordinary
// Objective-C message send — not a guess at an unconfirmed selector.
class KaraokeStateObservableProbeHook: ClassHook<NSObject> {
    typealias Group = KaraokeGroup
    static var targetName: String { KaraokePlayerServiceObserverHook.targetName }

    func provideStateObservable() -> AnyObject {
        let observable = orig.provideStateObservable()
        if !didDumpStateObservable {
            didDumpStateObservable = true
            karaokeDumpClassMethods("stateObservable", of: observable)
        }
        if !karaokeObserverRegistered {
            karaokeObserverRegistered = true
            writeDebugLog("[Karaoke] registering playback observer on SPTEsperantoPlayer via provideStateObservable")
            _ = observable.perform(Selector(("addPlayerObserver:")), with: karaokeObserver)
        }
        return observable
    }
}

func activateKaraokeHooks() {
    _ = LyricsLaunchSource.value
    // Mirrors the same two-name fallback as KaraokePlayerServiceObserverHook
    // above — this is only the startup diagnostic log, but it should report
    // the same "found" outcome as whichever name the hook itself resolves,
    // or the log becomes actively misleading (saying "missing" right above
    // a hook that then attaches fine).
    let legacyName = "SPTPlayerServiceImplementation"
    let mangledName = "_TtC17Player_CommonImpl30SPTPlayerServiceImplementation"
    let resolvedClass: AnyClass? = NSClassFromString(legacyName) ?? NSClassFromString(mangledName)
    let resolvedName = resolvedClass.map { NSStringFromClass($0) }
    writeDebugLog("[Karaoke] activate: class=\(resolvedName ?? "<missing>")")
    KaraokeGroup().activate()
    writeDebugLog("[Karaoke] hook group activated")

    // -addPlayerObserver: exists on this class (Orion found it enough to
    // report a hook failure rather than a missing-target error — see
    // KaraokePlayerServiceObserverHook's comment) but doesn't actually
    // attach, which most likely means the real observer-registration API
    // has moved elsewhere (possibly the generic SPTObserverManager<Protocol>
    // pattern also seen in this binary) rather than living on this class in
    // the shape Orion expects. This dumps the class's real, complete method
    // table — no live instance needed, `class_copyMethodList` works
    // directly on the Class — so the next debug log shows exactly what IS
    // callable here instead of guessing at another selector blind.
    if let resolvedClass = resolvedClass {
        karaokeDumpClassMethods("PlayerService(\(resolvedName ?? "?"))", ofClass: resolvedClass)
    }

    activateKaraokeFooterButton()

    // Native player word sweep: only when Spotify's lyrics preview
    // view class exists on this build.
    if NSClassFromString(KaraokePlayerSweepHook.targetName) != nil {
        KaraokePlayerSweepGroup().activate()
        writeDebugLog("[Karaoke] player sweep hook activated")
    } else {
        writeDebugLog("[Karaoke] player sweep: CanvasNowPlayingLyricsView missing, discovery scan only")
    }
    // The single-line preview also exists in the plain cover layout
    // (no Canvas video) under a different view class that the hook
    // above never registers, so the sweep timer + hierarchy
    // discovery run unconditionally from activation.
    KaraokePlayerSweep.shared.start()
}

// MARK: - Native player lyrics source replacement + karaoke sweep
//
// Brandy (2026-12-11): replace Spotify's native lyrics SOURCE with
// ours — Qishui/QQ/NetEase word-by-word priority, Kugou line
// fallback — not just recolour Spotify's line. The data layer
// already swaps the color-lyrics payload (toSpotifyLyricsData), but
// on chain failure/timeout Spotify's own buffer is replayed, and
// the Canvas preview may not read that payload at all, so the
// native line could still show Spotify's text or nothing. This
// closes that gap at the label: when our chain has a hit for the
// current track, the preview label's text is set to OUR current
// line (Simplified) on the 0.1s timer, re-applied whenever
// Spotify writes its own text back, with the word sweep painted on
// top when real syllable timing exists (line-only Kugou shows
// plain). No hit, or 禁用歌词替换 on, restores/leaves the native
// text untouched — no lyrics is better than wrong lyrics.
// Spotify's lyrics preview view class is known
// (CanvasNowPlayingLyricsView, already hooked by PlayerDeclutter),
// but its internal label structure is not, so label choice is
// conservative: a previously claimed label, else an exact match
// with one of our lines, else the only label, else the longest
// non-empty label. First application and the label inventory go to
// the debug log so her log confirms the internal structure.

struct KaraokePlayerSweepGroup: HookGroup {}

class KaraokePlayerSweepHook: ClassHook<UIView> {
    typealias Group = KaraokePlayerSweepGroup
    static let targetName = "_TtC17Canvas_CommonImpl26CanvasNowPlayingLyricsView"

    func layoutSubviews() {
        orig.layoutSubviews()
        KaraokePlayerSweep.shared.register(target)
    }

    func didMoveToWindow() {
        orig.didMoveToWindow()
        if target.window != nil {
            KaraokePlayerSweep.shared.register(target)
        }
    }
}

final class KaraokePlayerSweep {
    static let shared = KaraokePlayerSweep()

    private var views: [WeakView] = []
    private var timer: Timer?
    private var didLogApply = false
    private var didLogLabels = false
    private var lastGuardState = ""
    private var lastDiscovery: CFTimeInterval = 0
    private var lastDiscoveryLog = ""
    private var lastClaimModeLog = ""
    // Fill-mode latch (Brandy 2026-12-12: 原生单行时而逐字时而逐行).
    // The overlay used to be gated per LINE (syllables > 1), so a
    // word-timed song tore the overlay down and repainted flat
    // white on every one-syllable line (short exclamation, ♪, a
    // line the source merged whole), then remounted on the next —
    // alternating 逐字 / 整行白 within one song. The mode is now
    // decided per TRACK: once a track shows real word timing the
    // overlay stays for the whole track (one-syllable lines render
    // through it too, filling as one unit); a line-only track
    // stays line-only. A republished DTO may upgrade line ->
    // overlay mid-track, never downgrade.
    private var overlayLatchedTrackId: String?
    // Transient overlay mount failure (label width collapses or
    // superview vanishes for a tick during pager layout/reuse)
    // must not tear a mounted overlay down to the stepwise sweep
    // and remount next tick. Keep the mounted overlay through a
    // short grace window; only a sustained failure falls back.
    private var overlayFailSince: [ObjectIdentifier: CFTimeInterval] = [:]
    // Lyrics-gap grace: a same-track re-fetch can settle-remove
    // the DTO for a moment before republishing; restoring the
    // native line and remounting around that gap flickers.
    private var lastLyricsPresentAt: CFTimeInterval = 0
    private var lastLyricsTrackId: String?
    // Claim-switch hysteresis: the discovered pager cells are
    // re-ranked by label text every 0.1s tick, and Spotify
    // rewriting cell texts during a page scroll could flip the
    // chosen cell back and forth, restoring/remounting the
    // overlay each flip. A switch away from the claimed cell
    // must win for several consecutive ticks first.
    private var pendingClaimSwitchKey: ObjectIdentifier?
    private var pendingClaimSwitchTicks = 0

    // One claimed preview label: what Spotify had there before we
    // replaced it (restored when our chain has no hit or replacement
    // is switched off) and what we last wrote (so Spotify writing its
    // own text back is detected and re-replaced, while our own write
    // is not mistaken for Spotify's).
    private struct Claim {
        weak var label: UILabel?
        var originalText: String?
        var originalAttributed: NSAttributedString?
        var trackId: String
        var appliedText: String
        var appliedSungCount: Int
        // Word-by-word overlay (KaraokeNativeLineView hosted over
        // the label, label alpha-hidden). Stored as UIViewController
        // because the hosted SwiftUI view is iOS 15+ while this
        // sweep is not availability-gated. overlayKey identifies
        // the root view currently installed, so the 0.1s timer only
        // swaps it when line/track/geometry actually changes.
        var overlayController: UIViewController?
        var overlayKey: String = ""
        var originalAlpha: CGFloat = 1
    }
    private var claims: [ObjectIdentifier: Claim] = [:]

    private final class WeakView {
        weak var view: UIView?
        // true: found by hierarchy discovery (plain-cover preview);
        // false: registered by the Canvas hook. Discovery views are
        // re-validated every scan and dropped when they stop
        // looking like the single-line preview.
        let discovered: Bool
        // Discovery penalty score (lower = more preview-like);
        // tick claims the best-scoring discovered container.
        var score: Int
        // Last discovery scan that accepted this container; a
        // claimed container gets a grace window after its last
        // acceptance instead of being dropped (and its overlay
        // unmounted) on one transient score/cluster change.
        var lastAcceptedAt: CFTimeInterval = 0
        init(_ view: UIView, discovered: Bool, score: Int = 0) {
            self.view = view
            self.discovered = discovered
            self.score = score
        }
    }

    func start() {
        DispatchQueue.main.async {
            guard self.timer == nil else { return }
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            writeDebugLog("[Karaoke] player sweep timer started (nativeLineKaraoke=\(UserDefaults.karaokeOptions.nativeLineKaraoke))")
        }
    }

    func register(_ view: UIView, discovered: Bool = false, score: Int = 0) {
        let add = {
            self.views.removeAll { $0.view == nil }
            if let existing = self.views.first(where: { $0.view === view }) {
                existing.score = score
                if discovered { existing.lastAcceptedAt = CACurrentMediaTime() }
            } else {
                let entry = WeakView(view, discovered: discovered, score: score)
                if discovered { entry.lastAcceptedAt = CACurrentMediaTime() }
                self.views.append(entry)
                let windowFrame = view.convert(view.bounds, to: nil)
                writeDebugLog("[Karaoke] player sweep registered \(discovered ? "discovered" : "canvas") view \(type(of: view)) windowFrame \(windowFrame) labels \(self.labels(in: view).count)")
            }
            self.start()
        }
        if Thread.isMainThread { add() } else { DispatchQueue.main.async(execute: add) }
    }

    // Plain cover layout (no Canvas): the single-line preview lives
    // in some other Lyrics-named container the Canvas hook never
    // sees. Scan the key window once a second for it.
    //
    // The full-lyrics CARD below the controls is the trap (user
    // screenshot 2026-12-12, redesign-86): every card line is its
    // own Lyrics-named container holding one label, so the old
    // scan (Lyrics class, width > 100, 1-3 labels) registered
    // every line and the sweep rewrote each one to the current
    // line — the whole card became the same line repeated.
    // fc32429 then hard-rejected on height/font/labels/ancestor/
    // button guesses and the plain-cover preview stopped being
    // claimed at all (user screenshot redesign-87: single line
    // flat white, card fine) — one of those guesses does not
    // hold for the real preview container. So only traits that
    // cannot be one preview line hard-reject (0 or 4+ labels,
    // narrow, offscreen, centre below the upper 3/4, page-tall,
    // huge font); everything else is a penalty score and tick()
    // claims the single best-scoring discovered container.
    // The card stays safe on the structural defenses, not the
    // guesses: its lines form a vertical stack of >= 3 similar
    // containers (rejected as a group), and at most ONE
    // discovered container is ever claimed, only when no Canvas
    // preview is visible — a heuristic miss can touch at most
    // one stray label, never the whole card.
    private func discoverViews() {
        let now = CACurrentMediaTime()
        guard now - lastDiscovery >= 1 else { return }
        lastDiscovery = now
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return }
        var found: [UIView] = []
        func walk(_ view: UIView) {
            let name = String(describing: type(of: view))
            if name.contains("Karaoke") || name.contains("Hosting") { return }
            if name.contains("Lyrics"), !view.isHidden, view.alpha > 0.01 {
                found.append(view)
            }
            for subview in view.subviews { walk(subview) }
        }
        walk(window)
        // Keep only innermost containers so a Lyrics page wrapping
        // the preview does not claim unrelated labels.
        let innermost = found.filter { candidate in
            !found.contains { other in
                other !== candidate && other.isDescendant(of: candidate)
            }
        }
        // Assess each candidate: hard rejection only for traits
        // that cannot be one preview line; the rest is a penalty
        // score (see the comment above discoverViews).
        var scored: [(view: UIView, score: Int, penalties: String)] = []
        var rejected: [(view: UIView, reason: String)] = []
        for candidate in innermost {
            let assessment = discoveryAssessment(candidate, window: window)
            if let reason = assessment.hardReason {
                rejected.append((candidate, reason))
            } else {
                scored.append((candidate, assessment.score, assessment.penalties))
            }
        }
        // Stacked-list rejection: group candidates that sit
        // directly under each other at similar x/width; a group
        // of 3+ is the lyrics card's lines, not a preview. This
        // runs on the whole scored pool, so card lines are
        // dropped as a group whatever their individual scores.
        let sorted = scored.sorted {
            $0.view.convert($0.view.bounds, to: nil).minY
                < $1.view.convert($1.view.bounds, to: nil).minY
        }
        var clusters: [[(view: UIView, score: Int, penalties: String)]] = []
        for candidate in sorted {
            let frame = candidate.view.convert(candidate.view.bounds, to: nil)
            if var last = clusters.last, let previous = last.last {
                let previousFrame = previous.view.convert(previous.view.bounds, to: nil)
                if frame.minY - previousFrame.maxY < 80,
                   abs(frame.minX - previousFrame.minX) < 24,
                   abs(frame.width - previousFrame.width) < 40 {
                    last.append(candidate)
                    clusters[clusters.count - 1] = last
                    continue
                }
            }
            clusters.append([candidate])
        }
        var accepted: [(view: UIView, score: Int, penalties: String)] = []
        for cluster in clusters {
            // Device log 2026-12-12 (redesign-89): the plain-cover
            // preview is itself a vertical pager of 100pt-tall
            // LyricsLabelsView cells (y 443/543/643/643, 392 wide,
            // 2 labels) — the visible one sits at y 543 under the
            // cover. Rejecting the whole stack left accepted=[]
            // and the single line flat white. Lyrics-card rows
            // are 33.7pt tall (368 wide), so a stack of 80–120pt
            // containers is the preview pager, not the card:
            // accept it and let tick() claim the one cell whose
            // label shows the current line. Short-row stacks
            // (the card) are still rejected as a group.
            let isPreviewPager = cluster.count >= 3 && cluster.allSatisfy {
                (80...120).contains($0.view.bounds.height)
            }
            if cluster.count >= 3 && !isPreviewPager {
                for candidate in cluster {
                    rejected.append((candidate.view, "stacked-list(\(cluster.count))"))
                }
            } else {
                accepted.append(contentsOf: cluster.map { candidate in
                    isPreviewPager
                        ? (candidate.view, candidate.score,
                           candidate.penalties.isEmpty
                               ? "preview-pager"
                               : candidate.penalties + "+preview-pager")
                        : candidate
                })
            }
        }
        // A lone candidate still needs to look more like a
        // preview than a card row; beyond this score it is left
        // alone (native line stays Spotify's, card untouched).
        accepted = accepted.filter { candidate in
            if candidate.score > 6 {
                rejected.append((candidate.view,
                                 "score=\(candidate.score)[\(candidate.penalties)]"))
                return false
            }
            return true
        }
        accepted.sort {
            ($0.score, $0.view.convert($0.view.bounds, to: nil).minY)
                < ($1.score, $1.view.convert($1.view.bounds, to: nil).minY)
        }
        // Log accepted containers (with score/penalties) and
        // rejection reasons whenever the picture changes
        // (class/reason signature, so plain scrolling does not
        // spam the log).
        let signature = accepted.map {
            "\(type(of: $0.view)):\($0.score)[\($0.penalties)]"
        }.joined(separator: ",")
            + "|" + rejected.map { "\(type(of: $0.view)):\($0.reason)" }.sorted().joined(separator: ",")
        if signature != lastDiscoveryLog, !accepted.isEmpty || !rejected.isEmpty {
            lastDiscoveryLog = signature
            let acceptedText = accepted.map {
                "\(type(of: $0.view)) frame \($0.view.convert($0.view.bounds, to: nil)) labels \(labels(in: $0.view).count) score \($0.score)[\($0.penalties)]"
            }.joined(separator: ", ")
            let rejectedText = rejected.map {
                "\(type(of: $0.view)) frame \($0.view.convert($0.view.bounds, to: nil)) labels \(labels(in: $0.view).count) rejected \($0.reason)"
            }.joined(separator: ", ")
            writeDebugLog("[Karaoke] player sweep discovery: accepted [\(acceptedText)] rejected [\(rejectedText)]")
        }
        syncDiscovered(accepted.map { ($0.view, $0.score) })
    }

    // Assess a Lyrics container as the single-line preview.
    // hardReason: cannot be one preview line at all. Otherwise a
    // penalty score — every fc32429 hard check that may have
    // misfired on the real preview (tall two-line-capable
    // container, larger font, a tap button over the line, a
    // cell/collection or card-named ancestor in the Now Playing
    // hierarchy) only makes the container less preferred, and
    // the penalties string says exactly which traits it has.
    private func discoveryAssessment(_ view: UIView, window: UIWindow)
        -> (hardReason: String?, score: Int, penalties: String) {
        let viewLabels = labels(in: view)
        if !(1...3).contains(viewLabels.count) {
            return ("labels=\(viewLabels.count)", 0, "")
        }
        if view.bounds.width <= 100 {
            return ("width=\(Int(view.bounds.width))", 0, "")
        }
        if view.bounds.height > 160 {
            return ("height=\(Int(view.bounds.height))", 0, "")
        }
        let maxFont = viewLabels.compactMap({ $0.font?.pointSize }).max() ?? 0
        if maxFont > 40 {
            return ("font=\(Int(maxFont))", 0, "")
        }
        let frame = view.convert(view.bounds, to: nil)
        if frame.maxY <= 0 || frame.minY >= window.bounds.height {
            return ("offscreen", 0, "")
        }
        if frame.midY > window.bounds.height * 0.75 {
            return ("lower-screen", 0, "")
        }
        var score = 0
        var penalties: [String] = []
        // Height is the preview's signature, not a defect: the
        // real plain-cover preview container is 100pt tall
        // (device log 2026-12-12), while lyrics-card rows are
        // 33.7pt. Penalising height>64 pushed the preview to
        // score 7 (height+lower-half+cell-ancestor) and it was
        // rejected; penalise short card-like rows instead, and
        // only truly tall containers.
        if view.bounds.height > 120 {
            score += 2
            penalties.append("height=\(Int(view.bounds.height))")
        }
        if view.bounds.height < 50 {
            score += 3
            penalties.append("short-row=\(Int(view.bounds.height))")
        }
        if maxFont > 27 {
            score += 2
            penalties.append("font=\(Int(maxFont))")
        }
        if viewLabels.count == 3 {
            score += 1
            penalties.append("labels=3")
        }
        if frame.midY > window.bounds.height * 0.5 {
            score += 2
            penalties.append("lower-half")
        }
        let name = String(describing: type(of: view))
        if name.contains("Cell") || name.contains("Card") {
            score += 3
            penalties.append("cell/card-class")
        }
        var ancestor = view.superview
        var sawCellAncestor = false
        var sawCardAncestor = false
        while let current = ancestor {
            if current is UICollectionViewCell || current is UITableViewCell
                || current is UICollectionView || current is UITableView {
                sawCellAncestor = true
            }
            let ancestorName = String(describing: type(of: current))
            if ancestorName.contains("LyricsCard")
                || ancestorName.contains("FullLyrics")
                || ancestorName.contains("LyricsList")
                || ancestorName.contains("LyricsPage")
                || ancestorName.contains("LyricsCollection") {
                sawCardAncestor = true
            }
            ancestor = current.superview
        }
        if sawCellAncestor {
            score += 3
            penalties.append("cell/collection-ancestor")
        }
        if sawCardAncestor {
            score += 3
            penalties.append("card-ancestor")
        }
        func containsListOrButton(_ view: UIView) -> Bool {
            for subview in view.subviews {
                if subview is UIScrollView || subview is UIButton {
                    return true
                }
                if containsListOrButton(subview) { return true }
            }
            return false
        }
        if containsListOrButton(view) {
            score += 2
            penalties.append("contains-scroll/button")
        }
        return (nil, score, penalties.joined(separator: "+"))
    }

    // Reconcile registered discovery views with the latest scan:
    // views that no longer pass (scrolled into the card area,
    // turned out to be card lines) are dropped and any label
    // claimed inside them is handed back untouched.
    private func syncDiscovered(_ accepted: [(view: UIView, score: Int)]) {
        let now = CACurrentMediaTime()
        let stale = views.filter { entry in
            guard entry.discovered else { return false }
            if let view = entry.view,
               accepted.contains(where: { $0.view === view }) {
                return false
            }
            // Grace for the container holding the live claim: one
            // scan rejecting it (score drift as the pager scrolls,
            // cluster regrouping with card rows) used to restore
            // the native line and unmount the overlay, then the
            // next scan remounted — visible 逐字/逐行 flicker.
            // Keep it while it is still in a window and was
            // accepted within the last 3s; tick() still only
            // claims it while visible, and the untouched-claim
            // sweep hands it back once truly gone.
            if let view = entry.view, view.window != nil,
               now - entry.lastAcceptedAt < 3,
               claims.values.contains(where: { claim in
                   claim.label.map { $0.isDescendant(of: view) } ?? false
               }) {
                return false
            }
            return true
        }
        if !stale.isEmpty {
            let staleViews = stale.compactMap(\.view)
            views.removeAll { entry in
                stale.contains { $0 === entry }
            }
            for (key, claim) in Array(claims) {
                if let label = claim.label,
                   staleViews.contains(where: { label.isDescendant(of: $0) }) {
                    restore(claim, reason: "discovery-dropped")
                    claims.removeValue(forKey: key)
                }
            }
        }
        for entry in accepted {
            register(entry.view, discovered: true, score: entry.score)
        }
    }

    private func labels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        for subview in view.subviews {
            if let label = subview as? UILabel {
                result.append(label)
            }
            result.append(contentsOf: labels(in: subview))
        }
        return result
    }

    // Hand every claimed label back to Spotify, but only if it still
    // shows our text — if Spotify already wrote something newer,
    // that newer text wins and is left alone.
    private func restoreAll(reason: String) {
        for claim in claims.values { restore(claim, reason: reason) }
        claims.removeAll()
    }

    private func restore(_ claim: Claim, reason: String) {
        if claim.overlayController != nil {
            writeDebugLog("[Karaoke] native line overlay unmounted reason=\(reason) track=\(claim.trackId)")
        }
        // Overlay teardown and alpha restore are unconditional:
        // in overlay mode the label still holds Spotify's own
        // text, so the text-match guard below would skip it and
        // leave the native line invisible.
        claim.overlayController?.view.removeFromSuperview()
        guard let label = claim.label else { return }
        label.alpha = claim.originalAlpha
        guard label.text?.trimmingCharacters(in: .whitespaces) == claim.appliedText
        else { return }
        if let originalAttributed = claim.originalAttributed {
            label.attributedText = originalAttributed
        } else {
            label.text = claim.originalText
        }
    }

    // Pin the word-by-word overlay over the claimed label. Returns
    // false when the overlay cannot mount (pre-iOS 15, label not in
    // a hierarchy yet) so the caller falls back to the stepwise
    // attributed sweep for this tick.
    private func applyOverlay(label: UILabel, key: ObjectIdentifier,
                              line: KaraokeLineDto, lyrics: KaraokeLyricsDto,
                              targetText: String) -> Bool {
        guard #available(iOS 15.0, *), let superview = label.superview,
              label.bounds.width > 10 else { return false }
        let options = UserDefaults.karaokeOptions
        var displayLine = line
        if options.simplifyChinese {
            displayLine.syllables = line.syllables.map {
                var syllable = $0
                syllable.text = syllable.text.simplifiedChinese
                return syllable
            }
        }
        let direction = displayLine.strongDirection
        let layout = KaraokeLineLayout(
            words: displayLine.words,
            isRTL: direction.map { $0 == .rightToLeft } ?? lyrics.isRTL
        )
        let fontSize = label.font?.pointSize ?? 20
        let width = label.bounds.width
        let overlayKey = "\(claims[key]?.trackId ?? "")|\(line.startMs)|\(Int(width))|\(Int(fontSize))|\(options.simplifyChinese)"
        let rootView = KaraokeNativeLineView(
            layout: layout,
            width: width,
            fontSize: fontSize,
            syncOffsetMs: Int(options.syncOffsetSeconds * 1000)
        )
        let controller: UIHostingController<KaraokeNativeLineView>
        if let existing = claims[key]?.overlayController as? UIHostingController<KaraokeNativeLineView> {
            controller = existing
            if claims[key]?.overlayKey != overlayKey {
                controller.rootView = rootView
            }
        } else {
            controller = UIHostingController(rootView: rootView)
            controller.view.backgroundColor = .clear
            controller.view.isUserInteractionEnabled = false
            claims[key]?.overlayController = controller
            writeDebugLog("[Karaoke] native line karaoke overlay mounted (label frame \(label.frame), font \(fontSize)pt, syllables=\(line.syllables.count))")
        }
        if controller.view.superview !== superview {
            superview.addSubview(controller.view)
            // Pin to the label with constraints instead of copying
            // its frame on the 0.1s sweep tick: the preview is a
            // vertical pager, and frame-copying made the overlay
            // follow the pager's scroll in 0.1s steps (visible
            // judder at every line change). Constraints track the
            // label continuously through scroll and rotation.
            // Padded vertically for the glow/scale pop.
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                controller.view.leadingAnchor.constraint(equalTo: label.leadingAnchor, constant: -2),
                controller.view.trailingAnchor.constraint(equalTo: label.trailingAnchor, constant: 2),
                controller.view.topAnchor.constraint(equalTo: label.topAnchor, constant: -10),
                controller.view.bottomAnchor.constraint(equalTo: label.bottomAnchor, constant: 10),
            ])
        }
        label.alpha = 0
        claims[key]?.overlayKey = overlayKey
        claims[key]?.appliedText = targetText
        claims[key]?.appliedSungCount = -1
        return true
    }

    private func logClaimMode(_ mode: String, trackId: String,
                              line: KaraokeLineDto, lyrics: KaraokeLyricsDto) {
        let entry = "\(mode)|\(trackId)|\(line.startMs)"
        guard entry != lastClaimModeLog else { return }
        lastClaimModeLog = entry
        let wordLines = lyrics.lines.filter { $0.syllables.count > 1 }.count
        writeDebugLog("[Karaoke] native line claim mode=\(mode) key=\(trackId) line='\(line.plainText)' syllables=\(line.syllables.count) wordLines=\(wordLines)/\(lyrics.lines.count) latched=\(overlayLatchedTrackId == trackId) provider=\(lyrics.providerName ?? "?")")
    }

    private func tick() {
        views.removeAll { $0.view == nil }
        claims = claims.filter { $0.value.label != nil }
        discoverViews()

        // 禁用歌词替换: native source stays Spotify's.
        let replacing = UserDefaults.lyricsSource.isReplacingLyrics
        // Read lyrics by the custom view's display key while it is
        // live (synthetic Now Playing key included), not only by
        // the tracker id: after the custom view followed a track
        // change onto the synthetic key, the tracker was still
        // stuck on the previous song, so returning to the native
        // player left the single line on the old song's lyrics
        // even though cover/lyrics had switched in the custom
        // view. liveDisplayKey drops the remembered key once the
        // tracker reports a different song, so normal playback
        // (tracker in step) is unaffected. Claim/latch below key
        // off this same id, so the switch clears the per-track
        // latch and remounts the overlay on the new line.
        let trackerTrackId = KaraokePlaybackTracker.shared.currentTrackId()
        let displayKey = KaraokeLyricsStore.shared.liveDisplayKey(trackerTrackId: trackerTrackId)
        let trackId = displayKey ?? trackerTrackId
        let lyrics = trackId.flatMap { KaraokeLyricsStore.shared.lyrics(forTrackId: $0) }
        let guardState = "views=\(views.count) replacing=\(replacing) track=\(trackId ?? "nil") tracker=\(trackerTrackId ?? "nil") display=\(displayKey ?? "nil") lyrics=\(lyrics?.lines.count ?? -1) nativeLine=\(UserDefaults.karaokeOptions.nativeLineKaraoke)"
        if guardState != lastGuardState {
            lastGuardState = guardState
            writeDebugLog("[Karaoke] player sweep state: \(guardState)")
        }
        if replacing, let trackId = trackId,
           let lyrics = lyrics, !lyrics.lines.isEmpty {
            lastLyricsPresentAt = CACurrentMediaTime()
            lastLyricsTrackId = trackId
        }
        guard replacing, let trackId = trackId,
              let lyrics = lyrics, !lyrics.lines.isEmpty else {
            // Same-track lyrics gap (re-fetch settle-remove before
            // republish): keep the mounted overlay for up to 2s
            // instead of restoring the native plain line and
            // remounting around the gap. Track change, replacement
            // switched off, or a longer gap restores immediately.
            if replacing, let trackId = trackId,
               lastLyricsTrackId == trackId,
               CACurrentMediaTime() - lastLyricsPresentAt < 2,
               claims.values.contains(where: {
                   $0.trackId == trackId && $0.overlayController != nil
               }) {
                return
            }
            restoreAll(reason: !replacing ? "replacement-off"
                : trackId == nil ? "no-track" : "no-lyrics")
            return
        }

        // Line selection must use the same clock as the overlay
        // fill (position + sync offset): selecting on the raw
        // position while the fill ran offset left the outgoing
        // line fully sung flat-white for the offset duration at
        // every line boundary (or swapped early unsung).
        let positionMs = KaraokePlaybackTracker.shared.currentPositionMs()
            + Int(UserDefaults.karaokeOptions.syncOffsetSeconds * 1000)
        // Before the first line starts, show that first line unsung,
        // like the native preview does during an intro.
        guard let line = lyrics.lines.last(where: { positionMs >= $0.startMs })
                ?? lyrics.lines.first else { return }

        // Build the Simplified plain text with each syllable's range,
        // mirroring KaraokeSyllableDto.plainText spacing.
        var plain = ""
        var ranges: [(range: NSRange, endMs: Int)] = []
        var previousIsPartOfWord = false
        for syllable in line.syllables {
            if !plain.isEmpty && !previousIsPartOfWord {
                plain += " "
            }
            let text = syllable.text.simplifiedChinese
            let location = (plain as NSString).length
            plain += text
            ranges.append((NSRange(location: location, length: (text as NSString).length), syllable.endMs))
            previousIsPartOfWord = syllable.isPartOfWord
        }
        let targetText = plain.trimmingCharacters(in: .whitespaces)
        guard !targetText.isEmpty else {
            restoreAll(reason: "empty-line")
            return
        }
        // Only real word timing sweeps: a line-synced DTO has one
        // whole-line syllable, shown plain white (Kugou fallback).
        let sungCount = line.syllables.count > 1
            ? ranges.filter { positionMs >= $0.endMs }.count
            : ranges.count

        // Every line of ours, for recognising a label Spotify already
        // filled from the replaced color-lyrics payload.
        let ourLineTexts = Set(lyrics.lines.map {
            $0.plainText.simplifiedChinese.trimmingCharacters(in: .whitespaces)
        })

        // Claim at most one preview: visible Canvas containers
        // win; otherwise only the best-scoring discovered
        // container (topmost on a tie). Never sweep every
        // discovered container — that is what rewrote every
        // lyrics-card line to the current line.
        let visible = views.filter { entry in
            guard let view = entry.view else { return false }
            return view.window != nil && !view.isHidden && view.alpha > 0.01
        }
        let canvasViews = visible.filter { !$0.discovered }
        // The preview pager holds several 100pt cells (previous /
        // current / next line, some under the cover): claim the
        // cell whose label already shows the current line, not
        // merely the topmost. Score breaks ties (preview ~5 vs
        // short card row 6+), then topmost.
        func textMatchRank(_ entry: WeakView) -> Int {
            guard let view = entry.view else { return 2 }
            let texts = labels(in: view).map {
                ($0.text ?? "").simplifiedChinese
                    .trimmingCharacters(in: .whitespaces)
            }
            if texts.contains(targetText) { return 0 }
            if texts.contains(where: { ourLineTexts.contains($0) }) { return 1 }
            return 2
        }
        let discoveredViews = visible.filter { $0.discovered }.sorted {
            (textMatchRank($0), $0.score,
             $0.view?.convert($0.view?.bounds ?? .zero, to: nil).minY ?? 0)
                < (textMatchRank($1), $1.score,
                   $1.view?.convert($1.view?.bounds ?? .zero, to: nil).minY ?? 0)
        }
        // Claim stickiness: if the best cell is not the one
        // holding the live claim, it must keep winning for 3
        // consecutive ticks (0.3s) before the claim moves.
        // Legit pager advances satisfy that quickly; a one-tick
        // text-rank flip during Spotify's cell rewrite does not,
        // so the overlay no longer unmounts/remounts on flips.
        // No live claim, or the claimed cell no longer visible,
        // switches immediately.
        var chosenDiscovered = discoveredViews.first
        if canvasViews.isEmpty, let best = discoveredViews.first,
           let bestView = best.view,
           let claimedEntry = discoveredViews.first(where: { entry in
               entry.view.map { view in
                   claims.values.contains { claim in
                       claim.label.map { $0.isDescendant(of: view) } ?? false
                   }
               } ?? false
           }),
           claimedEntry.view !== bestView {
            let bestKey = ObjectIdentifier(bestView)
            if pendingClaimSwitchKey == bestKey {
                pendingClaimSwitchTicks += 1
            } else {
                pendingClaimSwitchKey = bestKey
                pendingClaimSwitchTicks = 1
            }
            if pendingClaimSwitchTicks < 3 {
                chosenDiscovered = claimedEntry
            } else {
                writeDebugLog("[Karaoke] native line claim switch confirmed after \(pendingClaimSwitchTicks) ticks")
                pendingClaimSwitchKey = nil
                pendingClaimSwitchTicks = 0
            }
        } else {
            pendingClaimSwitchKey = nil
            pendingClaimSwitchTicks = 0
        }
        let activeViews = canvasViews.isEmpty
            ? [chosenDiscovered].compactMap { $0 } : canvasViews
        var touchedClaims: Set<ObjectIdentifier> = []

        for weakView in activeViews {
            guard let view = weakView.view, view.window != nil,
                  !view.isHidden, view.alpha > 0.01 else { continue }
            let allLabels = labels(in: view)
            if !didLogLabels {
                didLogLabels = true
                let texts = allLabels.map { "'\($0.text ?? "")'" }.joined(separator: ", ")
                writeDebugLog("[Karaoke] player lyrics source: \(allLabels.count) labels in lyrics preview: \(texts)")
            }
            guard !allLabels.isEmpty else { continue }

            let label = allLabels.first { claims[ObjectIdentifier($0)] != nil }
                ?? allLabels.first {
                    ourLineTexts.contains($0.text?.trimmingCharacters(in: .whitespaces) ?? "")
                }
                ?? (allLabels.count == 1 ? allLabels.first : nil)
                ?? allLabels.max {
                    ($0.text?.count ?? 0) < ($1.text?.count ?? 0)
                }
            guard let label = label else { continue }
            let key = ObjectIdentifier(label)
            touchedClaims.insert(key)

            if var claim = claims[key] {
                if claim.trackId != trackId {
                    // New track: whatever Spotify shows now is the new
                    // native text to restore later, unless it is still
                    // our previous track's line.
                    let current = label.text?.trimmingCharacters(in: .whitespaces)
                    if current != claim.appliedText {
                        claim.originalText = label.text
                        claim.originalAttributed = label.attributedText
                    }
                    claim.trackId = trackId
                    claim.appliedText = ""
                    claim.appliedSungCount = -1
                    claims[key] = claim
                }
            } else {
                claims[key] = Claim(
                    label: label,
                    originalText: label.text,
                    originalAttributed: label.attributedText,
                    trackId: trackId,
                    appliedText: "",
                    appliedSungCount: -1,
                    originalAlpha: label.alpha
                )
            }

            // Word-by-word overlay (default on): smooth fill + glow
            // via KaraokeLineView over the alpha-hidden native
            // label. The fill mode is latched per track, not per
            // line (see overlayLatchedTrackId): a word-timed DTO
            // keeps the overlay through its one-syllable lines
            // instead of alternating 逐字 / 整行白; only a DTO
            // with no word timing anywhere renders line-only.
            let wordLineCount = lyrics.lines.filter { $0.syllables.count > 1 }.count
            let dtoWordTimed = wordLineCount > 0
                && wordLineCount * 4 >= lyrics.lines.count
            if dtoWordTimed, overlayLatchedTrackId != trackId {
                overlayLatchedTrackId = trackId
                writeDebugLog("[Karaoke] native line fill mode latched=overlay track=\(trackId) wordLines=\(wordLineCount)/\(lyrics.lines.count)")
            }
            let wantOverlay = UserDefaults.karaokeOptions.nativeLineKaraoke
                && (dtoWordTimed || overlayLatchedTrackId == trackId)
            if wantOverlay {
                if applyOverlay(label: label, key: key, line: line,
                                lyrics: lyrics, targetText: targetText) {
                    overlayFailSince[key] = nil
                    logClaimMode("overlay", trackId: trackId, line: line, lyrics: lyrics)
                    continue
                }
                // Mount failed this tick. With an overlay already
                // mounted, ride out a transient layout/reuse
                // failure instead of tearing down to stepwise
                // white and remounting next tick.
                if claims[key]?.overlayController != nil {
                    let since = overlayFailSince[key] ?? CACurrentMediaTime()
                    overlayFailSince[key] = since
                    if CACurrentMediaTime() - since < 1.5 {
                        logClaimMode("overlay-hold", trackId: trackId, line: line, lyrics: lyrics)
                        continue
                    }
                    writeDebugLog("[Karaoke] native line overlay mount failing >1.5s, falling back to stepwise")
                }
            }
            // Flat-white single line with no fill means one of:
            // line-only DTO (no word timing, plain by design),
            // toggle off, overlay unmountable, or the preview was
            // never claimed (no claim-mode log at all). Say which.
            logClaimMode(!UserDefaults.karaokeOptions.nativeLineKaraoke ? "toggle-off"
                            : wantOverlay ? "stepwise" : "line-only",
                         trackId: trackId, line: line, lyrics: lyrics)
            if claims[key]?.overlayController != nil {
                writeDebugLog("[Karaoke] native line overlay unmounted reason=\(!UserDefaults.karaokeOptions.nativeLineKaraoke ? "toggle-off" : wantOverlay ? "mount-failed" : "line-only") track=\(trackId)")
                claims[key]?.overlayController?.view.removeFromSuperview()
                claims[key]?.overlayController = nil
                claims[key]?.overlayKey = ""
                overlayFailSince[key] = nil
                label.alpha = claims[key]?.originalAlpha ?? 1
                claims[key]?.appliedText = ""
                claims[key]?.appliedSungCount = -1
            }

            // Already showing our line with the right sweep state:
            // leave it (Spotify writing its own text back changes
            // label.text and falls through to re-replace below).
            if claims[key]?.appliedText == targetText,
               claims[key]?.appliedSungCount == sungCount,
               label.text?.trimmingCharacters(in: .whitespaces) == targetText {
                continue
            }

            let attributed = NSMutableAttributedString(
                string: targetText,
                attributes: [
                    .font: label.font as Any,
                    .foregroundColor: UIColor.white.withAlphaComponent(0.45),
                ]
            )
            // Ranges were built on the untrimmed plain text; shift by
            // any leading whitespace trimming removed.
            let leading = plain.count - plain.drop(while: { $0 == " " }).count
            for (range, endMs) in ranges where positionMs >= endMs || line.syllables.count <= 1 {
                let shifted = NSRange(location: range.location - leading, length: range.length)
                if shifted.location >= 0,
                   shifted.location + shifted.length <= (targetText as NSString).length {
                    attributed.addAttribute(.foregroundColor, value: UIColor.white, range: shifted)
                }
            }
            label.attributedText = attributed
            claims[key]?.appliedText = targetText
            claims[key]?.appliedSungCount = sungCount
            if !didLogApply {
                didLogApply = true
                writeDebugLog("[Karaoke] player lyrics source replaced with '\(targetText)' (\(sungCount)/\(ranges.count) syllables sung, provider \(lyrics.providerName ?? "?"))")
            }
        }

        // Any claim not touched this tick belongs to a container
        // that is no longer the chosen preview (scrolled away,
        // Canvas took over, discovery dropped it): hand the label
        // back — overlay removed, alpha and original text
        // restored — instead of leaving our line painted on it.
        for (key, claim) in Array(claims) where !touchedClaims.contains(key) {
            restore(claim, reason: "claim-moved")
            claims.removeValue(forKey: key)
            overlayFailSince[key] = nil
        }
    }
}
