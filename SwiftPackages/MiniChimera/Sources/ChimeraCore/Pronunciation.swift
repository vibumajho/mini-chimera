/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

/// One phoneme of the Chimera Vocal engine's 99-row catalog, mirrored in
/// Swift.
///
/// The catalog keeps four distinct values per row, never interchangeable:
///
/// - `rawValue` is the AU's contiguous indexed selector `0...98`, shared
///   one-to-one with the C engine's phoneme table row order
///   (`engine/src/ch_phoneme.c`, exposed through the `chimera_phoneme_*`
///   catalog API) and kept unchanged for host compatibility (AU parameter
///   value, saved state, bridge mirror words). It is an index, not the
///   canonical identity.
/// - `id` is the canonical IPA-number identity (`Int32`): positive IPA
///   numbers for the numbered rows, plus the explicit negative classes
///   `-1...-5` (diphthongs), `-6` (ɝ) and `-101...-109` (affricates).
///   `init?(id:)` resolves it through a direct-mapped table covering
///   `-109...327` with no hashing or allocation.
/// - `ipaValue` and `arpabetValue` are the NRPN wire values (CC38) for
///   the dictionary selected by CC6: 127 (IPA) carries the raw index
///   shifted one octet upward (`rawValue + 1`, so `1...99` — CC38 = 0
///   is unused and is not a phoneme), and 76 (ARPABET) carries the
///   original case-sensitive one-letter ASCII byte for the first 39
///   rows (unchanged).
///
/// Rows `0...38` are the 39 base ARPAbet phonemes (in the engine's
/// historical `CH_ARPA` order, unchanged from the 39-entry catalog);
/// rows `39...98` are IPA-only extensions.
///
/// Every row carries its canonical IPA (`ipa`), ASCII X-SAMPA
/// (`xSampa` — backslash and backtick characters are literal X-SAMPA),
/// and the optional base ARPAbet label (`arpabet`, `nil` for the
/// IPA-only rows). The one-time table builder validates every invariant
/// (row count, uniqueness of all three symbol sets, 39 unique 7-bit
/// one-letter bytes, unique nonzero canonical IDs with exactly the
/// declared negative classes), and the lookups are direct-mapped tables
/// with no per-call allocation.
///
/// The engine cross-checks every row against its own table at render
/// allocation (`ChimeraRenderEngine.allocateRenderResources`) — symbols,
/// wire values, and the raw-index ↔ canonical-ID mapping in both
/// directions — so the two catalogs can never drift apart.
public enum Pronunciation: UInt8, CaseIterable, Sendable {
    // MARK: cases (declaration order == raw catalog index 0...98)

    // rows 0...38: the base ARPAbet phonemes, in the engine's CH_ARPA
    // order (the historical 39-entry catalog, indices unchanged).
    case aa, ae, ah, ao, aw, ay, eh, er, ey, ih, iy, ow, oy, uh, uw
    case b, ch, d, dh, f, g, hh, jh, k, l, m, n, ng, p, r, s, sh, t, th, v, w, y, z, zh

    // rows 39...98: the IPA-only extensions.
    case retroflexT, retroflexD, palatalStop, palatalStopVoiced, uvularStop, uvularStopVoiced,
         glottalStop, labiodentalM, retroflexN, palatalN, uvularN,
         voicelessBilabialF, voicedBilabialF, retroflexFricative, retroflexFricativeVoiced,
         palatalFricative, palatalFricativeVoiced, velarFricative, velarFricativeVoiced,
         uvularFricative, uvularFricativeVoiced, pharyngealFricative, pharyngealFricativeVoiced,
         breathyGlottal, lateralFricative, lateralFricativeVoiced,
         affricateTs, affricateDz, alveolopalatalFricative, alveolopalatalFricativeVoiced,
         affricateAlveolopalatal, affricateAlveolopalatalVoiced,
         affricateRetroflex, affricateRetroflexVoiced, affricateLabiodental,
         labiodentalApproximant, retroflexApproximant, labiopalatalApproximant,
         labiovelarApproximant, velarizedL, retroflexL, palatalL,
         alveolarTap, retroflexTap, alveolarTrill, uvularTrill, bilabialTrill,
         openA, midE, midO, frontY, frontOe, openOe, turnedA, openO,
         schwa, ramsHorn, barredI, barredU, rhoticSchwa

