import SwiftUI

struct KaraokeLineLayout {
    let words: [[KaraokeSyllableDto]]
    let isRTL: Bool
}

extension KaraokeTextAlignment {
    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

@available(iOS 15.0, *)
struct KaraokeLineView: View {
    let layout: KaraokeLineLayout
    let currentMs: Int
    let isActiveLine: Bool
    /// Lines away from the active line (0 = active; large when there is no
    /// active line). Inactive lines get dimmer and blurrier the further
    /// they are from the current line — the LyricsNow look.
    let distanceFromActive: Int
    let availableWidth: CGFloat
    let alignment: HorizontalAlignment
    /// User lyric-size multiplier from the "..." menu (1 = default).
    var fontScale: Double = 1.0
    /// Fixed base size overriding the active/inactive defaults —
    /// the native Now Playing line overlay passes the native
    /// label's font size so it matches the line it replaces.
    var baseFontSize: CGFloat? = nil
    /// User lyric-blur setting from the "..." menu, passed in so slider
    /// changes re-render live instead of reading UserDefaults here.
    var blurIntensity: Double = 0.7
    /// User inactive-line opacity setting (adjacent line value).
    var inactiveOpacity: Double = 0.5
    /// User glow-intensity setting, passed in like blur/opacity so the
    /// custom view's live @State options drive it (the header glow
    /// reads the same state). Reading UserDefaults inside every word
    /// view instead meant the line glow and header glow could disagree.
    var glowIntensity: Double = 1.0
    /// Chinese translation of this line, shown as a small line under
    /// the active line only (nil / menu toggle off = not shown).
    var translation: String? = nil

    /// LyricsNow: the current line is much larger and bold (~38pt) than the
    /// rest (~28pt), scaled by the user's lyric-size setting.
    private var fontSize: CGFloat { (baseFontSize ?? (isActiveLine ? 38 : 28)) * CGFloat(fontScale) }

    private var lineOpacity: Double {
        if isActiveLine { return 1.0 }
        // Adjacent line = the user's setting; each further line keeps
        // 72% of the previous line's opacity. The old additive grading
        // (0.55 -> 0.40 floor) was too weak to see (Brandy 2026-12-12).
        let steps = Double(max(0, distanceFromActive - 1))
        return max(0.08, min(1.0, inactiveOpacity) * pow(0.72, steps))
    }

    private var blurRadius: CGFloat {
        if isActiveLine { return 0 }
        // Proportional to both the setting and the distance, so the
        // slider is felt across its whole range. The old formula
        // min(9, blur + distance * 2) pinned most lines at the cap,
        // which read as "the slider does nothing".
        return min(12, CGFloat(max(0, blurIntensity)) * CGFloat(min(max(distanceFromActive, 1), 5)))
    }

    /// CJK lines wrap between characters with no inter-character gap
    /// (LyricsNow look); Latin lines keep word spacing.
    private var hasCJK: Bool {
        layout.words.contains { word in word.contains { $0.text.containsCJK } }
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            lineBody
            if isActiveLine, let translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: max(13, fontSize * 0.45), weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .shadow(color: .black.opacity(0.6), radius: 2, x: 0, y: 1)
                    .multilineTextAlignment(alignment == .center ? .center : (alignment == .trailing ? .trailing : .leading))
                    .frame(width: availableWidth, alignment: Alignment(horizontal: alignment, vertical: .center))
            }
        }
    }

    private var lineBody: some View {
        // maxWidth is the authoritative wrap width: the flow layout must
        // wrap at availableWidth even when SwiftUI's proposal arrives as
        // nil/infinite (ScrollView measurement), otherwise long lines stay
        // on one row and get clipped at the right edge (the #36 cut).
        KaraokeFlowLayout(spacing: hasCJK ? 0 : 8, alignment: alignment, maxWidth: availableWidth) {
            ForEach(Array(layout.words.enumerated()), id: \.offset) { _, word in
                KaraokeWordView(syllables: word, currentMs: currentMs, isActiveLine: isActiveLine, isRTL: layout.isRTL, fontSize: fontSize, isCJK: hasCJK, glowIntensity: glowIntensity)
            }
        }
        .frame(width: availableWidth)
        .opacity(lineOpacity)
        .blur(radius: blurRadius)
        .scaleEffect(isActiveLine ? 1.0 : 0.97, anchor: .center)
        .animation(.easeOut(duration: 0.35), value: isActiveLine)
        .animation(.easeOut(duration: 0.35), value: distanceFromActive)
        // Mirrors word/row order for RTL lines; the fill gradient is flipped separately below.
        .environment(\.layoutDirection, layout.isRTL ? .rightToLeft : .leftToRight)
    }
}

