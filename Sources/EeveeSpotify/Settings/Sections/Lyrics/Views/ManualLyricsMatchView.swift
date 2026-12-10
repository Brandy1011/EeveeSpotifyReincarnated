import SwiftUI
import MediaPlayer

/// Manual lyrics match: when the automatic match picks the wrong lyrics,
/// search for the current track and pick the correct one. The choice is
/// cached (by Spotify track ID) and used directly on the next play.
/// Results are sorted with real word-timed (karaoke) lyrics first.
@available(iOS 15.0, *)
struct ManualLyricsMatchView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var trackId: String = ""
    @State private var searchTitle: String = ""
    @State private var searchArtist: String = ""
    @State private var candidates: [ManualMatchCandidate] = []
    @State private var isSearching = false
    @State private var savedMessage: String? = nil

    var body: some View {
        List {
            Section {
                TextField("歌名", text: $searchTitle)
                    .autocorrectionDisabled()
                TextField("歌手", text: $searchArtist)
                    .autocorrectionDisabled()
                Button(action: runSearch) {
                    if isSearching {
                        ProgressView()
                    } else {
                        Text("搜索")
                    }
                }
                .disabled(isSearching || searchTitle.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("歌词匹配错误时，在这里手动搜索并选择正确的歌词，下次播放这首歌会直接使用。带逐字时间的歌词排在前面。")
            }

            if let savedMessage = savedMessage {
                Section {
                    Text(savedMessage)
                        .foregroundColor(.green)
                }
            }

            if !candidates.isEmpty {
                Section {
                    ForEach(candidates) { candidate in
                        Button(action: { save(candidate) }) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(candidate.title)
                                        .foregroundColor(.primary)
                                    if candidate.hasWordTiming {
                                        Text("逐字")
                                            .font(.caption)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.2))
                                            .cornerRadius(4)
                                    }
                                }
                                Text("\(candidate.artist) · \(candidate.provider.description)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("搜索结果（逐字歌词优先）")
                }
            } else if !isSearching {
                Section {
                    Text("还没有搜索结果。")
                        .foregroundColor(.secondary)
                }
            }

            if !trackId.isEmpty, ManualLyricsOverrideStore.shared.override(forTrackId: trackId) != nil {
                Section {
                    Button(role: .destructive, action: clearOverride) {
                        Text("清除这首歌的手动匹配")
                    }
                }
            }
        }
        .navigationTitle("手动匹配歌词")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("完成") { dismiss() }
            }
        }
        .onAppear { prefillFromNowPlaying() }
    }

    private func prefillFromNowPlaying() {
        if let reported = KaraokePlaybackTracker.shared.playerReportedTrackId(), !reported.isEmpty {
            trackId = reported
        }
        var npTitle: String? = nil
        var npArtist: String? = nil
        if Thread.isMainThread {
            npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
            npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
        } else {
            DispatchQueue.main.sync {
                npTitle = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                npArtist = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String
            }
        }
        if let title = npTitle, !title.isEmpty { searchTitle = title }
        if let artist = npArtist, !artist.isEmpty { searchArtist = artist }
    }

    private func runSearch() {
        let title = searchTitle.trimmingCharacters(in: .whitespaces)
        let artist = searchArtist.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        isSearching = true
        savedMessage = nil
        candidates = []
        DispatchQueue.global(qos: .userInitiated).async {
            let found = ManualLyricsMatcher.search(title: title, artist: artist)
            DispatchQueue.main.async {
                candidates = found
                isSearching = false
                if found.isEmpty {
                    savedMessage = "没有找到匹配的歌词。"
                }
            }
        }
    }

    private func save(_ candidate: ManualMatchCandidate) {
        guard !trackId.isEmpty else {
            savedMessage = "当前没有正在播放的歌曲，无法保存。"
            return
        }
        let override = ManualLyricsOverride(
            provider: candidate.provider,
            providerTrackId: candidate.providerTrackId,
            title: candidate.title,
            artist: candidate.artist
        )
        ManualLyricsOverrideStore.shared.setOverride(override, forTrackId: trackId)
        savedMessage = "已保存：\(candidate.title)（\(candidate.provider.description)），下次直接使用。"
    }

    private func clearOverride() {
        guard !trackId.isEmpty else { return }
        ManualLyricsOverrideStore.shared.removeOverride(forTrackId: trackId)
        savedMessage = "已清除这首歌的手动匹配。"
    }
}
