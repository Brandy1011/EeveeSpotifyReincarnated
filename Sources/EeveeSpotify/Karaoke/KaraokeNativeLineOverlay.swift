import SwiftUI

/// Word-by-word rendering of the current line for Spotify's native
/// Now Playing lyrics preview (the single line above the title,
/// Brandy 2026-12-12: "这个歌词能做成逐字的吗"). The existing
/// KaraokePlayerSweep already replaced that label's text with our
/// line and painted sung syllables white in steps; this overlay
/// reuses the custom view's KaraokeLineView instead — smooth
/// per-syllable fill, two-tier glow, same sync offset — hosted in a
/// UIHostingController pinned over the native label while the label
/// itself is alpha-hidden (layout untouched, no buttons covered:
/// the overlay ignores touches).
///
/// TimelineView drives the fill from the playback tracker at the
/// same 30fps cadence as the custom lyrics view. Display-rate
/// (.animation) updates fought KaraokeLineView's per-word
/// .animation interpolation — each new frame restarted the 0.08s
/// fill animation, so the native line lagged and rubber-banded
/// while the custom view (30fps) stayed smooth (Brandy
/// 2026-12-12: 上方原生单行逐字不自然，自定义视图没问题).
/// The sweep's 0.1s timer only swaps the root view when the
/// line/track/geometry changes, not repaint progress.
@available(iOS 15.0, *)
struct KaraokeNativeLineView: View {
    let layout: KaraokeLineLayout
    let width: CGFloat
    /// Native label's font size (~20pt bold in the preview), so the
    /// overlay matches the line it replaces instead of the custom
    /// view's 38pt active line.
    let fontSize: CGFloat
    let syncOffsetMs: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            KaraokeLineView(
                layout: layout,
                currentMs: KaraokePlaybackTracker.shared.currentPositionMs() + syncOffsetMs,
                isActiveLine: true,
                distanceFromActive: 0,
                availableWidth: width,
                alignment: .leading,
                fontScale: 1.0,
                baseFontSize: fontSize,
                glowIntensity: UserDefaults.karaokeOptions.glowIntensity
            )
        }
        .frame(width: width, alignment: .leading)
    }
}
