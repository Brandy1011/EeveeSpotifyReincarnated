import Foundation

enum KaraokeTextAlignment: String, Codable, CaseIterable {
    case leading
    case center
    case trailing

    var displayName: String {
        "karaoke_alignment_\(rawValue)".localized
    }
}

struct KaraokeOptions: Codable, Hashable {
    var textAlignment: KaraokeTextAlignment = .center
    var reversedDirection = false
    var enabled = true
    /// Non-active lyric line text blur strength ("..." menu 歌词模糊）.
    /// Radius scales with distance from the active line, so every
    /// slider step is visible on every inactive line. Default lowered
    /// 1.5 -> 0.7 (Brandy 2026-12-12: 1.5 read too blurry).
    var blurIntensity: Double = 0.7
    /// One-time migration marker for the blur default change above:
    /// saved options still carrying the old 1.5 default are moved to
    /// 0.7 on first decode. Without the marker, a user deliberately
    /// re-setting 1.5 would be migrated again on every launch.
    var blurDefaultMigrated: Bool = true
    /// Opacity of the lines adjacent to the active line ("..." menu
    /// 非当前行透明度）; further lines fade by a fixed ratio per line.
    var inactiveOpacity: Double = 0.5
    /// Background cover blur radius in points ("..." menu 背景模糊).
    /// Default 90 = the previously hardcoded KaraokeBackgroundView radius.
    var backgroundBlurRadius: Double = 90
    /// Word glow strength multiplier; 0 turns the glow off.
    var glowIntensity: Double = 1.0
    /// Lyric font size multiplier (custom view "..." menu).
    var fontScale: Double = 1.0
    /// Traditional → Simplified for display in the custom view.
    /// Matching always converts; this only affects what is shown.
    var simplifyChinese: Bool = true
    /// Show the Chinese translation under the active line when the
    /// provider supplied one (NetEase tlyric / QQ trans / Kugou
    /// language). No data, no line — never fabricated.
    var showTranslation: Bool = true
    /// Global lyric sync offset in seconds; positive = lyrics light
    /// up earlier. Applied to word and line timing in the custom view.
    var syncOffsetSeconds: Double = 0
    /// Legacy: word-by-word overlay on the native single line was
    /// removed 2026-12-12 (native line is line-by-line; word-by-word
    /// lives in the custom view). Kept only so saved options decode.
    var nativeLineKaraoke: Bool = false

    init(textAlignment: KaraokeTextAlignment = .center, reversedDirection: Bool = false, enabled: Bool = true, blurIntensity: Double = 0.7, backgroundBlurRadius: Double = 90, glowIntensity: Double = 1.0, fontScale: Double = 1.0, simplifyChinese: Bool = true, showTranslation: Bool = true, syncOffsetSeconds: Double = 0, inactiveOpacity: Double = 0.5, blurDefaultMigrated: Bool = true, nativeLineKaraoke: Bool = false) {
        self.textAlignment = textAlignment
        self.reversedDirection = reversedDirection
        self.enabled = enabled
        self.blurIntensity = blurIntensity
        self.blurDefaultMigrated = blurDefaultMigrated
        self.backgroundBlurRadius = backgroundBlurRadius
        self.glowIntensity = glowIntensity
        self.fontScale = fontScale
        self.simplifyChinese = simplifyChinese
        self.showTranslation = showTranslation
        self.syncOffsetSeconds = syncOffsetSeconds
        self.inactiveOpacity = inactiveOpacity
        self.nativeLineKaraoke = nativeLineKaraoke
    }

    private enum CodingKeys: String, CodingKey {
        case textAlignment, reversedDirection, enabled, blurIntensity, backgroundBlurRadius, glowIntensity
        case fontScale, simplifyChinese, showTranslation, syncOffsetSeconds, inactiveOpacity, blurDefaultMigrated, nativeLineKaraoke
    }

    // Settings saved before these fields existed must keep decoding.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        textAlignment = try container.decodeIfPresent(KaraokeTextAlignment.self, forKey: .textAlignment) ?? .center
        reversedDirection = try container.decodeIfPresent(Bool.self, forKey: .reversedDirection) ?? false
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        blurIntensity = try container.decodeIfPresent(Double.self, forKey: .blurIntensity) ?? 0.7
        // One-time migration: options saved before the default dropped
        // to 0.7 still carry the old 1.5 default; move exactly that
        // value (small tolerance for slider step arithmetic). A user
        // who deliberately set 1.5 is moved once too — indistinguishable
        // from the untouched default — but the marker then persists, so
        // re-setting 1.5 afterwards sticks.
        blurDefaultMigrated = try container.decodeIfPresent(Bool.self, forKey: .blurDefaultMigrated) ?? false
        if !blurDefaultMigrated {
            if abs(blurIntensity - 1.5) < 0.001 {
                blurIntensity = 0.7
            }
            blurDefaultMigrated = true
        }
        backgroundBlurRadius = try container.decodeIfPresent(Double.self, forKey: .backgroundBlurRadius) ?? 90
        glowIntensity = try container.decodeIfPresent(Double.self, forKey: .glowIntensity) ?? 1.0
        fontScale = try container.decodeIfPresent(Double.self, forKey: .fontScale) ?? 1.0
        simplifyChinese = try container.decodeIfPresent(Bool.self, forKey: .simplifyChinese) ?? true
        showTranslation = try container.decodeIfPresent(Bool.self, forKey: .showTranslation) ?? true
        syncOffsetSeconds = try container.decodeIfPresent(Double.self, forKey: .syncOffsetSeconds) ?? 0
        inactiveOpacity = try container.decodeIfPresent(Double.self, forKey: .inactiveOpacity) ?? 0.5
        nativeLineKaraoke = try container.decodeIfPresent(Bool.self, forKey: .nativeLineKaraoke) ?? false
    }
}
