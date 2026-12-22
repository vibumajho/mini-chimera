/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import XCTest

@testable import ChimeraCore

final class PronunciationTests: XCTestCase {
    /// The engine catalog in `engine/src/ch_phoneme.c` `CH_ARPA` order, with
    /// the historical case-sensitive one-letter ARPABET bytes.
    private static let catalog: [(symbol: String, oneLetter: UInt8)] = [
        ("AA", UInt8(ascii: "a")), ("AE", UInt8(ascii: "@")), ("AH", UInt8(ascii: "A")),
        ("AO", UInt8(ascii: "c")), ("AW", UInt8(ascii: "W")), ("AY", UInt8(ascii: "Y")),
        ("EH", UInt8(ascii: "E")), ("ER", UInt8(ascii: "R")), ("EY", UInt8(ascii: "e")),
        ("IH", UInt8(ascii: "I")), ("IY", UInt8(ascii: "i")), ("OW", UInt8(ascii: "o")),
        ("OY", UInt8(ascii: "O")), ("UH", UInt8(ascii: "U")), ("UW", UInt8(ascii: "u")),
        ("B", UInt8(ascii: "b")), ("CH", UInt8(ascii: "C")), ("D", UInt8(ascii: "d")),
        ("DH", UInt8(ascii: "D")), ("F", UInt8(ascii: "f")), ("G", UInt8(ascii: "g")),
        ("HH", UInt8(ascii: "h")), ("JH", UInt8(ascii: "J")), ("K", UInt8(ascii: "k")),
        ("L", UInt8(ascii: "l")), ("M", UInt8(ascii: "m")), ("N", UInt8(ascii: "n")),
        ("NG", UInt8(ascii: "G")), ("P", UInt8(ascii: "p")), ("R", UInt8(ascii: "r")),
        ("S", UInt8(ascii: "s")), ("SH", UInt8(ascii: "S")), ("T", UInt8(ascii: "t")),
        ("TH", UInt8(ascii: "T")), ("V", UInt8(ascii: "v")), ("W", UInt8(ascii: "w")),
        ("Y", UInt8(ascii: "y")), ("Z", UInt8(ascii: "z")), ("ZH", UInt8(ascii: "Z")),
    ]

    func testCatalogMatchesEngineTableInOrder() throws {
        XCTAssertEqual(Pronunciation.allCases.count, Self.catalog.count)
        XCTAssertEqual(Self.catalog.count, 39)
        for (index, entry) in Self.catalog.enumerated() {
            let phoneme = try XCTUnwrap(Pronunciation(rawValue: UInt8(index)))
            XCTAssertEqual(phoneme.rawValue, UInt8(index), "\(entry.symbol) catalog index")
            XCTAssertEqual(phoneme.twoLetter, entry.symbol, "symbol at index \(index)")
            XCTAssertEqual(phoneme.oneLetter, entry.oneLetter, "one-letter byte for \(entry.symbol)")
        }
    }

    func testBidirectionalMappingIsLossless() throws {
        for entry in Self.catalog {
            let byByte = try XCTUnwrap(Pronunciation(oneLetter: entry.oneLetter))
            let bySymbol = try XCTUnwrap(Pronunciation(twoLetter: entry.symbol))
            XCTAssertEqual(byByte.twoLetter, entry.symbol)
            XCTAssertEqual(bySymbol.oneLetter, entry.oneLetter)
        }
    }

    func testOneLetterBytesAreUniqueSevenBit() {
        let bytes = Pronunciation.allCases.map(\.oneLetter)
        XCTAssertEqual(Set(bytes).count, bytes.count, "39 distinct bytes")
        for byte in bytes {
            XCTAssertLessThanOrEqual(byte, 0x7F, "byte must fit a MIDI data byte")
        }
    }

    func testTwoLetterSymbolsAreUnique() {
        let symbols = Pronunciation.allCases.map(\.twoLetter)
        XCTAssertEqual(Set(symbols).count, symbols.count)
    }

