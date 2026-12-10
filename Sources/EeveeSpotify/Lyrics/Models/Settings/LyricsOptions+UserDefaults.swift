import Foundation

extension UserDefaults {
    @UserDefault(
        key: "lyricsOptions",
        defaultValue: LyricsOptions(
            romanization: false,
            showFallbackReasons: true,
            hideOnError: false
        )
    )
    static var lyricsOptions
}
