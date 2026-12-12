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
    /// Now Playing title/artist at open, unedited by search typing —
    /// the synthetic-key clear path re-runs the chain on these.
    @State private var playingTitle: String = ""
    @State private var playingArtist: String = ""
    @State private var candidates: [ManualMatchCandidate] = []
    @State private var isSearching = false
    @State private var isApplying = false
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
                Text("歌词匹配错误时，在这里手动搜索并选择正确的歌词，选择后立即生效。带逐字时间的歌词排在前面。")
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
                        .disabled(isApplying)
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

    /// Keys a pick must save/publish under: the open custom view's
    /// display key first (it may be the synthetic Now Playing key —
    /// publishing only under the tracker id left the view unchanged),
    /// plus the tracker real id when it isn't the stale previous song
    /// the view is ignoring. Resolved at pick time, not just on
    /// appear, so a track change while searching can't save the pick
    /// against the previous song.
    private func resolvePickKeys() -> (primary: String, all: [String]) {
        let reported = KaraokePlaybackTracker.shared.currentTrackId()
        // Live key only: the remembered display key now survives
        // the custom view closing (native line reads it), so a
        // pick after the tracker moved on must not save against
        // an earlier song's synthetic key.
        let displayKey = KaraokeLyricsStore.shared.liveDisplayKey(trackerTrackId: reported)
        let stale = KaraokeLyricsStore.shared.currentDisplayStaleTrackId()
        var keys: [String] = []
        for key in [displayKey, reported] {
            if let key, !key.isEmpty, key != stale, !keys.contains(key) {
                keys.append(key)
            }
        }
        if keys.isEmpty, !trackId.isEmpty { keys = [trackId] }
        writeDebugLog("[Lyrics] manual match keys: display=\(displayKey ?? "nil") tracker=\(reported ?? "nil") stale=\(stale ?? "nil") -> pick=\(keys.first ?? "EMPTY") all=\(keys)")
        return (keys.first ?? "", keys)
    }

    private func prefillFromNowPlaying() {
        // Display key first (synthetic Now Playing key included);
        // tracker real id as fallback when no custom view is open.
        trackId = resolvePickKeys().primary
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
        if let title = npTitle, !title.isEmpty { searchTitle = title; playingTitle = title }
        if let artist = npArtist, !artist.isEmpty { searchArtist = artist; playingArtist = artist }
        writeDebugLog("[Lyrics] manual match opened: trackId=\(trackId.isEmpty ? "EMPTY" : trackId) title='\(searchTitle)' artist='\(searchArtist)' existingOverride=\(ManualLyricsOverrideStore.shared.override(forTrackId: trackId) != nil)")
    }

    private func runSearch() {
        let title = searchTitle.trimmingCharacters(in: .whitespaces)
        let artist = searchArtist.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        isSearching = true
        savedMessage = nil
        candidates = []
        writeDebugLog("[Lyrics] manual match search: title='\(title)' artist='\(artist)' trackId=\(trackId.isEmpty ? "EMPTY" : trackId)")
        DispatchQueue.global(qos: .userInitiated).async {
            let found = ManualLyricsMatcher.search(title: title, artist: artist)
            DispatchQueue.main.async {
                candidates = found
                isSearching = false
                writeDebugLog("[Lyrics] manual match search done: \(found.count) candidates")
                if found.isEmpty {
                    savedMessage = "没有找到匹配的歌词。"
                }
            }
        }
    }

    private func save(_ candidate: ManualMatchCandidate) {
        let keys = resolvePickKeys()
        trackId = keys.primary
        guard !trackId.isEmpty else {
            writeDebugLog("[Lyrics] manual match save blocked: empty trackId (candidate \(candidate.provider.description) '\(candidate.title)')")
            savedMessage = "当前没有正在播放的歌曲，无法保存。"
            return
        }
        let override = ManualLyricsOverride(
            provider: candidate.provider,
            providerTrackId: candidate.providerTrackId,
            title: candidate.title,
            artist: candidate.artist
        )
        // Save under every live key (display/synthetic + real id) so
        // whichever fetch path runs next finds the override.
        for key in keys.all {
            ManualLyricsOverrideStore.shared.setOverride(override, forTrackId: key)
        }
        // Apply NOW: persisting alone did nothing visible — Spotify
        // caches lyrics per track and the open view ignored same-track
        // replacements, so the pick only surfaced on a later fetch.
        isApplying = true
        savedMessage = "已保存：\(candidate.title)（\(candidate.provider.description)），正在应用…"
        forceRefreshLyricsAfterManualMatch(trackId: trackId, title: playingTitle.isEmpty ? searchTitle : playingTitle, artist: playingArtist.isEmpty ? searchArtist : playingArtist) { applied in
            isApplying = false
            savedMessage = applied
                ? "已应用：\(candidate.title)（\(candidate.provider.description)）。"
                : "已保存：\(candidate.title)（\(candidate.provider.description)），但立即应用失败，下次播放时重试。"
        }
    }

    private func clearOverride() {
        let keys = resolvePickKeys()
        trackId = keys.primary
        guard !trackId.isEmpty else { return }
        for key in keys.all {
            ManualLyricsOverrideStore.shared.removeOverride(forTrackId: key)
        }
        writeDebugLog("[Lyrics] manual match cleared for \(keys.all), re-running automatic chain")
        isApplying = true
        savedMessage = "已清除这首歌的手动匹配，正在重新自动匹配…"
        forceRefreshLyricsAfterManualMatch(trackId: trackId, title: playingTitle.isEmpty ? searchTitle : playingTitle, artist: playingArtist.isEmpty ? searchArtist : playingArtist) { applied in
            isApplying = false
            savedMessage = applied
                ? "已清除手动匹配，已恢复自动匹配歌词。"
                : "已清除手动匹配，下次播放时重新自动匹配。"
        }
    }
}