    /// Letter pairs that differ only by case must map to different phonemes.
    func testMappingIsCaseSensitive() {
        let pairs: [(byte: UInt8, expected: Pronunciation)] = [
            (UInt8(ascii: "a"), .aa), (UInt8(ascii: "A"), .ah),
            (UInt8(ascii: "e"), .ey), (UInt8(ascii: "E"), .eh),
            (UInt8(ascii: "i"), .iy), (UInt8(ascii: "I"), .ih),
            (UInt8(ascii: "o"), .ow), (UInt8(ascii: "O"), .oy),
            (UInt8(ascii: "u"), .uw), (UInt8(ascii: "U"), .uh),
            (UInt8(ascii: "w"), .w), (UInt8(ascii: "W"), .aw),
            (UInt8(ascii: "y"), .y), (UInt8(ascii: "Y"), .ay),
            (UInt8(ascii: "c"), .ao), (UInt8(ascii: "C"), .ch),
            (UInt8(ascii: "d"), .d), (UInt8(ascii: "D"), .dh),
            (UInt8(ascii: "g"), .g), (UInt8(ascii: "G"), .ng),
            (UInt8(ascii: "r"), .r), (UInt8(ascii: "R"), .er),
            (UInt8(ascii: "s"), .s), (UInt8(ascii: "S"), .sh),
            (UInt8(ascii: "t"), .t), (UInt8(ascii: "T"), .th),
            (UInt8(ascii: "z"), .z), (UInt8(ascii: "Z"), .zh),
        ]
        for pair in pairs {
            XCTAssertEqual(Pronunciation(oneLetter: pair.byte), pair.expected,
                           "byte \(pair.byte) must map case-sensitively")
        }
    }

    func testTwoLetterLookupIsCaseSensitive() {
        XCTAssertEqual(Pronunciation(twoLetter: "AA"), .aa)
        XCTAssertEqual(Pronunciation(twoLetter: "ZH"), .zh)
        XCTAssertNil(Pronunciation(twoLetter: "aa"))
        XCTAssertNil(Pronunciation(twoLetter: "zh"))
        XCTAssertNil(Pronunciation(twoLetter: "aH"))
        XCTAssertNil(Pronunciation(twoLetter: "Ah"))
    }

    /// Plain consonants are one-letter ARPABET spellings; digraphs are two.
    func testOneLetterSpellingsResolveAndRejectLookalikes() {
        XCTAssertEqual(Pronunciation(twoLetter: "B"), .b)
        XCTAssertEqual(Pronunciation(twoLetter: "S"), .s)
        XCTAssertEqual(Pronunciation(twoLetter: "T"), .t)
        XCTAssertEqual(Pronunciation(twoLetter: "SH"), .sh)
        XCTAssertNil(Pronunciation(twoLetter: "b")) // lowercase single letter
        XCTAssertNil(Pronunciation(twoLetter: "s"))
        XCTAssertNil(Pronunciation(twoLetter: "A")) // a letter that is no symbol
    }

    func testInvalidOneLetterBytesAreRejected() {
        for byte: UInt8 in [0, 9, 32, 33, 47, 63, 94, 126, 127, 128, 200, 255] {
            XCTAssertNil(Pronunciation(oneLetter: byte), "byte \(byte) must be rejected")
        }
    }

    func testInvalidTwoLetterStringsAreRejected() {
        for symbol in ["", "A", "AAA", "aaaa", "aa", "aA", "ZZ", "é", "ÉH", "A\u{301}", "AA\u{301}"] {
            XCTAssertNil(Pronunciation(twoLetter: symbol), "symbol \(symbol) must be rejected")
        }
    }

    func testArpabetDictionaryConstant() {
        XCTAssertEqual(Pronunciation.arpabetDictionary, 76)
    }
}