    // MARK: the canonical catalog data

    /// The catalog's fixed tables, built and validated once.
    private struct Catalog: Sendable {
        /// Canonical IPA per raw index: the symbol the engine's resolver
        /// accepts and the value the UI exchange carries.
        let ipa: [String]
        /// ASCII X-SAMPA per raw index; backslash and backtick are
        /// literal X-SAMPA characters. The custom shared UI displays
        /// these (no IPA font); the AU's native labels pair them with
        /// the IPA (see `valueLabel`).
        let xSampa: [String]
        /// Base ARPAbet label per raw index: rows `0...38` carry the 39
        /// case-sensitive uppercase labels, rows `39...98` are `nil`.
        /// Stress digits ("AH0", "ER0") are never part of a base label —
        /// the engine accepts them as stress aliases of the base symbol,
        /// and their IPA outputs (ə, ɚ) are their own catalog rows
        /// (94, 98), not aliases of AH (2) or ER (7).
        let arpabet: [String?]
        /// Original case-sensitive one-letter ARPAbet byte per raw
        /// index (the value the ARPAbet dictionary carries in CC38):
        /// the historical 39 distinct 7-bit ASCII bytes on rows
        /// `0...38`, `nil` on the IPA-only rows. All 39 bytes are
        /// unique.
        let arpabetValue: [UInt8?]
        /// Canonical IPA-number identity per raw index: positive IPA
        /// numbers plus the negative diphthong (`-1...-5`), rhotic
        /// (`-6`) and affricate (`-101...-109`) classes.
        let id: [Int32]
        /// Canonical ID → phoneme, direct-mapped over the full
        /// `-109...327` range; `nil` where no row uses an ID.
        /// Allocation-free and hash-free.
        let byID: [Pronunciation?]
        /// One-letter byte → phoneme, indexed by 7-bit value; `nil`
        /// where no symbol maps. Allocation-free.
        let byArpabetValue: [Pronunciation?]
        /// Canonical IPA → phoneme, for the main-thread UI paths.
        let byIPA: [String: Pronunciation]
        /// Base ARPAbet label → phoneme, consulted off the realtime
        /// thread.
        let byArpabet: [String: Pronunciation]
    }

    /// The canonical ID range covered by the direct-mapped lookup.
    private static let idMinimum: Int32 = -109
    private static let idMaximum: Int32 = 327

