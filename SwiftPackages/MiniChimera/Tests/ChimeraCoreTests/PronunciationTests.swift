/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import XCTest

@testable import ChimeraCore

final class PronunciationTests: XCTestCase {
    /// The canonical phoneme catalog shared with the C engine table: one
    /// row per raw index, fields (canonical IPA, X-SAMPA, optional base
    /// ARPAbet, optional original one-letter ARPAbet byte).
    /// Backslash/backtick characters are literal X-SAMPA.
    private static let catalog: [(ipa: String, xSampa: String, arpabet: String?,
                                  arpabetValue: UInt8?)] = [
        ("ɑ", "A", "AA", UInt8(ascii: "a")), ("æ", "{", "AE", UInt8(ascii: "@")),
        ("ʌ", "V", "AH", UInt8(ascii: "A")), ("ɔ", "O", "AO", UInt8(ascii: "c")),
        ("aʊ", "aU", "AW", UInt8(ascii: "W")), ("aɪ", "aI", "AY", UInt8(ascii: "Y")),
        ("ɛ", "E", "EH", UInt8(ascii: "E")), ("ɝ", "3`", "ER", UInt8(ascii: "R")),
        ("eɪ", "eI", "EY", UInt8(ascii: "e")), ("ɪ", "I", "IH", UInt8(ascii: "I")),
        ("i", "i", "IY", UInt8(ascii: "i")), ("oʊ", "oU", "OW", UInt8(ascii: "o")),
        ("ɔɪ", "OI", "OY", UInt8(ascii: "O")), ("ʊ", "U", "UH", UInt8(ascii: "U")),
        ("u", "u", "UW", UInt8(ascii: "u")),
        ("b", "b", "B", UInt8(ascii: "b")), ("tʃ", "tS", "CH", UInt8(ascii: "C")),
        ("d", "d", "D", UInt8(ascii: "d")), ("ð", "D", "DH", UInt8(ascii: "D")),
        ("f", "f", "F", UInt8(ascii: "f")), ("g", "g", "G", UInt8(ascii: "g")),
        ("h", "h", "HH", UInt8(ascii: "h")), ("dʒ", "dZ", "JH", UInt8(ascii: "J")),
        ("k", "k", "K", UInt8(ascii: "k")), ("l", "l", "L", UInt8(ascii: "l")),
        ("m", "m", "M", UInt8(ascii: "m")), ("n", "n", "N", UInt8(ascii: "n")),
        ("ŋ", "N", "NG", UInt8(ascii: "G")), ("p", "p", "P", UInt8(ascii: "p")),
        ("ɹ", "r\\", "R", UInt8(ascii: "r")), ("s", "s", "S", UInt8(ascii: "s")),
        ("ʃ", "S", "SH", UInt8(ascii: "S")), ("t", "t", "T", UInt8(ascii: "t")),
        ("θ", "T", "TH", UInt8(ascii: "T")), ("v", "v", "V", UInt8(ascii: "v")),
        ("w", "w", "W", UInt8(ascii: "w")), ("j", "j", "Y", UInt8(ascii: "y")),
        ("z", "z", "Z", UInt8(ascii: "z")), ("ʒ", "Z", "ZH", UInt8(ascii: "Z")),
        ("ʈ", "t`", nil, nil), ("ɖ", "d`", nil, nil), ("c", "c", nil, nil),
        ("ɟ", "J\\", nil, nil), ("q", "q", nil, nil), ("ɢ", "G\\", nil, nil),
        ("ʔ", "?", nil, nil), ("ɱ", "F", nil, nil), ("ɳ", "n`", nil, nil),
        ("ɲ", "J", nil, nil), ("ɴ", "N\\", nil, nil), ("ɸ", "p\\", nil, nil),
        ("β", "B", nil, nil), ("ʂ", "s`", nil, nil), ("ʐ", "z`", nil, nil),
        ("ç", "C", nil, nil), ("ʝ", "j\\", nil, nil), ("x", "x", nil, nil),
        ("ɣ", "G", nil, nil), ("χ", "X", nil, nil), ("ʁ", "R", nil, nil),
        ("ħ", "X\\", nil, nil), ("ʕ", "?\\", nil, nil), ("ɦ", "h\\", nil, nil),
        ("ɬ", "K", nil, nil), ("ɮ", "K\\", nil, nil), ("ts", "ts", nil, nil),
        ("dz", "dz", nil, nil), ("ɕ", "s\\", nil, nil), ("ʑ", "z\\", nil, nil),
        ("tɕ", "ts\\", nil, nil), ("dʑ", "dz\\", nil, nil),
        ("tʂ", "ts`", nil, nil), ("dʐ", "dz`", nil, nil),
        ("pf", "pf", nil, nil), ("ʋ", "P", nil, nil), ("ɻ", "r\\`", nil, nil),
        ("ɥ", "H", nil, nil), ("ɰ", "M\\", nil, nil), ("ɫ", "5", nil, nil),
        ("ɭ", "l`", nil, nil), ("ʎ", "L", nil, nil), ("ɾ", "4", nil, nil),
        ("ɽ", "r`", nil, nil), ("r", "r", nil, nil), ("ʀ", "R\\", nil, nil),
        ("ʙ", "B\\", nil, nil), ("a", "a", nil, nil), ("e", "e", nil, nil),
        ("o", "o", nil, nil), ("y", "y", nil, nil), ("ø", "2", nil, nil),
        ("œ", "9", nil, nil), ("ɐ", "6", nil, nil), ("ɒ", "Q", nil, nil),
        ("ə", "@", nil, nil), ("ɤ", "7", nil, nil), ("ɨ", "1", nil, nil),
        ("ɯ", "M", nil, nil), ("ɚ", "@`", nil, nil),
    ]

