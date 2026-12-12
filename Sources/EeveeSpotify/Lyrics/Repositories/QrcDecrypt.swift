import Foundation

/// QQ Music QRC decryption.
///
/// QQ's cipher is DES-shaped but deliberately non-standard: the S-boxes,
/// key-byte bit order and one PC-2 indexing quirk differ from textbook
/// DES, so CommonCrypto's 3DES cannot decrypt QRC (verified on-device
/// logs / VM checks in Dec 2026 — standard 3DES yields garbage with no
/// zlib header). The tables and round structure below are ported
/// table-for-table from AMLL's `packages/lyric/src/formats/eqrc`
/// (`constants.ts` + `custom-des.ts`, amll-dev/applemusic-like-lyrics,
/// AGPL-3.0; itself migrated from apoint123/qrc-decoder).
///
/// Pipeline: hex cipher -> non-standard 3DES ECB, decrypt order
/// D(K3) -> E(K2) -> D(K1) with the 24-byte key
/// "!@#)(*$%123ZXC!@!@#)(NHL" -> zlib inflate (the shared Kugou
/// Compression-framework tool) -> UTF-8 XML carrying the QRC text in
/// `Lyric_1`'s `LyricContent` attribute. This type only decrypts;
/// XML extraction and QRC parsing live in `QQMusicLyricsRepository`.
enum QrcDecrypt {
    // MARK: - Keys

    private static let key1: [UInt8] = Array("!@#)(*$%".utf8)
    private static let key2: [UInt8] = Array("123ZXC!@".utf8)
    private static let key3: [UInt8] = Array("!@#)(NHL".utf8)

    private enum Mode {
        case encrypt
        case decrypt
    }

    /// Decrypt schedules in application order: D(K3) -> E(K2) -> D(K1).
    private static let decryptSchedules: [[UInt32]] = [
        keySchedule(key: key3, mode: .decrypt),
        keySchedule(key: key2, mode: .encrypt),
        keySchedule(key: key1, mode: .decrypt),
    ]

    // MARK: - Tables (ported verbatim from AMLL eqrc/constants.ts)

    private static let sBoxes: [[UInt8]] = [
        [ // SBOX1
            14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
            0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
            4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
            15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
        ],
        [ // SBOX2
            15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
            3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5,
            0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
            13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
        ],
        [ // SBOX3
            10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
            13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
            13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
            1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
        ],
        [ // SBOX4
            7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
            13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
            10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
            3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
        ],
        [ // SBOX5
            2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
            14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
            4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
            11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
        ],
        [ // SBOX6
            12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
            10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
            9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
            4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
        ],
        [ // SBOX7
            4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
            13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
            1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
            6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
        ],
        [ // SBOX8
            13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
            1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
            7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
            2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
        ],
    ]

    /// P-box permutation (1-based source bit positions).
    private static let pBox: [Int] = [
        16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
        2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
    ]