    /// The one catalog, validated at build: parallel tables of exactly
    /// `allCases.count` rows, unique IPA/X-SAMPA/ARPAbet symbols,
    /// exactly the 39 unique 7-bit original one-letter ARPAbet bytes on
    /// the first 39 rows, and 99 unique nonzero canonical IDs with
    /// exactly the declared negative classes. A violated contract traps
    /// here, on first use, off the realtime thread (the engine prewarms
    /// the tables at render allocation).
    private static let catalog: Catalog = {
        let ipa: [String] = [
            "ɑ", "æ", "ʌ", "ɔ", "aʊ", "aɪ", "ɛ", "ɝ", "eɪ", "ɪ", "i", "oʊ", "ɔɪ", "ʊ", "u",
            "b", "tʃ", "d", "ð", "f", "g", "h", "dʒ", "k", "l", "m", "n", "ŋ", "p", "ɹ",
            "s", "ʃ", "t", "θ", "v", "w", "j", "z", "ʒ",
            "ʈ", "ɖ", "c", "ɟ", "q", "ɢ", "ʔ", "ɱ", "ɳ", "ɲ", "ɴ", "ɸ", "β", "ʂ", "ʐ", "ç",
            "ʝ", "x", "ɣ", "χ", "ʁ", "ħ", "ʕ", "ɦ", "ɬ", "ɮ", "ts", "dz", "ɕ", "ʑ", "tɕ",
            "dʑ", "tʂ", "dʐ", "pf", "ʋ", "ɻ", "ɥ", "ɰ", "ɫ", "ɭ", "ʎ", "ɾ", "ɽ", "r",
            "ʀ", "ʙ", "a", "e", "o", "y", "ø", "œ", "ɐ", "ɒ", "ə", "ɤ", "ɨ", "ɯ", "ɚ",
        ]
        let xSampa: [String] = [
            "A", "{", "V", "O", "aU", "aI", "E", "3`", "eI", "I", "i", "oU", "OI", "U", "u",
            "b", "tS", "d", "D", "f", "g", "h", "dZ", "k", "l", "m", "n", "N", "p", "r\\",
            "s", "S", "t", "T", "v", "w", "j", "z", "Z",
            "t`", "d`", "c", "J\\", "q", "G\\", "?", "F", "n`", "J", "N\\", "p\\", "B",
            "s`", "z`", "C", "j\\", "x", "G", "X", "R", "X\\", "?\\", "h\\", "K", "K\\",
            "ts", "dz", "s\\", "z\\", "ts\\", "dz\\", "ts`", "dz`", "pf", "P", "r\\`", "H",
            "M\\", "5", "l`", "L", "4", "r`", "r", "R\\", "B\\", "a", "e", "o", "y", "2",
            "9", "6", "Q", "@", "7", "1", "M", "@`",
        ]
        let arpabet: [String?] = [
            "AA", "AE", "AH", "AO", "AW", "AY", "EH", "ER", "EY", "IH", "IY", "OW", "OY",
            "UH", "UW",
            "B", "CH", "D", "DH", "F", "G", "HH", "JH", "K", "L", "M", "N", "NG", "P", "R",
            "S", "SH", "T", "TH", "V", "W", "Y", "Z", "ZH",
            // rows 39...98 (60): no base ARPAbet spelling exists
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
        ]
        // The original case-sensitive one-letter ARPAbet bytes, per
        // catalog position (rows 0...38): 39 distinct 7-bit ASCII
        // values, exactly the historical one-letter ARPAbet spelling.
        let arpabetValue: [UInt8?] = [
            UInt8(ascii: "a"), UInt8(ascii: "@"), UInt8(ascii: "A"), UInt8(ascii: "c"),
            UInt8(ascii: "W"), UInt8(ascii: "Y"), UInt8(ascii: "E"), UInt8(ascii: "R"),
            UInt8(ascii: "e"), UInt8(ascii: "I"), UInt8(ascii: "i"), UInt8(ascii: "o"),
            UInt8(ascii: "O"), UInt8(ascii: "U"), UInt8(ascii: "u"),
            UInt8(ascii: "b"), UInt8(ascii: "C"), UInt8(ascii: "d"), UInt8(ascii: "D"),
            UInt8(ascii: "f"), UInt8(ascii: "g"), UInt8(ascii: "h"), UInt8(ascii: "J"),
            UInt8(ascii: "k"), UInt8(ascii: "l"), UInt8(ascii: "m"), UInt8(ascii: "n"),
            UInt8(ascii: "G"), UInt8(ascii: "p"), UInt8(ascii: "r"), UInt8(ascii: "s"),
            UInt8(ascii: "S"), UInt8(ascii: "t"), UInt8(ascii: "T"), UInt8(ascii: "v"),
            UInt8(ascii: "w"), UInt8(ascii: "y"), UInt8(ascii: "z"), UInt8(ascii: "Z"),
            // rows 39...98 (60): the ARPAbet dictionary has no value
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
        ]
        // The canonical IPA-number ID per raw AU index (0...98). Positive
        // IDs are IPA numbers; the explicit negative classes are the
        // diphthongs -1...-5, ɝ = -6 and the affricates -101...-109.
        let id: [Int32] = [
            // 0...14: ARPAbet vowels (diphthongs -1...-5; ɝ = -6)
            305, 325, 314, 306, -2, -1, 303, -6, -4, 319, 301, -5, -3, 321, 308,
            // 15...38: ARPAbet consonants (tʃ = -103, dʒ = -104)
            102, -103, 104, 131, 128, 110, 146, -104, 109, 155, 114, 116, 119, 101,
            151, 132, 134, 103, 130, 129, 170, 153, 133, 135,
            // 39...45 stops, 46...49 nasals, 50...64 fricatives
            105, 106, 107, 108, 111, 112, 113, 115, 117, 118, 120, 126, 127, 136,
            137, 138, 139, 140, 141, 142, 143, 144, 145, 147, 148, 149,
            // 65...73 affricates and alveolopalatal fricatives
            -101, -102, 182, 183, -105, -106, -107, -108, -109,
            // 74...77 approximants, 78...80 laterals, 81...85 taps/trills
            150, 152, 171, 154, 209, 156, 157, 124, 125, 122, 123, 121,
            // 86...98 simple vowels and ɚ
            304, 302, 307, 309, 310, 311, 324, 313, 322, 315, 317, 316, 327,
        ]

        let count = Pronunciation.allCases.count
        precondition(count == 99, "the phoneme catalog holds 99 rows")
        precondition(ipa.count == count && xSampa.count == count
                        && arpabet.count == count && arpabetValue.count == count
                        && id.count == count,
                    "catalog tables must be parallel and complete")
        precondition(Set(ipa).count == count, "IPA strings must be unique")
        precondition(Set(xSampa).count == count, "X-SAMPA strings must be unique")
        let arpabetLabels = arpabet.compactMap { $0 }
        precondition(arpabetLabels.count == 39 && Set(arpabetLabels).count == 39,
                    "exactly the 39 base ARPAbet labels, all unique")
        let oneLetterBytes = arpabetValue.compactMap { $0 }
        precondition(oneLetterBytes.count == 39 && Set(oneLetterBytes).count == 39,
                    "exactly the 39 original one-letter ARPAbet bytes, all unique")
        precondition(oneLetterBytes.allSatisfy { $0 <= 0x7F },
                    "one-letter ARPAbet bytes must be 7-bit")
        precondition(id.allSatisfy { $0 != 0 }, "canonical IDs must be nonzero")
        precondition(Set(id).count == count, "canonical IDs must be unique")
        precondition(id.allSatisfy { $0 >= idMinimum && $0 <= idMaximum },
                    "canonical IDs must fit the direct-mapped lookup range")
        let diphthongIDs = Set((-5 ... -1).map { Int32($0) })
        let rhoticID: Int32 = -6
        let affricateIDs = Set((-109 ... -101).map { Int32($0) })
        let negativeIDs = id.filter { $0 < 0 }
        precondition(negativeIDs.allSatisfy {
                        diphthongIDs.contains($0) || affricateIDs.contains($0) || $0 == rhoticID
                     },
                     "negative IDs must be a diphthong, the rhotic vowel or an affricate")
        precondition(diphthongIDs.allSatisfy { id.contains($0) },
                     "all five diphthong IDs -1...-5 must be present")
        precondition(id.contains(rhoticID), "the rhotic vowel ID -6 must be present")
        precondition(affricateIDs.allSatisfy { id.contains($0) },
                     "all nine affricate IDs -101...-109 must be present")

        var byIPA: [String: Pronunciation] = [:]
        var byArpabet: [String: Pronunciation] = [:]
        var byArpabetValue = [Pronunciation?](repeating: nil, count: 128)
        var byID = [Pronunciation?](repeating: nil, count: Int(idMaximum - idMinimum + 1))
        for (index, phoneme) in Pronunciation.allCases.enumerated() {
            byIPA[ipa[index]] = phoneme
            if let label = arpabet[index] { byArpabet[label] = phoneme }
            if let byte = arpabetValue[index] { byArpabetValue[Int(byte)] = phoneme }
            byID[Int(id[index] - idMinimum)] = phoneme
        }
        precondition(byIPA.count == count, "IPA lookup must be lossless")
        precondition(byArpabet.count == 39, "the ARPAbet lookup covers the 39 labels")
        precondition(byArpabetValue.compactMap { $0 }.count == 39,
                     "the one-letter lookup covers the 39 bytes")
        precondition(byID.compactMap { $0 }.count == count,
                     "the canonical ID lookup must be lossless")

        return Catalog(ipa: ipa, xSampa: xSampa, arpabet: arpabet, arpabetValue: arpabetValue,
                       id: id, byID: byID, byArpabetValue: byArpabetValue,
                       byIPA: byIPA, byArpabet: byArpabet)
    }()