    /// The canonical IPA-number ID for each AU raw index `0...98`:
    /// positive IPA numbers plus the negative diphthong (`-1...-5`),
    /// rhotic (`-6`) and affricate (`-101...-109`) classes.
    private static let ids: [Int32] = [
        305, 325, 314, 306, -2, -1, 303, -6, -4, 319, 301, -5, -3, 321, 308,
        102, -103, 104, 131, 128, 110, 146, -104, 109, 155, 114, 116, 119, 101,
        151, 132, 134, 103, 130, 129, 170, 153, 133, 135,
        105, 106, 107, 108, 111, 112, 113, 115, 117, 118, 120, 126, 127, 136,
        137, 138, 139, 140, 141, 142, 143, 144, 145, 147, 148, 149, -101, -102,
        182, 183, -105, -106, -107, -108, -109, 150, 152, 171, 154, 209, 156,
        157, 124, 125, 122, 123, 121,
        304, 302, 307, 309, 310, 311, 324, 313, 322, 315, 317, 316, 327,
    ]

    // MARK: rows and fields

    /// 99 rows, contiguous raw indices, every field exactly as the
    /// canonical catalog spells it.
    func testCatalogHolds99RowsInCanonicalOrder() throws {
        XCTAssertEqual(Pronunciation.allCases.count, Self.catalog.count)
        XCTAssertEqual(Self.catalog.count, 99)
        for (index, entry) in Self.catalog.enumerated() {
            let phoneme = try XCTUnwrap(Pronunciation(rawValue: UInt8(index)))
            XCTAssertEqual(phoneme.rawValue, UInt8(index), "raw index \(index)")
            XCTAssertEqual(phoneme.ipa, entry.ipa, "IPA at index \(index)")
            XCTAssertEqual(phoneme.xSampa, entry.xSampa, "X-SAMPA at index \(index)")
            XCTAssertEqual(phoneme.arpabet, entry.arpabet, "ARPAbet at index \(index)")
            XCTAssertEqual(phoneme.arpabetValue, entry.arpabetValue,
                           "one-letter ARPAbet byte at index \(index)")
        }
    }

    /// Rows 0...38 keep the historical 39-entry catalog's indices and
    /// base ARPAbet labels — the integration guarantee for existing
    /// callers (the AU parameter address and saved-state indices).
    func testFirst39RowsKeepTheHistoricalARPAbetIndices() {
        XCTAssertEqual(Pronunciation.aa.rawValue, 0)
        XCTAssertEqual(Pronunciation.iy.rawValue, 10)
        XCTAssertEqual(Pronunciation.zh.rawValue, 38)
        XCTAssertEqual(Pronunciation.aa.arpabet, "AA")
        XCTAssertEqual(Pronunciation.zh.arpabet, "ZH")
        XCTAssertEqual(Pronunciation.allCases.first, .aa)
        XCTAssertEqual(Pronunciation.allCases.last, .rhoticSchwa)
        // The IPA-only rows start right after the historical block.
        XCTAssertNil(Pronunciation.retroflexT.arpabet)
        XCTAssertNil(Pronunciation(rawValue: 39)?.arpabet)
    }

