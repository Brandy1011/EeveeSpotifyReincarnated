import SwiftUI

/// The "..." menu of the custom lyrics view (Brandy 2026-12-12):
/// lyric size, background blur, 繁转简， translation, sync offset and manual
/// match — reachable without leaving the lyrics. Edits bind straight
/// to the view's live KaraokeOptions, which persists on change and
/// re-renders the lyrics behind the sheet.
@available(iOS 15.0, *)
struct KaraokeLyricsMenuView: View {
    @Binding var options: KaraokeOptions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section {
                    sliderRow(
                        title: "karaoke_font_size".localized,
                        valueText: String(format: "%.0f%%", options.fontScale * 100),
                        value: $options.fontScale,
                        range: 0.7...1.4,
                        step: 0.05
                    )
                    sliderRow(
                        title: "karaoke_background_blur".localized,
                        valueText: String(format: "%.0f", options.backgroundBlurRadius),
                        value: $options.backgroundBlurRadius,
                        range: 0...120,
                        step: 5
                    )
                    sliderRow(
                        title: "karaoke_blur_intensity".localized,
                        valueText: String(format: "%.1f", options.blurIntensity),
                        value: $options.blurIntensity,
                        range: 0...4,
                        step: 0.1
                    )
                    sliderRow(
                        title: "karaoke_inactive_opacity".localized,
                        valueText: String(format: "%.0f%%", options.inactiveOpacity * 100),
                        value: $options.inactiveOpacity,
                        range: 0.1...1.0,
                        step: 0.05
                    )
                    sliderRow(
                        title: "karaoke_glow_intensity".localized,
                        valueText: String(format: "%.1f", options.glowIntensity),
                        value: $options.glowIntensity,
                        range: 0...2,
                        step: 0.1
                    )
                }

                Section {
                    Toggle("karaoke_simplify_chinese".localized, isOn: $options.simplifyChinese)
                    Toggle("karaoke_show_translation".localized, isOn: $options.showTranslation)
                    Toggle("karaoke_native_line".localized, isOn: $options.nativeLineKaraoke)
                } footer: {
                    Text("karaoke_translation_footer".localized)
                }

                Section {
                    HStack {
                        Text("karaoke_sync_offset".localized)
                        Spacer()
                        Text(offsetText)
                            .foregroundColor(.gray)
                            .monospacedDigit()
                    }
                    HStack(spacing: 12) {
                        Button("−0.5s") { adjustOffset(by: -0.5) }
                        Button("−0.1s") { adjustOffset(by: -0.1) }
                        Spacer()
                        Button("karaoke_sync_reset".localized) { options.syncOffsetSeconds = 0 }
                            .disabled(options.syncOffsetSeconds == 0)
                        Spacer()
                        Button("+0.1s") { adjustOffset(by: 0.1) }
                        Button("+0.5s") { adjustOffset(by: 0.5) }
                    }
                    .buttonStyle(.bordered)
                } footer: {
                    Text("karaoke_sync_offset_footer".localized)
                }

                Section {
                    NavigationLink {
                        ManualLyricsMatchView()
                    } label: {
                        Label("karaoke_manual_match".localized, systemImage: "magnifyingglass")
                    }
                } footer: {
                    Text("karaoke_manual_match_footer".localized)
                }
            }
            .navigationTitle("karaoke_menu_title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("karaoke_menu_done".localized) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var offsetText: String {
        let value = options.syncOffsetSeconds
        if value == 0 { return "0.0s" }
        return String(format: "%+.1fs", value)
    }

    private func adjustOffset(by delta: Double) {
        // Round to the 0.1s grid so repeated taps don't accumulate
        // floating-point dust; clamp to ±5s.
        let next = ((options.syncOffsetSeconds + delta) * 10).rounded() / 10
        options.syncOffsetSeconds = min(5, max(-5, next))
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .foregroundColor(.gray)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
        }
    }
}