@available(iOS 15.0, *)
private struct KaraokeWordView: View {
    let syllables: [KaraokeSyllableDto]
    let currentMs: Int
    let isActiveLine: Bool
    let isRTL: Bool
    let fontSize: CGFloat
    let isCJK: Bool
    var glowIntensity: Double = 1.0

    private var wordStartMs: Int { syllables.first?.startMs ?? 0 }
    private var wordEndMs: Int { syllables.last?.endMs ?? wordStartMs }

    private var wordProgress: Double {
        guard isActiveLine, wordEndMs > wordStartMs else {
            return currentMs >= wordEndMs ? 1 : 0
        }
        let raw = Double(currentMs - wordStartMs) / Double(wordEndMs - wordStartMs)
        return min(1, max(0, raw))
    }

    private var scale: Double { KaraokeAnimationCurve.wordScale.value(at: wordProgress) }
    private var yOffsetFraction: Double { KaraokeAnimationCurve.yOffset.value(at: wordProgress) }

    /// Active-line glow at full strength, matching the header
    /// title/artist glow and the native single line (both render at
    /// glow = 1). The old two-tier floor (0.25 CJK / 0.35 otherwise
    /// once sung) left a fully-sung current line at 0.55 * 0.25 =
    /// 0.14 halo opacity and ~2.9pt radius at 38pt — invisible on the
    /// light blurred-cover background, so the custom view's current
    /// line looked plain white with no blue halo while the header
    /// above it glowed (Brandy 2026-12-12). The floor now ramps in
    /// over the curve's own 0...0.15 rise and stays at 1, so sung
    /// words keep the same halo as the word being sung; unsung words
    /// (progress 0) still have none.
    private var glow: Double {
        let curveGlow = KaraokeAnimationCurve.glow.value(at: wordProgress)
        guard isActiveLine else { return curveGlow }
        let sungFloor = min(1, wordProgress / 0.15)
        return max(curveGlow, sungFloor)
    }

    private var glowSetting: Double { max(0, glowIntensity) }

    /// Light-blue halo, opacity capped at 0.55 (LyricGlow's floating
    /// value) times the user's glow setting.
    private var glowColor: Color {
        Color(red: 0.47, green: 0.75, blue: 1.0)
            .opacity(min(1, 0.55 * glow * glowSetting))
    }

    /// Radius scales with font size (~0.4em, 0.3em for CJK) instead of a
    /// fixed 8pt, so the halo keeps its proportion at the active line's
    /// larger size.
    private var glowRadius: CGFloat {
        fontSize * (isCJK ? 0.3 : 0.4) * CGFloat(glow * glowSetting)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(syllables.enumerated()), id: \.offset) { _, syllable in
                KaraokeSyllableTextView(
                    syllable: syllable,
                    currentMs: currentMs,
                    isActiveLine: isActiveLine,
                    isRTL: isRTL,
                    fontSize: fontSize
                )
            }
        }
        .scaleEffect(scale)
        // Curve offsets are em fractions of the syllable font size.
        .offset(y: CGFloat(yOffsetFraction) * fontSize)
        .shadow(color: glowColor, radius: glowRadius)
        .animation(.linear(duration: 1.0 / 30.0), value: wordProgress)
    }
}

@available(iOS 15.0, *)
private struct KaraokeSyllableTextView: View {
    let syllable: KaraokeSyllableDto
    let currentMs: Int
    let isActiveLine: Bool
    let isRTL: Bool
    let fontSize: CGFloat

    // LinearGradient never mirrors .leading/.trailing for RTL, so pick the physical edges here.
    private var gradientStart: UnitPoint { isRTL ? .trailing : .leading }
    private var gradientEnd: UnitPoint { isRTL ? .leading : .trailing }

    private var progress: Double {
        guard isActiveLine, syllable.endMs > syllable.startMs else {
            return currentMs >= syllable.endMs ? 1 : 0
        }
        let raw = Double(currentMs - syllable.startMs) / Double(syllable.endMs - syllable.startMs)
        return min(1, max(0, raw))
    }

    var body: some View {
        Text(syllable.text)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundStyle(
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: progress),
                        // Unsung syllables stay readable on the light blurred
                        // background (0.35 was nearly invisible on cream).
                        // Inactive lines are uniform white: lineOpacity
                        // alone dims them, otherwise already-sung lines
                        // (progress 1, full white) render brighter than
                        // upcoming lines (0.6) at the same distance.
                        .init(color: .white.opacity(isActiveLine ? 0.6 : 1.0), location: progress),
                        .init(color: .white.opacity(isActiveLine ? 0.6 : 1.0), location: 1),
                    ],
                    startPoint: gradientStart,
                    endPoint: gradientEnd
                )
            )
            .animation(.linear(duration: 0.08), value: progress)
    }
}