    // MARK: canonical IPA-number IDs

    /// All 99 AU raw indices map explicitly and losslessly to their
    /// canonical IDs, and `init?(id:)` resolves every one in reverse.
    func testCanonicalIDsMatchTableForAll99RowsAndReverse() throws {
        XCTAssertEqual(Self.ids.count, 99)
        XCTAssertEqual(Pronunciation.allCases.count, Self.ids.count)
        for (index, expectedID) in Self.ids.enumerated() {
            let phoneme = try XCTUnwrap(Pronunciation(rawValue: UInt8(index)))
            XCTAssertEqual(phoneme.rawValue, UInt8(index))
            XCTAssertEqual(phoneme.id, expectedID,
                           "canonical ID at AU index \(index) \(phoneme.ipa)")
            let reversed = try XCTUnwrap(Pronunciation(id: expectedID),
                                         "reverse lookup of ID \(expectedID) \(phoneme.ipa)")
            XCTAssertEqual(reversed, phoneme)
            XCTAssertEqual(reversed.rawValue, UInt8(index))
            XCTAssertEqual(Pronunciation(id: phoneme.id), phoneme)
        }
    }

    /// IDs are unique, nonzero, cover `-109...327`, and every negative
    /// ID belongs to exactly the declared diphthong, rhotic or affricate
    /// class.
    func testCanonicalIDsAreUniqueNonzeroAndClassifyNegatives() {
        let ids = Pronunciation.allCases.map(\.id)
        XCTAssertEqual(ids.count, 99)
        XCTAssertEqual(Set(ids).count, 99, "99 distinct canonical IDs")
        XCTAssertTrue(ids.allSatisfy { $0 != 0 }, "no row uses canonical ID 0")
        XCTAssertEqual(ids.min(), -109)
        XCTAssertEqual(ids.max(), 327)
        XCTAssertTrue(ids.allSatisfy { (-109...327).contains($0) })
        XCTAssertEqual(ids.filter { $0 > 0 }.count, 84,
                       "the other 84 rows carry positive IPA numbers")

        // Diphthongs -1...-5 and rhotic ɝ = -6.
        XCTAssertEqual(Pronunciation.ay.id, -1)
        XCTAssertEqual(Pronunciation.aw.id, -2)
        XCTAssertEqual(Pronunciation.oy.id, -3)
        XCTAssertEqual(Pronunciation.ey.id, -4)
        XCTAssertEqual(Pronunciation.ow.id, -5)
        XCTAssertEqual(Pronunciation.er.id, -6)
        XCTAssertEqual(Pronunciation.er.ipa, "ɝ")
        // Affricates -101...-109.
        XCTAssertEqual(Pronunciation.affricateTs.id, -101)
        XCTAssertEqual(Pronunciation.affricateDz.id, -102)
        XCTAssertEqual(Pronunciation.ch.id, -103)
        XCTAssertEqual(Pronunciation.jh.id, -104)
        XCTAssertEqual(Pronunciation.affricateAlveolopalatal.id, -105)
        XCTAssertEqual(Pronunciation.affricateAlveolopalatalVoiced.id, -106)
        XCTAssertEqual(Pronunciation.affricateRetroflex.id, -107)
        XCTAssertEqual(Pronunciation.affricateRetroflexVoiced.id, -108)
        XCTAssertEqual(Pronunciation.affricateLabiodental.id, -109)

        let expectedNegative = Set((-5...(-1)).map { Int32($0) }
            + [Int32(-6)] + (-109...(-101)).map { Int32($0) })
        let negative = ids.filter { $0 < 0 }
        XCTAssertEqual(Set(negative), expectedNegative)
        XCTAssertEqual(negative.count, 15, "5 diphthongs + 1 rhotic + 9 affricates")
        for id in expectedNegative {
            let phoneme = Pronunciation(id: id)
            XCTAssertNotNil(phoneme, "negative ID \(id) must resolve")
            XCTAssertEqual(phoneme?.id, id)
        }
    }

