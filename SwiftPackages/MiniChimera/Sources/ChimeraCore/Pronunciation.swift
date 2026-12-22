/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

/// A base ARPAbet symbol of the Chimera Vocal engine's phoneme catalog.
///
/// Case order, spellings and one-letter bytes mirror the engine's `CH_ARPA`
/// table (`engine/src/ch_phoneme.c`, itself extracted from Shan-Sherif's
/// fm-1-chimera-vocal C port of Jameson Hodge's CHIMERA, MIT), so a symbol
/// list can never drift from what the resolver accepts. `rawValue` is the
/// catalog index.
///
/// All mapping data is fixed; only `twoLetter` builds a `String`. Safe for
/// render-thread use.
public enum Pronunciation: UInt8, CaseIterable, Sendable {
    case aa, ae, ah, ao, aw, ay, eh, er, ey, ih, iy, ow, oy, uh, uw
    case b, ch, d, dh, f, g, hh, jh, k, l, m, n, ng, p, r, s, sh, t, th, v, w, y, z, zh

    /// CC6 value that selects the ARPABET dictionary in the
    /// `speech-synth-nrpn-poc` exchange (README, "Pronunciation Exchange
    /// Format").
    public static let arpabetDictionary: UInt8 = 76

    /// Case-sensitive one-letter ARPABET byte per catalog position: 39 distinct
    /// 7-bit ASCII values (historical one-letter ARPABET).
    private static let oneLetterTable: [UInt8] = [
        UInt8(ascii: "a"), UInt8(ascii: "@"), UInt8(ascii: "A"), UInt8(ascii: "c"), UInt8(ascii: "W"),
        UInt8(ascii: "Y"), UInt8(ascii: "E"), UInt8(ascii: "R"), UInt8(ascii: "e"), UInt8(ascii: "I"),
        UInt8(ascii: "i"), UInt8(ascii: "o"), UInt8(ascii: "O"), UInt8(ascii: "U"), UInt8(ascii: "u"),
        UInt8(ascii: "b"), UInt8(ascii: "C"), UInt8(ascii: "d"), UInt8(ascii: "D"), UInt8(ascii: "f"),
        UInt8(ascii: "g"), UInt8(ascii: "h"), UInt8(ascii: "J"), UInt8(ascii: "k"), UInt8(ascii: "l"),
        UInt8(ascii: "m"), UInt8(ascii: "n"), UInt8(ascii: "G"), UInt8(ascii: "p"), UInt8(ascii: "r"),
        UInt8(ascii: "s"), UInt8(ascii: "S"), UInt8(ascii: "t"), UInt8(ascii: "T"), UInt8(ascii: "v"),
        UInt8(ascii: "w"), UInt8(ascii: "y"), UInt8(ascii: "z"), UInt8(ascii: "Z"),
    ]

    /// Two-letter ARPABET spelling per catalog position.
    private static let symbolTable: [String] = [
        "AA", "AE", "AH", "AO", "AW", "AY", "EH", "ER", "EY", "IH", "IY", "OW", "OY", "UH", "UW",
        "B", "CH", "D", "DH", "F", "G", "HH", "JH", "K", "L", "M", "N", "NG", "P", "R", "S", "SH",
        "T", "TH", "V", "W", "Y", "Z", "ZH",
    ]

    /// Byte → phoneme, indexed by 7-bit value; `nil` where no symbol maps.
    private static let oneLetterLookup: [Pronunciation?] = {
        var table = [Pronunciation?](repeating: nil, count: 128)
        for (index, byte) in oneLetterTable.enumerated() {
            precondition(byte <= 0x7F, "one-letter ARPABET bytes must be 7-bit")
            table[Int(byte)] = Pronunciation(rawValue: UInt8(index))!
        }
        return table
    }()

    /// One- or two-letter ARPABET spelling → phoneme, keyed as
    /// `first << 8 | second` (`second` is 0 for one-letter symbols).
    private static let symbolLookup: [UInt16: Pronunciation] = {
        var table: [UInt16: Pronunciation] = [:]
        for (index, symbol) in symbolTable.enumerated() {
            precondition((1...2).contains(symbol.unicodeScalars.count), "ARPABET symbols are one- or two-letter")
            var scalars = symbol.unicodeScalars.makeIterator()
            let first = scalars.next()!
            let second = scalars.next() // nil for one-letter symbols
            precondition(first.isASCII && (second?.isASCII ?? true), "ARPABET symbols are ASCII")
            let key = UInt16(first.value) << 8 | (second.map { UInt16($0.value) } ?? 0)
            table[key] = Pronunciation(rawValue: UInt8(index))!
        }
        return table
    }()

    /// The symbol's case-sensitive one-letter ARPABET byte (7-bit ASCII).
    public var oneLetter: UInt8 { Self.oneLetterTable[Int(rawValue)] }

    /// The symbol's ARPABET spelling (one letter for plain consonants, two
    /// for vowels and digraphs).
    public var twoLetter: String { Self.symbolTable[Int(rawValue)] }

    /// Lossless lookup by one-letter ARPABET byte; case-sensitive.
    public init?(oneLetter: UInt8) {
        guard oneLetter <= 0x7F, let phoneme = Self.oneLetterLookup[Int(oneLetter)] else { return nil }
        self = phoneme
    }

    /// Lossless lookup by ARPABET spelling: one or two ASCII scalars,
    /// case-sensitive.
    public init?(twoLetter: String) {
        var scalars = twoLetter.unicodeScalars.makeIterator()
        guard let first = scalars.next(), first.isASCII else { return nil }
        let second = scalars.next()
        if let second {
            guard second.isASCII, scalars.next() == nil else { return nil }
        } else {
            guard scalars.next() == nil else { return nil }
        }
        let key = UInt16(first.value) << 8 | (second.map { UInt16($0.value) } ?? 0)
        guard let phoneme = Self.symbolLookup[key] else { return nil }
        self = phoneme
    }
}
