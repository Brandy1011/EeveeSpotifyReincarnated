import SwiftUI

extension EeveeLyricsSettingsView {
    private func lyricsSourceFooterText() -> String {
        var text = "lyrics_source_description".localized

        text.append("\n\n")
        text.append("qishui_description".localized)

        text.append("\n\n")
        text.append("qqmusic_description".localized)

        text.append("\n\n")
        text.append("netease_description".localized)

        text.append("\n\n")
        text.append("kugou_description".localized)

        text.append("\n\n")
        text.append("lyrics_additional_info".localized)

        return text
    }

    @ViewBuilder private func lyricsSourceFooter() -> some View {
        Text(lyricsSourceFooterText())
    }

    @ViewBuilder func lyricsSourceSection() -> some View {
        Section {
            Toggle(
                "do_not_replace_lyrics".localized,
                isOn: Binding<Bool>(
                    get: { viewModel.lyricsSource == .notReplaced },
                    set: {
                        viewModel.lyricsSource = $0
                            ? .notReplaced
                            : LyricsSource.defaultSource
                    }
                )
            )
        } footer: {
            Text("restart_is_required_description".localized)
        }

        // No source picker: the provider chain is fixed and automatic
        // (Qishui -> QQ -> NetEase -> Kugou). The row below only shows
        // the order; the footer describes each provider.
        if viewModel.lyricsSource.isReplacingLyrics {
            Section(footer: lyricsSourceFooter()) {
                Text(LyricsSource.allCases.map(\.description).joined(separator: " → "))
            }

            // Manual match: when the automatic match picks the wrong
            // lyrics, search and pick the correct one; it is cached and
            // used directly next time.
            Section {
                if #available(iOS 15.0, *) {
                    NavigationLink(destination: ManualLyricsMatchView()) {
                        Text("manual_match_lyrics".localized)
                    }
                }
            } footer: {
                Text("manual_match_lyrics_description".localized)
            }
        }
    }
}