    /// Unknown canonical IDs never resolve: zero, unused in-range IDs
    /// and out-of-range values all yield `nil`.
    func testUnknownCanonicalIDsResolveToNil() {
        let known = Set(Pronunciation.allCases.map(\.id))
        let unknown: [Int32] = [0, 1, 50, 100, 200, 300, 326, 328, -7, -10, -100, -110,
                                Int32.min, Int32.max]
        for id in unknown {
            XCTAssertFalse(known.contains(id), "test value \(id) must not be a table ID")
            XCTAssertNil(Pronunciation(id: id), "unknown canonical ID \(id) must not resolve")
        }
        for id in Int32(-109)...Int32(327) where !known.contains(id) {
            XCTAssertNil(Pronunciation(id: id), "unused in-range ID \(id) must not resolve")
        }
        XCTAssertNil(Pronunciation(id: -110))
        XCTAssertNil(Pronunciation(id: 328))
    }

    // MARK: uniqueness

    func testIPAsAreUniqueAndNonEmpty() {
        let ipas = Pronunciation.allCases.map(\.ipa)
        XCTAssertEqual(Set(ipas).count, ipas.count, "99 distinct IPA strings")
        XCTAssertTrue(ipas.allSatisfy { !$0.isEmpty })
    }

    func testXSampasAreUniqueAndNonEmpty() {
        let xSampas = Pronunciation.allCases.map(\.xSampa)
        XCTAssertEqual(Set(xSampas).count, xSampas.count, "99 distinct X-SAMPA strings")
        XCTAssertTrue(xSampas.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(xSampas.allSatisfy { $0.allSatisfy(\.isASCII) })
    }

    func testArpabetLabelsAreUniqueAndOnTheFirst39RowsOnly() {
        let labels = Pronunciation.allCases.map(\.arpabet)
        XCTAssertEqual(labels[0..<39].compactMap { $0 }.count, 39)
        XCTAssertEqual(Set(labels[0..<39].compactMap { $0 }).count, 39)
        XCTAssertTrue(labels[39...].allSatisfy { $0 == nil },
                      "the 60 IPA-only rows carry no base ARPAbet label")
    }

    /// The original one-letter ARPAbet bytes: exactly 39, unique,
    /// 7-bit, on the first 39 rows only.
    func testOneLetterArpabetValuesAreUniqueSevenBit() {
        let bytes = Pronunciation.allCases.map(\.arpabetValue)
        let first39 = bytes[0..<39].compactMap { $0 }
        XCTAssertEqual(first39.count, 39)
        XCTAssertEqual(Set(first39).count, 39, "39 distinct one-letter bytes")
        XCTAssertTrue(first39.allSatisfy { $0 <= 0x7F }, "bytes must fit a MIDI data byte")
        XCTAssertTrue(bytes[39...].allSatisfy { $0 == nil },
                      "the ARPAbet dictionary has no value for IPA-only rows")
    }

    // MARK: dictionary-local values

    /// The IPA dictionary's value is the raw catalog index shifted one
    /// octet upward (`ipaValue` = `rawValue + 1`, not the canonical
    /// `id`): all 99 rows, always 7-bit, with `0` left over unused.
    func testIPADictionaryValuesAreTheShiftedRawCatalogIndices() {
        for phoneme in Pronunciation.allCases {
            XCTAssertEqual(phoneme.ipaValue, phoneme.rawValue &+ 1)
            XCTAssertGreaterThanOrEqual(phoneme.ipaValue, 1, "0 is unused, never a row")
            XCTAssertLessThanOrEqual(phoneme.ipaValue, 0x7F)
            XCTAssertNotEqual(Int32(phoneme.ipaValue), phoneme.id,
                              "wire value and canonical ID stay distinct")
        }
        XCTAssertEqual(Pronunciation.aa.ipaValue, 1)
        XCTAssertEqual(Pronunciation.iy.ipaValue, 11)
        XCTAssertEqual(Pronunciation.rhoticSchwa.ipaValue, 99)
    }

    /// The canonical IDs did not change the NRPN wire contract: IPA
    /// dictionary is 127 with CC38 = `ipaValue` (the raw index shifted
    /// one octet upward, `1...99`; `0` is unused), ARPABET remains 76
    /// with CC38 = `arpabetValue` (original one-letter byte). Both stay
    /// separate from `id`.
    func testCanonicalIDsDoNotChangeNRPNWireValues() throws {
        XCTAssertEqual(PronunciationDictionary.ipa.rawValue, 127)
        XCTAssertEqual(PronunciationDictionary.arpabet.rawValue, 76)
        XCTAssertEqual(PronunciationDictionary.allCases.count, 2)
        for (index, phoneme) in Pronunciation.allCases.enumerated() {
            XCTAssertEqual(phoneme.ipaValue, UInt8(index) &+ 1, "IPA wire value \(phoneme.ipa)")
            XCTAssertEqual(PronunciationDictionary.ipa.value(for: phoneme), UInt8(index) &+ 1)
            XCTAssertEqual(PronunciationDictionary.ipa.phoneme(for: UInt8(index) &+ 1), phoneme)
        }
        for phoneme in Pronunciation.allCases[0..<39] {
            let arpabetValue = try XCTUnwrap(phoneme.arpabetValue)
            XCTAssertEqual(PronunciationDictionary.arpabet.value(for: phoneme), arpabetValue)
            XCTAssertEqual(PronunciationDictionary.arpabet.phoneme(for: arpabetValue), phoneme)
        }
        for phoneme in Pronunciation.allCases[39...] {
            XCTAssertNil(PronunciationDictionary.arpabet.value(for: phoneme))
        }

        // A row whose canonical ID matches neither wire value: ch/tʃ.
        XCTAssertEqual(Pronunciation.ch.id, -103)
        XCTAssertEqual(Pronunciation.ch.ipaValue, 17)
        XCTAssertEqual(Pronunciation.ch.arpabetValue, UInt8(ascii: "C"))
        let ipa = PronunciationNRPN.messages(for: .ch, channel: 0)
        XCTAssertEqual(ipa[2].controller, 6)
        XCTAssertEqual(ipa[2].value, 127)
        XCTAssertEqual(ipa[3].controller, 38)
        XCTAssertEqual(ipa[3].value, 17, "CC38 stays the shifted raw catalog index")
        let arpabet = PronunciationNRPN.messages(for: .ch, dictionary: .arpabet, channel: 0)
        XCTAssertEqual(arpabet[2].controller, 6)
        XCTAssertEqual(arpabet[2].value, 76)
        XCTAssertEqual(arpabet[3].controller, 38)
        XCTAssertEqual(arpabet[3].value, UInt8(ascii: "C"))

        // Rows spanning the ID classes keep their shifted wire values.
        XCTAssertEqual(Pronunciation.aa.id, 305)
        XCTAssertEqual(Pronunciation.aa.ipaValue, 1)
        XCTAssertEqual(Pronunciation.iy.id, 301)
        XCTAssertEqual(Pronunciation.iy.ipaValue, 11)
        XCTAssertEqual(Pronunciation.aw.id, -2)
        XCTAssertEqual(Pronunciation.aw.ipaValue, 5)
        XCTAssertEqual(Pronunciation.er.id, -6)
        XCTAssertEqual(Pronunciation.er.ipaValue, 8)
        XCTAssertEqual(Pronunciation.er.arpabetValue, UInt8(ascii: "R"))
    }

    /// The dictionary IDs are the wire constants: 127 IPA, 76 ARPABET —
    /// and nothing else exists.
    func testDictionaryRawValues() {
        XCTAssertEqual(PronunciationDictionary.ipa.rawValue, 127)
        XCTAssertEqual(PronunciationDictionary.arpabet.rawValue, 76)
        XCTAssertEqual(PronunciationDictionary.allCases.count, 2)
        XCTAssertEqual(Set(PronunciationDictionary.allCases.map(\.rawValue)), [127, 76])
    }

    /// Both dictionaries map their values in both directions: all 99
    /// rows through the IPA dictionary, the first 39 through the
    /// ARPABET dictionary, and nothing beyond.
    func testDictionariesRoundTripEveryValue() throws {
        for phoneme in Pronunciation.allCases {
            let ipaValue = try XCTUnwrap(PronunciationDictionary.ipa.value(for: phoneme))
            XCTAssertEqual(ipaValue, phoneme.ipaValue)
            XCTAssertEqual(PronunciationDictionary.ipa.phoneme(for: ipaValue), phoneme)
        }
        for phoneme in Pronunciation.allCases[0..<39] {
            let arpabetValue = try XCTUnwrap(PronunciationDictionary.arpabet.value(for: phoneme))
            XCTAssertEqual(arpabetValue, phoneme.arpabetValue)
            XCTAssertEqual(PronunciationDictionary.arpabet.phoneme(for: arpabetValue), phoneme)
        }
        // The ARPAbet dictionary cannot encode the IPA-only rows.
        for phoneme in Pronunciation.allCases[39...] {
            XCTAssertNil(PronunciationDictionary.arpabet.value(for: phoneme),
                         "\(phoneme.ipa) has no ARPAbet value")
        }
        // Unknown values in a known dictionary select nothing. The IPA
        // dictionary's unused 0 and the values beyond the shifted row
        // range (100...127) are all unknown; every 1...99 is a valid
        // shifted row value.
        for unknown: UInt8 in [0, 100, 105, 127] {
            XCTAssertNil(PronunciationDictionary.ipa.phoneme(for: unknown),
                         "IPA value \(unknown) selects nothing")
        }
        for unknown in [UInt8(ascii: "0"), UInt8(ascii: "Q"), 0, 127, 10] {
            XCTAssertNil(PronunciationDictionary.arpabet.phoneme(for: unknown),
                         "ARPAbet value \(unknown) selects nothing")
        }
    }

    /// The IPA dictionary's zero payload is unused: value 0 resolves to
    /// nothing on replay — never row 0 (AA) — while the dictionary
    /// otherwise round-trips shifted row values.
    func testIPADictionaryZeroIsUnusedAndSelectsNothing() {
        XCTAssertNil(PronunciationDictionary.ipa.phoneme(for: 0),
                     "CC38 = 0 under the IPA dictionary is unused, never AA")
        XCTAssertNil(PronunciationDictionary.ipa.phoneme(for: 0x80),
                     "even a masked 0 stays unused")
        XCTAssertEqual(PronunciationDictionary.ipa.phoneme(for: 1), .aa,
                       "the shifted values start at AA = 1")
        XCTAssertEqual(PronunciationDictionary.ipa.phoneme(for: 99), .rhoticSchwa,
                       "and end at row 98 = 99")
    }

    /// The two dictionaries' value spaces stay isolated: an ARPAbet
    /// one-letter byte is not an IPA index, and an IPA index is not a
    /// one-letter byte.
    func testDictionaryValueSpacesAreIsolated() {
        // 105 is IY's one-letter ARPAbet byte, and beyond the shifted
        // IPA row values (1...99).
        XCTAssertNil(PronunciationDictionary.ipa.phoneme(for: 105))
        // 10 is IY's shifted IPA value minus one — as a raw one-letter
        // byte 10 is no ARPAbet symbol.
        XCTAssertNil(PronunciationDictionary.arpabet.phoneme(for: 10))
        // The lower overlap stays distinct per dictionary: byte 97 ('a')
        // is AA's one-letter, IPA value 97 is row 96 (ɨ) in the IPA
        // dictionary.
        XCTAssertEqual(PronunciationDictionary.arpabet.phoneme(for: 97), .aa)
        XCTAssertEqual(PronunciationDictionary.ipa.phoneme(for: 97), .barredI)
        XCTAssertNotEqual(Pronunciation.aa, .barredI)
    }

    // MARK: lossless initializers

    /// Every row resolves by canonical IPA, by base ARPAbet label and
    /// by one-letter ARPAbet byte (the first 39).
    func testInitializersAreLosslessForEveryRow() throws {
        for (index, entry) in Self.catalog.enumerated() {
            let expected = try XCTUnwrap(Pronunciation(rawValue: UInt8(index)))
            let byIPA = try XCTUnwrap(Pronunciation(ipa: entry.ipa), "IPA \(entry.ipa)")
            XCTAssertEqual(byIPA, expected)
            if let arpabet = entry.arpabet {
                let byArpabet = try XCTUnwrap(Pronunciation(arpabet: arpabet), "ARPAbet \(arpabet)")
                XCTAssertEqual(byArpabet, expected)
            } else {
                XCTAssertNil(Pronunciation(arpabet: entry.ipa),
                             "an IPA string is never an ARPAbet lookup key")
            }
            if let arpabetValue = entry.arpabetValue {
                let byValue = try XCTUnwrap(Pronunciation(arpabetValue: arpabetValue),
                                            "one-letter byte \(arpabetValue)")
                XCTAssertEqual(byValue, expected)
            }
        }
    }

    /// The IPA lookup is exact: reordered symbols, X-SAMPA, ARPAbet,
    /// whitespace and empty strings never resolve.
    func testIPALookupIsExact() {
        XCTAssertNil(Pronunciation(ipa: ""))
        XCTAssertNil(Pronunciation(ipa: "ʃt")) // reordered, not a row
        XCTAssertNil(Pronunciation(ipa: "tS")) // X-SAMPA, not IPA
        XCTAssertNil(Pronunciation(ipa: "A")) // X-SAMPA of row 0
        XCTAssertNil(Pronunciation(ipa: "3`")) // X-SAMPA of row 7
        XCTAssertNil(Pronunciation(ipa: "AA")) // ARPAbet label
        XCTAssertNil(Pronunciation(ipa: "ɑ "))
        XCTAssertNil(Pronunciation(ipa: "aɪ̯")) // combining breve is not the row's spelling
        // The exact rows do resolve, including multi-scalar and
        // combining-free extensions.
        XCTAssertEqual(Pronunciation(ipa: "tʃ"), .ch)
        XCTAssertEqual(Pronunciation(ipa: "ɝ"), .er)
        XCTAssertEqual(Pronunciation(ipa: "ɻ"), .retroflexApproximant)
        XCTAssertEqual(Pronunciation(ipa: "ɚ"), .rhoticSchwa)
    }

    /// The ARPAbet lookup is case-sensitive and rejects stress aliases:
    /// "AH0"/"ER0" are not separate base labels, and their IPA outputs
    /// (ə, ɚ) are their own rows 94/98 — reachable by IPA alone, never
    /// confused with AH (ʌ, row 2) or ER (ɝ, row 7).
    func testArpabetLookupIsCaseSensitiveAndRejectsStressAliases() {
        XCTAssertEqual(Pronunciation(arpabet: "AA"), .aa)
        XCTAssertEqual(Pronunciation(arpabet: "SH"), .sh)
        XCTAssertEqual(Pronunciation(arpabet: "ZH"), .zh)
        XCTAssertNil(Pronunciation(arpabet: "aa"))
        XCTAssertNil(Pronunciation(arpabet: "sh"))
        XCTAssertNil(Pronunciation(arpabet: "Aa"))
        XCTAssertNil(Pronunciation(arpabet: "ZZ"))
        XCTAssertNil(Pronunciation(arpabet: ""))
        // Stress aliases are not separate base labels.
        XCTAssertNil(Pronunciation(arpabet: "AH0"))
        XCTAssertNil(Pronunciation(arpabet: "ER0"))
        // Their IPA outputs are their own rows, distinct from AH/ER.
        XCTAssertEqual(Pronunciation(ipa: "ə"), .schwa)
        XCTAssertEqual(Pronunciation.schwa.rawValue, 94)
        XCTAssertNotEqual(Pronunciation.schwa, Pronunciation.ah)
        XCTAssertEqual(Pronunciation(ipa: "ɚ"), .rhoticSchwa)
        XCTAssertEqual(Pronunciation.rhoticSchwa.rawValue, 98)
        XCTAssertNotEqual(Pronunciation.rhoticSchwa, Pronunciation.er)
    }

    /// The one-letter lookup is the original case-sensitive ARPAbet
    /// spelling: letter pairs that differ only by case select different
    /// phonemes.
    func testOneLetterLookupIsCaseSensitive() {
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
            XCTAssertEqual(Pronunciation(arpabetValue: pair.byte), pair.expected,
                           "byte \(pair.byte) must map case-sensitively")
        }
        // Bytes no one-letter symbol uses are rejected.
        for byte: UInt8 in [0, 9, 32, 33, 47, 63, 94, 126, 127, 128, 200, 255] {
            XCTAssertNil(Pronunciation(arpabetValue: byte), "byte \(byte) must be rejected")
        }
    }

