import Foundation

enum LyricsSource: Int, CaseIterable, CustomStringConvertible, Codable {
    // Raw values are persisted in UserDefaults; keep them stable.
    // Trimmed 2026-12-10 to only Qishui / QQ / NetEase (user request).
    // A stored value for a removed source falls back to defaultSource.
    // Kugou added 2026-12-10 as the last provider in the fixed chain.
    case notReplaced = 4
    case qqmusic = 6
    case netease = 7
    case qishui = 8
    case kugou = 9

    public static var allCases: [LyricsSource] {
        return [.qishui, .qqmusic, .netease, .kugou]
    }

    var description: String {
        switch self {
        case .notReplaced:  return "Spotify"
        case .qqmusic:      return "QQ音乐"
        case .netease:      return "网易云音乐"
        case .qishui:       return "汽水音乐"
        case .kugou:        return "酷狗音乐"
        }
    }

    var isReplacingLyrics: Bool { self != .notReplaced }

    /// The custom lyrics view needs time-synced lyrics; all kept
    /// sources provide them.
    var supportsCustomLyricsView: Bool { isReplacingLyrics }

    static var defaultSource: LyricsSource {
        .qishui
    }

    /// Maps a provider credit string (the platform that actually supplied
    /// the lyrics, e.g. LyricsDto.providerCredit) back to its source.
    /// Used by the fixed chain to label the result after the fetch.
    static func fromProviderCredit(_ credit: String?) -> LyricsSource {
        switch credit {
        case "汽水音乐": return .qishui
        case "QQ音乐": return .qqmusic
        case "网易云音乐": return .netease
        case "酷狗音乐": return .kugou
        default: return .defaultSource
        }
    }
}