    // MARK: fields

    /// The row's canonical IPA (the engine resolver's own spelling,
    /// e.g. "tʃ", "ɝ", "aʊ").
    public var ipa: String { Self.catalog.ipa[Int(rawValue)] }

    /// The row's ASCII X-SAMPA (e.g. "tS", "3`", "aU"); backslash and
    /// backtick are literal X-SAMPA characters.
    public var xSampa: String { Self.catalog.xSampa[Int(rawValue)] }

    /// The row's base ARPAbet label ("AA"..."ZH"), or `nil` for the
    /// IPA-only rows `39...98`. Case-sensitive on lookup.
    public var arpabet: String? { Self.catalog.arpabet[Int(rawValue)] }

    /// The row's canonical IPA-number identity (`Int32`), distinct from
    /// the AU index (`rawValue`) and both NRPN wire values (`ipaValue`,
    /// `arpabetValue`): a positive IPA number, or one of the negative
    /// diphthong (`-1...-5`), rhotic (`-6`) or affricate
    /// (`-101...-109`) classes.
    public var id: Int32 { Self.catalog.id[Int(rawValue)] }

    /// The row's value in the IPA dictionary: the raw catalog index
    /// shifted one octet upward (`rawValue + 1`, so `1...99`, always
    /// 7-bit — the wire protocol's CC38 payload when CC6 selects the IPA
    /// dictionary 127). CC38 = 0 under this dictionary is unused: no row
    /// names it, so it selects nothing on replay. This wire value is
    /// deliberately separate from the canonical `id`.
    public var ipaValue: UInt8 { rawValue &+ 1 }