    // MARK: AU value labels

    /// Every AU pronunciation label is canonical IPA followed by ASCII
    /// X-SAMPA in parentheses.
    func testValueLabelsAreIPAWithXSampaInParentheses() {
        let labels = Pronunciation.allCases.map(\.valueLabel)
        XCTAssertEqual(labels.count, 99)
        XCTAssertEqual(labels.first, "ɑ (A)")
        XCTAssertEqual(labels[7], "ɝ (3`)")
        XCTAssertEqual(labels[16], "tʃ (tS)")
        XCTAssertEqual(labels[29], "ɹ (r\\)")
        XCTAssertEqual(labels[75], "ɻ (r\\`)")
        XCTAssertEqual(labels[94], "ə (@)")
        XCTAssertEqual(labels.last, "ɚ (@`)")
        for (phoneme, label) in zip(Pronunciation.allCases, labels) {
            XCTAssertEqual(label, "\(phoneme.ipa) (\(phoneme.xSampa))")
        }
    }

    // MARK: automation quantization (the canonical conversion)

    /// Every exact integer 0...98 is its own quantized value and
    /// resolves to its own catalog row: the canonical conversion never
    /// moves a host's exact integer automation node.
    func testQuantizationLeavesExactIntegersUnchanged() {
        for (index, phoneme) in Pronunciation.allCases.enumerated() {
            let exact = Float(index)
            XCTAssertEqual(Pronunciation.quantizedAutomationValue(exact), exact,
                           "row \(index)")
            XCTAssertEqual(Pronunciation(automationValue: exact), phoneme,
                           "row \(index) (\(phoneme.ipa))")
        }
    }