    /// Expansion (E-box) table (1-based source bit positions).
    private static let eBoxTable: [Int] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11,
        12, 13, 12, 13, 14, 15, 16, 17, 16, 17, 18, 19, 20, 21, 20, 21,
        22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
    ]

    /// Per-round key rotation amounts.
    private static let keyRoundShift: [Int] = [
        1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1,
    ]

    /// PC-1, C half (0-based bit positions in QQ's key bit order).
    private static let keyPermC: [Int] = [
        56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17, 9, 1,
        58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35,
    ]

    /// PC-1, D half (0-based bit positions in QQ's key bit order).
    private static let keyPermD: [Int] = [
        62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5,
        60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3,
    ]

    /// PC-2 compression permutation (0-based positions into C||D).
    private static let keyCompression: [Int] = [
        13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3,
        25, 7, 15, 6, 26, 19, 12, 1, 40, 51, 30, 36, 46, 54, 29, 39,
        50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31,
    ]

    /// Initial permutation (1-based source bit positions).
    private static let ipRule: [Int] = [
        34, 42, 50, 58, 2, 10, 18, 26, 36, 44, 52, 60, 4, 12, 20, 28,
        38, 46, 54, 62, 6, 14, 22, 30, 40, 48, 56, 64, 8, 16, 24, 32,
        33, 41, 49, 57, 1, 9, 17, 25, 35, 43, 51, 59, 3, 11, 19, 27,
        37, 45, 53, 61, 5, 13, 21, 29, 39, 47, 55, 63, 7, 15, 23, 31,
    ]

    /// Inverse initial permutation (1-based source bit positions).
    private static let invIpRule: [Int] = [
        37, 5, 45, 13, 53, 21, 61, 29, 38, 6, 46, 14, 54, 22, 62, 30,
        39, 7, 47, 15, 55, 23, 63, 31, 40, 8, 48, 16, 56, 24, 64, 32,
        33, 1, 41, 9, 49, 17, 57, 25, 34, 2, 42, 10, 50, 18, 58, 26,
        35, 3, 43, 11, 51, 19, 59, 27, 36, 4, 44, 12, 52, 20, 60, 28,
    ]

    // MARK: - Generated lookup tables

    private static let ipTables = makePermutationTables(rule: ipRule)
    private static let invIpTables = makePermutationTables(rule: invIpRule)
    private static let spTable = makeSpTable()
    private static let eBoxTables = makeEBoxTables()

    // MARK: - Public entry points

    /// Decrypts a hex-encoded QRC cipher (the `lyric` field of QQ's
    /// musicu GetPlayLyricInfo response when crypt=1). Returns the
    /// inflated UTF-8 XML text, or nil on any failure (bad hex, length
    /// not a multiple of 8, inflate error, non-UTF-8 output).
    static func decryptHex(_ hex: String) -> String? {
        guard let cipher = hexDecode(hex) else { return nil }
        return decrypt(cipher)
    }

    /// Decrypts raw QRC cipher bytes. Same contract as `decryptHex`.
    static func decrypt(_ cipher: [UInt8]) -> String? {
        guard !cipher.isEmpty, cipher.count % 8 == 0 else { return nil }

        var decrypted = [UInt8](repeating: 0, count: cipher.count)
        var temp1 = [UInt8](repeating: 0, count: 8)
        var temp2 = [UInt8](repeating: 0, count: 8)
        for offset in stride(from: 0, to: cipher.count, by: 8) {
            desCrypt(
                input: cipher, inputOffset: offset,
                output: &temp1, outputOffset: 0,
                schedule: decryptSchedules[0]
            )
            desCrypt(
                input: temp1, inputOffset: 0,
                output: &temp2, outputOffset: 0,
                schedule: decryptSchedules[1]
            )
            desCrypt(
                input: temp2, inputOffset: 0,
                output: &decrypted, outputOffset: offset,
                schedule: decryptSchedules[2]
            )
        }

        // QQ zero-pads the zlib stream to a block boundary. The shared
        // inflate tool expects the Adler tail at the very end, so try
        // dropping 0...7 trailing zero bytes; the exact-stream variant
        // is among them. Prefer a result that looks like the expected
        // XML payload, but keep the first inflatable text as fallback.
        var trailingZeros = 0
        while trailingZeros < decrypted.count,
              decrypted[decrypted.count - 1 - trailingZeros] == 0 {
            trailingZeros += 1
        }
        var firstText: String?
        for drop in 0...min(7, trailingZeros) {
            let candidate = Data(decrypted.dropLast(drop))
            guard let inflated = KugouLyricsRepository.inflateZlib(candidate),
                  var text = String(data: inflated, encoding: .utf8) else {
                continue
            }
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if text.contains("LyricContent") || text.contains("<QrcInfos") {
                return text
            }
            if firstText == nil { firstText = text }
        }
        return firstText
    }

    /// Strict hex decoding (whitespace tolerated). Nil on odd length
    /// or any non-hex character.
    static func hexDecode(_ hex: String) -> [UInt8]? {
        let compact = hex.filter { !$0.isWhitespace }
        guard !compact.isEmpty, compact.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(compact.count / 2)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            guard let byte = UInt8(compact[index..<next], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    // MARK: - Key schedule

    /// Extracts bits from an 8-byte key per a 0-based permutation table,
    /// returning them high-aligned in a UInt32 (first table entry at
    /// bit 31). QQ treats the key as two little-endian 32-bit words:
    /// bit position 0 is the MSB of key[3], position 31 the LSB of
    /// key[0], position 32 the MSB of key[7], and so on.
    private static func permuteFromKeyBytes(key: [UInt8], table: [Int]) -> UInt32 {
        var output: UInt32 = 0
        for (index, pos) in table.enumerated() {
            let wordIndex = pos >> 5
            let bitInWord = pos & 31
            let byteInWord = bitInWord >> 3
            let bitInByte = bitInWord & 7
            let byteIndex = wordIndex * 4 + 3 - byteInWord
            let bit = (key[byteIndex] >> (7 - bitInByte)) & 1
            if bit == 1 {
                output |= UInt32(1) << UInt32(31 - index)
            }
        }
        return output
    }

    /// Rotates a high-aligned 28-bit value (bits 31...4) left.
    private static func rotateLeft28Bit(_ value: UInt32, amount: Int) -> UInt32 {
        let mask: UInt32 = 0xFFFF_FFF0
        let val = value & mask
        let shifted = (val << UInt32(amount)) | (val >> UInt32(28 - amount))
        return shifted & mask
    }

    /// 16 round subkeys, each stored as two 24-bit halves
    /// (schedule[2i] = high, schedule[2i+1] = low). Decrypt mode stores
    /// the rounds in reverse order, as in the AMLL implementation.
    private static func keySchedule(key: [UInt8], mode: Mode) -> [UInt32] {
        var schedule = [UInt32](repeating: 0, count: 32)
        var c = permuteFromKeyBytes(key: key, table: keyPermC)
        var d = permuteFromKeyBytes(key: key, table: keyPermD)

        for round in 0..<16 {
            let shift = keyRoundShift[round]
            c = rotateLeft28Bit(c, amount: shift)
            d = rotateLeft28Bit(d, amount: shift)

            let target = mode == .decrypt ? 15 - round : round
            var subkey48: UInt64 = 0
            for (index, pos) in keyCompression.enumerated() {
                let bit: UInt32
                if pos < 28 {
                    bit = (c >> UInt32(31 - pos)) & 1
                } else {
                    // QQ quirk (AMLL custom-des.ts): the D half is read
                    // at pos - 27, not pos - 28.
                    bit = (d >> UInt32(31 - (pos - 27))) & 1
                }
                if bit == 1 {
                    subkey48 |= UInt64(1) << UInt64(47 - index)
                }
            }

            let high24 = UInt32((subkey48 >> 24) & 0xFF_FFFF)
            let low24 = UInt32(subkey48 & 0xFF_FFFF)
            schedule[target * 2] = high24
            schedule[target * 2 + 1] = low24
        }
        return schedule
    }

    // MARK: - Block cipher

    private static func applyPermutation(_ input: UInt64, rule: [Int]) -> UInt64 {
        var output: UInt64 = 0
        for index in 0..<64 {
            let sourceBit = rule[index]
            if (input >> UInt64(64 - sourceBit)) & 1 == 1 {
                output |= UInt64(1) << UInt64(63 - index)
            }
        }
        return output
    }

    /// Per-byte-position lookup tables for a 64-bit permutation, split
    /// into left/right 32-bit halves (AMLL generatePermutationTables).
    private static func makePermutationTables(
        rule: [Int]
    ) -> (left: [UInt32], right: [UInt32]) {
        var left = [UInt32](repeating: 0, count: 2048)
        var right = [UInt32](repeating: 0, count: 2048)
        for bytePos in 0..<8 {
            for byteVal in 0..<256 {
                let input = UInt64(byteVal) << UInt64(56 - bytePos * 8)
                let permuted = applyPermutation(input, rule: rule)
                let index = (bytePos << 8) | byteVal
                left[index] = UInt32((permuted >> 32) & 0xFFFF_FFFF)
                right[index] = UInt32(permuted & 0xFFFF_FFFF)
            }
        }
        return (left, right)
    }

    /// S-box lookup index for a 6-bit input (QQ's bit rearrangement).
    private static func sBoxIndex(_ value: Int) -> Int {
        (value & 0x20) | ((value & 0x1F) >> 1) | ((value & 0x01) << 4)
    }

    private static func applyPBox(_ input: UInt32) -> UInt32 {
        var output: UInt32 = 0
        for index in 0..<32 {
            let sourceBit = pBox[index]
            let sourceMask = UInt32(1) << UInt32(32 - sourceBit)
            if input & sourceMask != 0 {
                output |= UInt32(1) << UInt32(31 - index)
            }
        }
        return output
    }

    /// Combined S-box + P-box table: 8 boxes x 64 inputs.
    private static func makeSpTable() -> [UInt32] {
        var table = [UInt32](repeating: 0, count: 512)
        for boxIndex in 0..<8 {
            for input in 0..<64 {
                let fourBitOutput = UInt32(sBoxes[boxIndex][sBoxIndex(input)])
                let prePBox = fourBitOutput << UInt32(28 - boxIndex * 4)
                table[(boxIndex << 6) | input] = applyPBox(prePBox)
            }
        }
        return table
    }

    /// E-box expansion tables: per input byte position, the high and
    /// low 24 bits of the 48-bit expansion.
    private static func makeEBoxTables() -> (high: [UInt32], low: [UInt32]) {
        var high = [UInt32](repeating: 0, count: 1024)
        var low = [UInt32](repeating: 0, count: 1024)
        for chunkIndex in 0..<4 {
            let shiftIn32 = (3 - chunkIndex) * 8
            for byteVal in 0..<256 {
                let input = UInt32(byteVal) << UInt32(shiftIn32)
                var high24: UInt32 = 0
                var low24: UInt32 = 0
                for index in 0..<24 {
                    let sourceBit = eBoxTable[index]
                    if (input >> UInt32(32 - sourceBit)) & 1 == 1 {
                        high24 |= UInt32(1) << UInt32(23 - index)
                    }
                }
                for index in 24..<48 {
                    let sourceBit = eBoxTable[index]
                    if (input >> UInt32(32 - sourceBit)) & 1 == 1 {
                        low24 |= UInt32(1) << UInt32(47 - index)
                    }
                }
                let tableIndex = (chunkIndex << 8) | byteVal
                high[tableIndex] = high24
                low[tableIndex] = low24
            }
        }
        return (high, low)
    }

    /// DES F function with QQ's tables.
    private static func fFunction(
        state: UInt32,
        keyHigh24: UInt32,
        keyLow24: UInt32
    ) -> UInt32 {
        let b0 = Int((state >> 24) & 0xFF)
        let b1 = Int((state >> 16) & 0xFF)
        let b2 = Int((state >> 8) & 0xFF)
        let b3 = Int(state & 0xFF)

        let eBoxHigh = eBoxTables.high[b0]
            | eBoxTables.high[256 | b1]
            | eBoxTables.high[512 | b2]
            | eBoxTables.high[768 | b3]
        let eBoxLow = eBoxTables.low[b0]
            | eBoxTables.low[256 | b1]
            | eBoxTables.low[512 | b2]
            | eBoxTables.low[768 | b3]

        let xorHigh = eBoxHigh ^ keyHigh24
        let xorLow = eBoxLow ^ keyLow24

        return spTable[Int((xorHigh >> 18) & 0x3F)]
            | spTable[64 | Int((xorHigh >> 12) & 0x3F)]
            | spTable[128 | Int((xorHigh >> 6) & 0x3F)]
            | spTable[192 | Int(xorHigh & 0x3F)]
            | spTable[256 | Int((xorLow >> 18) & 0x3F)]
            | spTable[320 | Int((xorLow >> 12) & 0x3F)]
            | spTable[384 | Int((xorLow >> 6) & 0x3F)]
            | spTable[448 | Int(xorLow & 0x3F)]
    }

    /// One 64-bit block through the non-standard DES (encrypt or
    /// decrypt, decided by the schedule's round order).
    private static func desCrypt(
        input: [UInt8],
        inputOffset: Int,
        output: inout [UInt8],
        outputOffset: Int,
        schedule: [UInt32]
    ) {
        var left: UInt32 = 0
        var right: UInt32 = 0
        for index in 0..<8 {
            let tableIndex = (index << 8) | Int(input[inputOffset + index])
            left |= ipTables.left[tableIndex]
            right |= ipTables.right[tableIndex]
        }

        for round in 0..<15 {
            let temp = right
            right = left ^ fFunction(
                state: right,
                keyHigh24: schedule[round * 2],
                keyLow24: schedule[round * 2 + 1]
            )
            left = temp
        }
        left = left ^ fFunction(
            state: right,
            keyHigh24: schedule[30],
            keyLow24: schedule[31]
        )

        var outLeft: UInt32 = 0
        var outRight: UInt32 = 0
        for index in 0..<4 {
            let leftIndex = (index << 8) | Int((left >> UInt32(24 - index * 8)) & 0xFF)
            outLeft |= invIpTables.left[leftIndex]
            outRight |= invIpTables.right[leftIndex]

            let rightIndex = ((index + 4) << 8) | Int((right >> UInt32(24 - index * 8)) & 0xFF)
            outLeft |= invIpTables.left[rightIndex]
            outRight |= invIpTables.right[rightIndex]
        }

        output[outputOffset] = UInt8((outLeft >> 24) & 0xFF)
        output[outputOffset + 1] = UInt8((outLeft >> 16) & 0xFF)
        output[outputOffset + 2] = UInt8((outLeft >> 8) & 0xFF)
        output[outputOffset + 3] = UInt8(outLeft & 0xFF)
        output[outputOffset + 4] = UInt8((outRight >> 24) & 0xFF)
        output[outputOffset + 5] = UInt8((outRight >> 16) & 0xFF)
        output[outputOffset + 6] = UInt8((outRight >> 8) & 0xFF)
        output[outputOffset + 7] = UInt8(outRight & 0xFF)
    }
}
