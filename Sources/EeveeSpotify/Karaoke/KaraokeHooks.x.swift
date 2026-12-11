import Foundation
import Orion
import UIKit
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
        writeDebugLog("[Karaoke] player sweep skipped: CanvasNowPlayingLyricsView missing")
    }
}

// MARK: - Native player single-line karaoke sweep
//
// Brandy: the Now Playing lyric line should sweep word by word
// (卡拉ok滚动字幕), using REAL word timing only. Spotify's lyrics
// preview view class is known (CanvasNowPlayingLyricsView, already
// hooked by PlayerDeclutter), but its internal label structure is not.
// So this is deliberately conservative: it only recolours a UILabel
// whose text EXACTLY equals the current word-timed line (Simplified),
// painting sung syllables full white and unsung ones dimmed, driven by
// the playback tracker position. No exact match = no touch, so a
// different internal layout degrades to today's plain line, never to a
// broken player. Line-only lyrics (Kugou fallback) never sweep.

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
    private var lastSungCount: [ObjectIdentifier: Int] = [:]
    private var didLogApply = false
    private var didLogLabels = false

    private final class WeakView {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    func register(_ view: UIView) {
        DispatchQueue.main.async {
            self.views.removeAll { $0.view == nil }
            if !self.views.contains(where: { $0.view === view }) {
                self.views.append(WeakView(view))
            }
            if self.timer == nil {
                let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                    self?.tick()
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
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

    private func tick() {
        views.removeAll { $0.view == nil }
        guard !views.isEmpty,
              let trackId = KaraokePlaybackTracker.shared.currentTrackId(),
              let lyrics = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId),
              !lyrics.lines.isEmpty else { return }

        let positionMs = KaraokePlaybackTracker.shared.currentPositionMs()
        guard let line = lyrics.lines.last(where: { positionMs >= $0.startMs }) else { return }
        // Only real word timing sweeps: a line-synced DTO has one
        // whole-line syllable, which would light up all at once.
        guard line.syllables.count > 1 else { return }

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
        guard !targetText.isEmpty else { return }
        let sungCount = ranges.filter { positionMs >= $0.endMs }.count

        for weakView in views {
            guard let view = weakView.view, view.window != nil, !view.isHidden else { continue }
            let allLabels = labels(in: view)
            if !didLogLabels {
                didLogLabels = true
                let texts = allLabels.map { "'\($0.text ?? "")'" }.joined(separator: ", ")
                writeDebugLog("[Karaoke] player sweep: \(allLabels.count) labels in lyrics preview: \(texts)")
            }
            for label in allLabels {
                guard let labelText = label.text,
                      labelText.trimmingCharacters(in: .whitespaces) == targetText else { continue }
                let key = ObjectIdentifier(label)
                if lastSungCount[key] == sungCount { continue }
                lastSungCount[key] = sungCount

                let attributed = NSMutableAttributedString(
                    string: labelText,
                    attributes: [
                        .font: label.font as Any,
                        .foregroundColor: UIColor.white.withAlphaComponent(0.45),
                    ]
                )
                // Ranges were built on the untrimmed plain text; the
                // label matched after trimming, so shift by any leading
                // whitespace the plain text had.
                let leading = plain.count - plain.drop(while: { $0 == " " }).count
                for (range, endMs) in ranges where positionMs >= endMs {
                    let shifted = NSRange(location: range.location - leading, length: range.length)
                    if shifted.location >= 0,
                       shifted.location + shifted.length <= (labelText as NSString).length {
                        attributed.addAttribute(.foregroundColor, value: UIColor.white, range: shifted)
                    }
                }
                label.attributedText = attributed
                if !didLogApply {
                    didLogApply = true
                    writeDebugLog("[Karaoke] player sweep applied to '\(targetText)' (\(sungCount)/\(ranges.count) syllables sung)")
                }
            }
        }
    }
}
