import Foundation

struct LyricsDto {
    var lines: [LyricsLineDto]
    var timeSynced: Bool
    var romanization: LyricsRomanizationStatus
    var translation: LyricsTranslationDto?
    var providerCredit: String? = nil
    /// Album cover URL from the lyrics provider (QQ Music / NetEase
    /// `pic` field from the Meting search result). Carried through the
    /// pipeline for the artwork hook; Spotify's lyrics-view artwork still
    /// comes from Spotify's own track art in this version.
    var coverArtURL: String? = nil
    
    func toSpotifyLyricsData(source: String) -> LyricsData {
        var lyricsData = LyricsData.with {
            $0.timeSynchronized = timeSynced
            $0.restriction = .unrestricted
            $0.providedBy = "\(providerCredit ?? source) (EeveeSpotify)"
        }
        
        let shouldRomanize = UserDefaults.lyricsOptions.romanization && romanization == .canBeRomanized
        let japanese = shouldRomanize && LyricsRomanization.prefersJapaneseReadings(lines.lazy.map(\.content))
        
        if lines.isEmpty {
            lyricsData.lines = [
                LyricsLine.with {
                    $0.content = "song_is_instrumental".localized
                },
                LyricsLine.with {
                    $0.content = "let_the_music_play".localized
                },
                LyricsLine.with {
                    $0.content = ""
                }
            ]
        }
        else {
            let sortedLines = lines.sorted { 
                ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0)
            }
            lyricsData.lines = sortedLines.map { line in
                LyricsLine.with {
                    // Traditional → Simplified everywhere lyrics display
                    // (Brandy: the native player line still showed 繁体
                    // because conversion only ran in the custom view).
                    let simplified = line.content.simplifiedChinese
                    $0.content = shouldRomanize
                        ? LyricsRomanization.romanizeLine(simplified, japanese: japanese)
                        : simplified
                    $0.offsetMs = Int32(line.offsetMs ?? 0)
                }
            }
        }
        
        if let translation = translation {
            lyricsData.translation = LyricsTranslation.with {
                $0.languageCode = translation.languageCode
                $0.lines = translation.lines
            }
        }
        
        return lyricsData
    }
}