    /// The row's value in the ARPAbet dictionary: the original
    /// case-sensitive one-letter ARPAbet byte (rows `0...38`), or `nil`
    /// for the IPA-only rows the ARPAbet dictionary cannot encode. This
    /// wire value is deliberately separate from the canonical `id`.
    public var arpabetValue: UInt8? { Self.catalog.arpabetValue[Int(rawValue)] }

    /// The AU's native pronunciation value label: canonical IPA followed
    /// by the ASCII X-SAMPA in parentheses, e.g. "ɑ (A)", "tʃ (tS)".
    /// Hosts render these with their own fonts, so the IPA travels as
    /// Unicode text.
    public var valueLabel: String { "\(ipa) (\(xSampa))" }

    // MARK: lossless initializers

    /// Lossless lookup by canonical IPA-number ID over the direct-mapped
    /// table covering `-109...327`. One bounds check and one array index:
    /// no hashing, no allocation — safe for the realtime thread.
    /// Unknown IDs (including 0 and anything outside the range) return
    /// `nil`.
    public init?(id: Int32) {
        guard id >= Self.idMinimum, id <= Self.idMaximum,
              let phoneme = Self.catalog.byID[Int(id - Self.idMinimum)] else { return nil }
        self = phoneme
    }

    /// Lossless lookup by canonical IPA: the exact row spelling, nothing
    /// else ("tʃ" resolves; "ʃt", "T" or "tS" do not — X-SAMPA is not
    /// IPA input).
    public init?(ipa: String) {
        guard let phoneme = Self.catalog.byIPA[ipa] else { return nil }
        self = phoneme
    }

    /// Lossless lookup by base ARPAbet label: one of the 39 uppercase
    /// labels, case-sensitive. Stress aliases ("AH0", "ER0") are not
    /// separate base labels and are rejected; the IPA outputs of those
    /// stress forms (ə, ɚ) are their own rows (`schwa`, `rhoticSchwa`)
    /// and resolve by IPA alone.
    public init?(arpabet: String) {
        guard let phoneme = Self.catalog.byArpabet[arpabet] else { return nil }
        self = phoneme
    }

    /// Lossless lookup by the original case-sensitive one-letter
    /// ARPAbet byte — the value the ARPAbet dictionary carries in CC38.
    /// One array index, no hashing, no allocation.
    public init?(arpabetValue: UInt8) {
        guard arpabetValue <= 0x7F,
              let phoneme = Self.catalog.byArpabetValue[Int(arpabetValue)] else { return nil }
        self = phoneme
    }

    // MARK: - automation quantization

