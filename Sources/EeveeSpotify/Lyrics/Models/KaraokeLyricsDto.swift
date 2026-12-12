import Foundation

/// Codable, like the line and lyrics types below: downloads save them for the offline custom view.
struct KaraokeSyllableDto: Codable {
    var text: String
    var startMs: Int
    var endMs: Int
    var isPartOfWord: Bool
}

extension Array where Element == KaraokeSyllableDto {
    // isPartOfWord glues a syllable to the next one, so spacing and grouping follow the previous flag.
    var plainText: String {
        var text = ""
        var previousIsPartOfWord = false
        for syllable in self {
            if !text.isEmpty && !previousIsPartOfWord {
                text += " "
            }
            text += syllable.text
            previousIsPartOfWord = syllable.isPartOfWord
        }
        return text
    }
}

enum KaraokeTextDirection {
    case leftToRight
    case rightToLeft
}

struct KaraokeLineDto: Codable {
    var syllables: [KaraokeSyllableDto]
    var startMs: Int
    var endMs: Int
    /// Chinese translation of this line when the provider supplied one
    /// (NetEase tlyric / QQ trans / Kugou KRC language). Optional so
    /// lyrics saved before this field existed still decode.
    var translation: String? = nil

    var plainText: String { syllables.plainText }

    /// Wrappable units for the flow layout. Each CJK character is its own
    /// unit so long Chinese lines (which have no spaces) can wrap between
    /// characters instead of being one unbreakable "word" clipped at both
    /// edges — the portrait cut Brandy reported on #38. Latin runs stay
    /// whole and group by isPartOfWord as before. plainText is unaffected
    /// (it reads `syllables`, not these units).
    var words: [[KaraokeSyllableDto]] {
        var result: [[KaraokeSyllableDto]] = []
        var current: [KaraokeSyllableDto] = []
        func flush() {
            if !current.isEmpty { result.append(current); current = [] }
        }
        for syllable in syllables {
            for unit in syllable.wrappableUnits {
                if unit.isCJK {
                    flush()
                    result.append([unit.syllable])
                } else if current.isEmpty || current.last?.isPartOfWord == true {
                    current.append(unit.syllable)
                } else {
                    flush()
                    current = [unit.syllable]
                }
            }
        }
        flush()
        return result
    }

    // Hebrew/Arabic/Syriac/Thaana blocks read RTL, Latin/Cyrillic/Greek LTR; nil for lines with neither ("♪", "(2x)").
    var strongDirection: KaraokeTextDirection? {
        for scalar in plainText.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x05FF,  // Hebrew
                 0x0600...0x06FF,  // Arabic (includes Persian, Urdu, etc.)
                 0x0700...0x074F,  // Syriac
                 0x0750...0x077F,  // Arabic Supplement
                 0x0780...0x07BF,  // Thaana
                 0x0800...0x085F,  // Samaritan & Mandaic
                 0x0870...0x089F,  // Arabic Extended-B
                 0x08A0...0x08FF,  // Arabic Extended-A
                 0xFB1D...0xFB4F,  // Hebrew Presentation Forms
                 0xFB50...0xFDFF,  // Arabic Presentation Forms-A
                 0xFE70...0xFEFF,  // Arabic Presentation Forms-B
                 0x10EC0...0x10EFF: // Arabic Extended-C
                return .rightToLeft
            case 0x0041...0x005A, 0x0061...0x007A,  // Basic Latin
                 0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x00FF, // Latin-1 Supplement
                 0x0100...0x024F,  // Latin Extended-A & B
                 0x0370...0x03FF,  // Greek
                 0x0400...0x04FF:  // Cyrillic
                return .leftToRight
            default:
                continue
            }
        }
        return nil
    }
}

struct KaraokeLyricsDto: Codable {
    var lines: [KaraokeLineDto]

    var isRTL: Bool {
        var rtl = 0, ltr = 0
        for line in lines {
            switch line.strongDirection {
            case .rightToLeft: rtl += 1
            case .leftToRight: ltr += 1
            case nil: continue
            }
        }
        return rtl > ltr
    }

    var songWriters: [String]
    var providerCode: String?
    /// Display name for the credits footer. Nil means no provider label is shown.
    var providerName: String? = nil
    /// Album cover URL from the lyrics provider, carried over from
    /// LyricsDto.coverArtURL (QQ via y.gtimg.cn, NetEase via the Seoul
    /// detail endpoint, Qishui via seo_track). The custom lyrics view
    /// downloads its big cover from this instead of relying on
    /// AlbumArtLocator, which failed on-device and left the background on
    /// the flat placeholder gradient. Nil when the provider gave no cover.
    var coverArtURL: String? = nil
    var uploaderName: String? = nil
    var uploaderUrl: String? = nil
    var makerName: String? = nil
    var makerUrl: String? = nil

    /// A copy with every lyric syllable (and the provider/uploader/maker
    /// names) converted to Simplified Chinese for display (Brandy:
    /// "歌词繁体自动转换简体"). Matching and caching use the original text;
    /// only the copy handed to the view is converted, so this never
    /// changes what gets matched or stored.
    var simplifiedForDisplay: KaraokeLyricsDto {
        var copy = self
        copy.lines = lines.map { line in
            var l = line
            l.syllables = line.syllables.map { s in
                var ns = s
                ns.text = s.text.simplifiedChinese
                return ns
            }
            if let t = l.translation { l.translation = t.simplifiedChinese }
            return l
        }
        if let p = copy.providerName { copy.providerName = p.simplifiedChinese }
        if let u = copy.uploaderName { copy.uploaderName = u.simplifiedChinese }
        if let m = copy.makerName { copy.makerName = m.simplifiedChinese }
        return copy
    }
}

extension String {
    /// Traditional → Simplified Chinese for display. Returns the original
    /// string unchanged when the transform is unavailable or the string
    /// has no Traditional characters. Same transform the matching code
    /// already uses (normalizedForMatch in MetingLyricsRepository).
    var simplifiedChinese: String {
        applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? self
    }

    var containsCJK: Bool { contains { $0.isCJK } }
}

extension Character {
    /// Han / Hiragana / Katakana / Hangul / CJK punctuation & fullwidth —
    /// characters that can break between each other when wrapping.
    var isCJK: Bool {
        guard let scalar = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
        switch scalar.value {
        case 0x3000...0x30FF,   // CJK symbols/punctuation, Hiragana, Katakana
             0x3400...0x4DBF,   // Han Extension A
             0x4E00...0x9FFF,   // Han
             0xAC00...0xD7AF,   // Hangul syllables
             0xF900...0xFAFF,   // Han compatibility
             0xFF00...0xFFEF:   // Fullwidth forms
            return true
        default:
            return false
        }
    }
}

extension KaraokeSyllableDto {
    /// This syllable split into wrappable units: each CJK character alone,
    /// consecutive non-CJK characters (including spaces) as one run. Timing
    /// is copied to every unit; a line-synced whole-line syllable therefore
    /// lights up together, and per-character karaoke timing is preserved.
    var wrappableUnits: [(syllable: KaraokeSyllableDto, isCJK: Bool)] {
        guard text.containsCJK else { return [(self, false)] }
        var units: [(KaraokeSyllableDto, Bool)] = []
        var run = ""
        func flushRun() {
            if !run.isEmpty {
                var copy = self
                copy.text = run
                units.append((copy, false))
                run = ""
            }
        }
        for character in text {
            if character.isCJK {
                flushRun()
                var copy = self
                copy.text = String(character)
                units.append((copy, true))
            } else {
                run.append(character)
            }
        }
        flushRun()
        return units
    }
}
