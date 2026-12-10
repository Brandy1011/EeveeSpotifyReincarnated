import Foundation

enum LyricsSource: Int, CaseIterable, CustomStringConvertible {
    // Raw values are persisted in UserDefaults; keep them stable.
    // Trimmed 2026-12-10 to only Qishui / QQ / NetEase (user request).
    // A stored value for a removed source falls back to defaultSource.
    case notReplaced = 4
    case qqmusic = 6
    case netease = 7
    case qishui = 8

    public static var allCases: [LyricsSource] {
        return [.qishui, .qqmusic, .netease]
    }

    var description: String {
        switch self {
        case .notReplaced:  return "Spotify"
        case .qqmusic:      return "QQ音乐"
        case .netease:      return "网易云音乐"
        case .qishui:       return "汽水音乐"
        }
    }

    var isReplacingLyrics: Bool { self != .notReplaced }

    /// The custom lyrics view needs time-synced lyrics; all three kept
    /// sources provide them.
    var supportsCustomLyricsView: Bool { isReplacingLyrics }

    static var defaultSource: LyricsSource {
        .qishui
    }
}
