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
        
        if viewModel.lyricsSource.isReplacingLyrics {
            Section(footer: lyricsSourceFooter()) {
                Picker(
                    "lyrics_source".localized,
                    selection: $viewModel.lyricsSource
                ) {
                    ForEach(LyricsSource.allCases, id: \.self) { lyricsSource in
                        Text(lyricsSource.description).tag(lyricsSource)
                    }
                }
            }
        }
    }
}