    /// Halves round away from zero (the range is nonnegative, so half
    /// rounds up), values strictly below the half keep the lower row,
    /// and the quantized value is always an integral Float in 0...98.
    func testQuantizationRoundsHalvesAwayFromZero() {
        // The /p/ row (28) and its neighborhood: the Logic repro maps a
        // dragged or sliced automation value that lands anywhere in
        // [27.5, 28.5) to /p/.
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(27.5), 28)
        XCTAssertEqual(Pronunciation(automationValue: 27.5), .p)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(28.5), 29)
        XCTAssertEqual(Pronunciation(automationValue: 28.5), Pronunciation.allCases[29])
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(27.4), 27)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(28.4), 28)
        // Range ends: 0.5 rounds up into the catalog, 97.5 rounds to 98,
        // and values beyond it clamp before rounding.
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(0.5), 1)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(97.5), 98)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(98.5), 98)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(-0.5), 0)
        for value: Float in [0.1, 0.5, 27.5, 54.5, 98, 500] {
            let quantized = Pronunciation.quantizedAutomationValue(value)
            XCTAssertNotNil(quantized)
            XCTAssertEqual(quantized!, quantized!.rounded(), "integral result for \(value)")
            XCTAssertGreaterThanOrEqual(quantized!, 0)
            XCTAssertLessThanOrEqual(quantized!, 98)
        }
    }

    /// The values immediately around an index select that index: the
    /// Float predecessors and successors of 28 (the /p/ row) all map to
    /// /p/, as do the greatest finite magnitudes (clamped) — and
    /// non-finite values are refused, never converted.
    func testQuantizationNeighborsAndHugeFiniteAndNonFinite() {
        let p = Float(28)
        XCTAssertEqual(Pronunciation(automationValue: p.nextDown), .p,
                       "the Float just below 28 still selects /p/")
        XCTAssertEqual(Pronunciation(automationValue: p.nextUp), .p,
                       "the Float just above 28 still selects /p/")
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(p.nextDown), 28)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(p.nextUp), 28)
        // Huge finite values clamp into the range before any integer
        // conversion (no traps).
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(1e30), 98)
        XCTAssertEqual(Pronunciation(automationValue: 1e30), Pronunciation.allCases[98])
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(-1e30), 0)
        XCTAssertEqual(Pronunciation(automationValue: -1e30), .aa)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(.greatestFiniteMagnitude), 98)
        XCTAssertEqual(Pronunciation.quantizedAutomationValue(-.greatestFiniteMagnitude), 0)
        // Non-finite values are refused on both forms.
        XCTAssertNil(Pronunciation.quantizedAutomationValue(.nan))
        XCTAssertNil(Pronunciation.quantizedAutomationValue(.infinity))
        XCTAssertNil(Pronunciation.quantizedAutomationValue(-.infinity))
        XCTAssertNil(Pronunciation(automationValue: .nan))
        XCTAssertNil(Pronunciation(automationValue: .infinity))
        XCTAssertNil(Pronunciation(automationValue: -.infinity))
    }
}