    /// The canonical conversion from one continuous AU automation value
    /// to this indexed catalog. The value is clamped into the raw index
    /// range `0 ... 98` first and then rounded to the nearest integer
    /// with ties away from zero (`.toNearestOrAwayFromZero` — not
    /// `.awayFromZero`, which would push every positive value up to its
    /// ceiling), so every exact integer passes through
    /// unchanged, 27.4 selects row 27 while 27.5, 27.6 and a value
    /// immediately below or above an index select
    /// that index (28.nextDown and 28.nextUp both select "p", row 28),
    /// and out-of-range finite values clamp to the end rows (`-1e30` to
    /// row 0, `1e30` to row 98). The clamp runs before any integer
    /// conversion, so arbitrarily huge finite values cannot trap.
    /// Returns the quantized, integral `Float` in `0 ... 98` — the
    /// value every mirror, `GetParameter` read and stored ramp end must
    /// carry so a host's automation value, the UI and the sounding
    /// phoneme always agree — or nil for a non-finite input.
    public static func quantizedAutomationValue(_ value: Float) -> Float? {
        guard value.isFinite else { return nil }
        let clamped = min(max(value, 0), Float(Self.allCases.count - 1))
        return clamped.rounded(.toNearestOrAwayFromZero)
    }

    /// The canonical automation conversion (see
    /// `quantizedAutomationValue(_:)`) resolved to a catalog row: nil
    /// only for a non-finite value; every finite value resolves.
    public init?(automationValue: Float) {
        guard let quantized = Self.quantizedAutomationValue(automationValue),
              let phoneme = Pronunciation(rawValue: UInt8(quantized)) else { return nil }
        self = phoneme
    }
}

/// A pronunciation dictionary of the NRPN exchange: the ID CC6 carries
/// and the value scheme CC38 uses within it.
///
/// Raw values are the wire IDs the protocol spells (and the engine's
/// own `CHIMERA_NRPN_DICTIONARY_*` constants): 127 = IPA, 76 = ARPABET.
/// Each dictionary maps a `Pronunciation` to and from its own
/// dictionary-local CC38 value, so adding a dictionary later means
/// adding a case and its two mappings — no category logic anywhere
/// else. The IPA dictionary's value is the raw catalog index shifted
/// one octet upward (`ipaValue`, `1...99`; CC38 = 0 is unused and is
/// not a phoneme); the ARPAbet dictionary's value is the original
/// case-sensitive one-letter byte of the first 39 rows (`arpabetValue`,
/// unchanged).
public enum PronunciationDictionary: UInt8, CaseIterable, Sendable {
    /// The IPA dictionary: CC38 carries the raw catalog index shifted
    /// one octet upward (`ipaValue`, `1...99`; every row selectable;
    /// 7-bit safe; `0` is unused and selects nothing).
    case ipa = 127
    /// The ARPABET dictionary (the original spelling): CC38 carries the
    /// original case-sensitive one-letter byte of the first 39 rows
    /// (`arpabetValue`; unchanged by the IPA shift).
    case arpabet = 76

    /// The dictionary-local CC38 value for a phoneme, or `nil` when the
    /// dictionary cannot encode it (the ARPAbet dictionary and an
    /// IPA-only row).
    public func value(for phoneme: Pronunciation) -> UInt8? {
        switch self {
        case .ipa: return phoneme.ipaValue
        case .arpabet: return phoneme.arpabetValue
        }
    }

    /// The phoneme a dictionary-local CC38 value selects, or `nil` for
    /// an unknown value in this dictionary — in particular for the IPA
    /// dictionary's unused `0`, which selects nothing instead of row 0.
    public func phoneme(for value: UInt8) -> Pronunciation? {
        switch self {
        case .ipa:
            let shifted = value & 0x7F
            guard shifted != 0 else { return nil } // 0 is unused: no row names it
            return Pronunciation(rawValue: shifted &- 1)
        case .arpabet: return Pronunciation(arpabetValue: value & 0x7F)
        }
    }

    /// The dictionary's own description, for diagnostics.
    public var name: String {
        switch self {
        case .ipa: return "IPA"
        case .arpabet: return "ARPABET"
        }
    }
}
