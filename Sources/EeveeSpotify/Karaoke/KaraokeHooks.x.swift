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
    private var didLogRegister = false
    private var lastGuardState = ""
    private var lastDiscovery: CFTimeInterval = 0
    private var didLogDiscovery = false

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
        init(_ view: UIView) { self.view = view }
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

    func register(_ view: UIView) {
        DispatchQueue.main.async {
            self.views.removeAll { $0.view == nil }
            if !self.views.contains(where: { $0.view === view }) {
                self.views.append(WeakView(view))
                if !self.didLogRegister {
                    self.didLogRegister = true
                    writeDebugLog("[Karaoke] player sweep registered view \(type(of: view)) frame \(view.frame)")
                }
            }
            self.start()
        }
    }

    // Plain cover layout (no Canvas): the single-line preview lives
    // in some other Lyrics-named container the Canvas hook never
    // sees. Scan the key window once a second for visible
    // Lyrics-class containers holding a label, excluding our own
    // karaoke/overlay views, and register them like Canvas views.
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
            if name.contains("Lyrics"), !view.isHidden, view.alpha > 0.01,
               view.bounds.width > 100, (1...3).contains(labels(in: view).count) {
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
        if !didLogDiscovery, !innermost.isEmpty {
            didLogDiscovery = true
            let names = innermost.map { "\(type(of: $0)) \($0.frame)" }.joined(separator: ", ")
            writeDebugLog("[Karaoke] player sweep discovery: \(innermost.count) lyrics containers: \(names)")
        }
        for view in innermost { register(view) }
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
    private func restoreAll() {
        for claim in claims.values {
            // Overlay teardown and alpha restore are unconditional:
            // in overlay mode the label still holds Spotify's own
            // text, so the text-match guard below would skip it and
            // leave the native line invisible.
            claim.overlayController?.view.removeFromSuperview()
            guard let label = claim.label else { continue }
            label.alpha = claim.originalAlpha
            guard label.text?.trimmingCharacters(in: .whitespaces) == claim.appliedText
            else { continue }
            if let originalAttributed = claim.originalAttributed {
                label.attributedText = originalAttributed
            } else {
                label.text = claim.originalText
            }
        }
        claims.removeAll()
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
            writeDebugLog("[Karaoke] native line karaoke overlay mounted (label frame \(label.frame), font \(fontSize)pt)")
        }
        if controller.view.superview !== superview {
            superview.addSubview(controller.view)
        }
        // Pad vertically for the glow/scale pop; the label's own
        // frame stays the layout anchor across rotation and
        // track changes because this runs every tick.
        controller.view.frame = label.frame.insetBy(dx: -2, dy: -10)
        label.alpha = 0
        claims[key]?.overlayKey = overlayKey
        claims[key]?.appliedText = targetText
        claims[key]?.appliedSungCount = -1
        return true
    }

    private func tick() {
        views.removeAll { $0.view == nil }
        claims = claims.filter { $0.value.label != nil }
        discoverViews()

        // 禁用歌词替换: native source stays Spotify's.
        let replacing = UserDefaults.lyricsSource.isReplacingLyrics
        let trackId = KaraokePlaybackTracker.shared.currentTrackId()
        let lyrics = trackId.flatMap { KaraokeLyricsStore.shared.lyrics(forTrackId: $0) }
        let guardState = "views=\(views.count) replacing=\(replacing) track=\(trackId ?? "nil") lyrics=\(lyrics?.lines.count ?? -1) nativeLine=\(UserDefaults.karaokeOptions.nativeLineKaraoke)"
        if guardState != lastGuardState {
            lastGuardState = guardState
            writeDebugLog("[Karaoke] player sweep state: \(guardState)")
        }
        guard replacing, let trackId = trackId,
              let lyrics = lyrics, !lyrics.lines.isEmpty else {
            restoreAll()
            return
        }

        let positionMs = KaraokePlaybackTracker.shared.currentPositionMs()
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
            restoreAll()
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

        for weakView in views {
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
            // label. Only with real syllable timing; line-only
            // lyrics keep the plain attributed replacement below.
            // Toggle off or overlay unmountable falls through to
            // the previous stepwise sweep.
            if UserDefaults.karaokeOptions.nativeLineKaraoke,
               line.syllables.count > 1,
               applyOverlay(label: label, key: key, line: line,
                            lyrics: lyrics, targetText: targetText) {
                continue
            }
            if claims[key]?.overlayController != nil {
                claims[key]?.overlayController?.view.removeFromSuperview()
                claims[key]?.overlayController = nil
                claims[key]?.overlayKey = ""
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
    }
}
