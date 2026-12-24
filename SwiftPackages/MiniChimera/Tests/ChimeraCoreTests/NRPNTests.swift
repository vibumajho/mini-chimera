/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import XCTest

@testable import ChimeraCore

final class NRPNTests: XCTestCase {
    // MARK: helpers

    /// A CC message on the given channel-nibbled status byte.
    private func cc(_ controller: UInt8, _ value: UInt8, status: UInt8 = 0xB0) -> MIDIChannelVoiceMessage {
        MIDIChannelVoiceMessage(status: status, controller: controller, value: value)
    }

    /// The canonical pronunciation NRPN transaction (selection,
    /// dictionary, value, RPN Null pair) under the given dictionary
    /// (default: IPA).
    private func stream(for phoneme: Pronunciation,
                        dictionary: PronunciationDictionary = .ipa,
                        channel: UInt8 = 0) -> [MIDIChannelVoiceMessage] {
        PronunciationNRPN.messages(for: phoneme, dictionary: dictionary, channel: channel)
    }

    /// The selection (99=0, 98=0) plus the CC6 dictionary half —
    /// everything before the CC38 that applies it. Every message here
    /// consumes as `nil`.
    private func selectionAndDictionary(_ dictionary: PronunciationDictionary = .ipa,
                                        channel: UInt8 = 0) -> [MIDIChannelVoiceMessage] {
        [cc(99, 0, status: 0xB0 | channel), cc(98, 0, status: 0xB0 | channel),
         cc(6, dictionary.rawValue, status: 0xB0 | channel)]
    }

    /// Feeds `messages` through a fresh decoder, returning every result
    /// in order.
    private func results(_ messages: [MIDIChannelVoiceMessage]) -> [Pronunciation?] {
        var decoder = PronunciationDecoder()
        return messages.map { decoder.consume($0) }
    }

    /// Feeds `messages` through a fresh decoder; the result of its final
    /// message.
    private func lastResult(_ messages: [MIDIChannelVoiceMessage]) -> Pronunciation? {
        results(messages).last ?? nil
    }

    // MARK: encoder

    /// The exact six messages for one phoneme, in protocol order:
    /// CC99=0, CC98=0, CC6=dictionary ID, CC38=dictionary-local value,
    /// then the RPN Null pair. The IPA dictionary (default) carries the
    /// shifted raw catalog index (`ipaValue` = raw index + 1, not the
    /// canonical `id`); the ARPABET dictionary carries the original
    /// one-letter byte.
    func testEncoderEmitsExactBytesInProtocolOrder() {
        // ɑ (row 0) through the IPA dictionary: CC6 127, CC38 1.
        XCTAssertEqual(PronunciationNRPN.messages(for: .aa, channel: 0), [
            MIDIChannelVoiceMessage(status: 0xB0, controller: 99, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 98, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 6, value: 127),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 38, value: 1),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 101, value: 0x7F),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 100, value: 0x7F),
        ])
        // IY (row 10) through the IPA dictionary: the CC38 is 11.
        let iyIPA = PronunciationNRPN.messages(for: .iy, channel: 0)
        XCTAssertEqual(iyIPA.count, 6)
        XCTAssertEqual(iyIPA[2].value, 127)
        XCTAssertEqual(iyIPA[3].value, 11)
        // IY through the ARPABET dictionary: CC6 76, CC38 'i' (105) —
        // the original one-letter byte, unchanged by the IPA shift.
        let iyArpabet = PronunciationNRPN.messages(for: .iy, dictionary: .arpabet, channel: 0)
        XCTAssertEqual(iyArpabet[2].value, 76)
        XCTAssertEqual(iyArpabet[3].value, UInt8(ascii: "i"))
        // ER through the ARPABET dictionary: CC38 'R'.
        XCTAssertEqual(PronunciationNRPN.messages(for: .er, dictionary: .arpabet, channel: 0)[3].value,
                       UInt8(ascii: "R"))
        // Only CC6/CC38 differ between the dictionaries.
        XCTAssertEqual(iyIPA.map(\.controller), iyArpabet.map(\.controller))
        for index in 0..<6 where index != 2 && index != 3 {
            XCTAssertEqual(iyIPA[index], iyArpabet[index], "message \(index)")
        }
    }

    /// The no-dictionary call is exactly the IPA-dictionary call: the
    /// AU's default emission.
    func testEncoderDefaultsToTheIPADictionary() {
        for phoneme in Pronunciation.allCases {
            XCTAssertEqual(PronunciationNRPN.messages(for: phoneme, channel: 0),
                           PronunciationNRPN.messages(for: phoneme, dictionary: .ipa, channel: 0),
                           phoneme.ipa)
        }
    }

    /// Every phoneme's CC6/CC38 pair carries its dictionary-local
    /// value.
    func testEncoderCarriesEveryDictionaryLocalValue() {
        for phoneme in Pronunciation.allCases {
            let messages = PronunciationNRPN.messages(for: phoneme, channel: 0)
            XCTAssertEqual(messages.count, 6)
            XCTAssertEqual(messages[2].controller, 6)
            XCTAssertEqual(messages[2].value, 127)
            XCTAssertEqual(messages[3].controller, 38)
            XCTAssertEqual(messages[3].value, phoneme.ipaValue, "\(phoneme.ipa)")
        }
        for phoneme in Pronunciation.allCases[0..<39] {
            let messages = PronunciationNRPN.messages(for: phoneme, dictionary: .arpabet, channel: 0)
            XCTAssertEqual(messages[2].value, 76)
            XCTAssertEqual(messages[3].value, phoneme.arpabetValue, "\(phoneme.ipa)")
        }
    }

    func testEncoderEncodesEveryChannelNibble() {
        for channel: UInt8 in 0...15 {
            let messages = PronunciationNRPN.messages(for: .zh, channel: channel)
            XCTAssertEqual(messages.count, 6)
            XCTAssertEqual(messages.map(\.status), Array(repeating: 0xB0 | channel, count: 6))
            XCTAssertEqual(messages.map(\.controller), [99, 98, 6, 38, 101, 100])
            XCTAssertEqual(messages.map(\.value),
                           [0, 0, 127, Pronunciation.zh.ipaValue, 127, 127])
        }
    }

    func testForEachMessageMatchesArrayAPI() {
        // Representative phonemes: both catalog ends, a diphthong, the
        // unnumbered rhotic, an affricate and an IPA-only extension; both
        // dictionaries; channels including both nibble extremes.
        let representatives: [(Pronunciation, PronunciationDictionary, UInt8)] = [
            (.aa, .ipa, 0), (.rhoticSchwa, .ipa, 15), (.er, .arpabet, 7),
            (.ch, .arpabet, 3), (.iy, .ipa, 12), (.retroflexApproximant, .ipa, 1),
        ]
        for (phoneme, dictionary, channel) in representatives {
            let fromArray = PronunciationNRPN.messages(for: phoneme, dictionary: dictionary,
                                                       channel: channel)
            XCTAssertEqual(fromArray.count, 6)
            var visited: [MIDIChannelVoiceMessage] = []
            visited.reserveCapacity(6)
            var count = 0
            PronunciationNRPN.forEachMessage(for: phoneme, dictionary: dictionary,
                                             channel: channel) { message in
                count += 1
                visited.append(message)
            }
            XCTAssertEqual(count, 6, "visitor must emit exactly six messages")
            XCTAssertEqual(visited, fromArray,
                           "visitor bytes must match array API byte-for-byte " +
                           "(\(phoneme.ipa) \(dictionary.name) ch\(channel))")
        }
    }

    /// The encoder's own output decodes for every phoneme on channels 0
    /// and a per-row varying channel — the exhaustive round-trip through
    /// BOTH dictionaries. The phoneme applies at the transaction's CC38.
    func testEncoderOutputDecodesExhaustively() {
        for (index, phoneme) in Pronunciation.allCases.enumerated() {
            for channel in [UInt8(0), UInt8(index % 16)] {
                let decoded = results(stream(for: phoneme, channel: channel))
                XCTAssertEqual(decoded.count, 6)
                for position in 0..<6 where position != 3 {
                    XCTAssertEqual(decoded[position], nil,
                                   "\(phoneme.ipa) ch\(channel) message \(position)")
                }
                XCTAssertEqual(decoded[3], phoneme, "the phoneme applies at the CC38 event")
                XCTAssertEqual(decoded[4], nil)
                XCTAssertEqual(decoded[5], nil)
            }
        }
        for (index, phoneme) in Pronunciation.allCases[0..<39].enumerated() {
            for channel in [UInt8(0), UInt8(index % 16)] {
                let decoded = results(stream(for: phoneme, dictionary: .arpabet, channel: channel))
                XCTAssertEqual(decoded[3], phoneme,
                               "the ARPAbet dictionary decodes at the CC38 event")
            }
        }
    }

    /// Every original one-letter ARPAbet byte decodes through its stream.
    func testEveryArpabetValueDecodes() {
        for phoneme in Pronunciation.allCases[0..<39] {
            let decoded = results(stream(for: phoneme, dictionary: .arpabet))
            XCTAssertEqual(decoded.count, 6)
            XCTAssertEqual(decoded[3], phoneme,
                           "byte \(phoneme.arpabetValue!) (\(phoneme.ipa)) must decode")
            XCTAssertNil(decoded[4])
            XCTAssertNil(decoded[5], "the trailing Null deselects without decoding")
        }
    }

    // MARK: unused and unknown values

    /// A stray CC38 = 0 under a still-stored IPA dictionary is the
    /// unused zero value: it never selects row 0 (AA), and the stored
    /// dictionary survives for the next valid value.
    func testIPAValueZeroIsUnusedEvenUnderAStoredDictionary() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
        XCTAssertNil(decoder.consume(cc(38, 0)),
                     "CC38 = 0 under the IPA dictionary is unused, never AA")
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy,
                       "the stored dictionary still serves the valid value after the unused zero")
        // Dictionary 0 is unknown: its CC38s select nothing either.
        XCTAssertNil(decoder.consume(cc(6, 0)))
        XCTAssertNil(decoder.consume(cc(38, 0)), "dictionary 0 / value 0 selects nothing")
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)),
                     "and an unknown dictionary never applies")
        XCTAssertNil(decoder.consume(cc(6, 127)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy,
                       "a known dictionary restores decoding")
    }

    // MARK: data applies without the RPN Null

    /// The first four messages alone select: the RPN Null pair is a
    /// courtesy, never a required terminator.
    func testDataAppliesWithoutRPNNull() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.er.ipaValue)), .er,
                       "the data applies at its own CC38, no Null required")
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.er.ipaValue)), .er,
                       "and the next CC38 too — no terminator ever required")
    }

    /// Repeated CC38s under one selection keep applying through the
    /// stored dictionary.
    func testCC6PersistsForRepeatedCC38UnderTheSameSelection() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        for _ in 0..<4 {
            XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa,
                       "a fresh CC38 selects another phoneme through the same dictionary")
    }

    // MARK: decoder — valid streams

    func testFragmentedValidStreamDecodesAtCC38Event() {
        var decoder = PronunciationDecoder()
        let full = stream(for: .er, channel: 4)
        XCTAssertNil(decoder.consume(full[0])) // CC99 = 0
        XCTAssertNil(decoder.consume(full[1])) // CC98 = 0
        XCTAssertNil(decoder.consume(full[2])) // CC6 = 127 (IPA)
        XCTAssertEqual(decoder.consume(full[3]), .er) // applied at this event's offset
        XCTAssertNil(decoder.consume(full[4])) // RPN null MSB
        XCTAssertNil(decoder.consume(full[5])) // RPN null LSB
    }

    func testInterleavedIrrelevantCCAffectsNothing() {
        var decoder = PronunciationDecoder()
        let noise = [cc(7, 100), cc(11, 64), cc(74, 50), cc(1, 0)]
        for message in zip(selectionAndDictionary(.ipa), noise) {
            XCTAssertNil(decoder.consume(message.0))
            XCTAssertNil(decoder.consume(message.1))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
    }

    func testNoteAndOtherNonCCMessagesAreIgnored() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x90, controller: 60, value: 100)))
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x80, controller: 60, value: 0)))
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0xE0, controller: 0, value: 64)))
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x90, controller: 61, value: 1)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.uw.ipaValue)), .uw)
    }

    // MARK: decoder — invalid data

    /// A CC38 without a stored dictionary never applies: no selection,
    /// an incomplete selection, and a stale pre-selection CC6 are all
    /// silent.
    func testCC38RequiresSelectionThenDictionary() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue))) // no selection at all
        XCTAssertNil(decoder.consume(cc(99, 0))) // selection opened, LSB missing
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)))
        XCTAssertNil(decoder.consume(cc(98, 0))) // selected, dictionary missing
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)))
        XCTAssertNil(decoder.consume(cc(6, 127))) // CC6 = the IPA dictionary
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
    }

    func testPreSelectionCC6IsIgnored() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(6, 127))) // CC6 before any selection
        XCTAssertNil(decoder.consume(cc(99, 0)))
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue))) // stale CC6 must not count
        XCTAssertNil(decoder.consume(cc(6, 127)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
    }

    /// An unknown value in a known dictionary is ignored: no result, and
    /// the selection and the stored dictionary survive for the next
    /// valid CC38.
    func testUnknownValueIsIgnoredAndKeepsDictionary() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
        // 100 is beyond the shifted IPA row values (1...99), and 0 is
        // unused: neither selects anything.
        XCTAssertNil(decoder.consume(cc(38, 100)), "an unknown IPA value never selects")
        XCTAssertNil(decoder.consume(cc(38, 0)), "the IPA dictionary's unused zero never selects")
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy,
                       "the stored dictionary still serves the valid value")
        // In the ARPAbet dictionary, '0' (48) is no one-letter byte.
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "0"))),
                     "an unknown ARPAbet value never selects")
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "i"))), .iy,
                       "the stored ARPAbet dictionary still serves 'i'")
    }

    /// A newer CC6 replaces the stored dictionary even when its ID is
    /// unknown: the unknown dictionary's CC38s select nothing, and
    /// neither the selection nor the stored CC6 rolls back — a later,
    /// known dictionary restores decoding.
    func testNewerCC6ReplacesDictionaryEvenIfUnknown() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
        XCTAssertNil(decoder.consume(cc(6, 75))) // 75: no such dictionary
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), "an unknown dictionary never selects")
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), "and stays silent on repeats")
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "i"))),
                     "values of other dictionaries do not leak through either")
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.iy.ipaValue)))
        // The selection survived; a known CC6 restores decoding.
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "i"))), .iy,
                       "a later known dictionary decodes again")
        XCTAssertNil(decoder.consume(cc(6, 127)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy,
                       "and switching back to IPA decodes its values")
    }

    func testForeignNRPNSelectionsNeverDecode() {
        // A different NRPN parameter ID must never decode, even with our data.
        XCTAssertNil(lastResult([cc(99, 42), cc(98, 7), cc(6, 127), cc(38, Pronunciation.iy.ipaValue)]))
        // Our MSB with a foreign LSB is not our parameter.
        XCTAssertNil(lastResult([cc(99, 0), cc(98, 1), cc(6, 127), cc(38, Pronunciation.iy.ipaValue)]))
        // A foreign MSB after a valid selection deselects.
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa)
        XCTAssertNil(decoder.consume(cc(99, 3))) // another NRPN selection opens
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.aa.ipaValue))) // the stored dictionary was reset
    }

    // MARK: decoder — cancellation and reset

    /// The RPN Null deselects only once BOTH halves were seen, in either
    /// order — and a CC38 between the halves still applies.
    func testRPNNullDeselectsOnlyAfterBothHalves() {
        // Canonical order: 101 then 100.
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa)
        XCTAssertNil(decoder.consume(cc(101, 127)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa, "null not yet complete")
        XCTAssertNil(decoder.consume(cc(100, 127)))
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), "the selection ended with the pair")

        // Reversed order: 100 then 101.
        var reversed = PronunciationDecoder()
        for message in selectionAndDictionary(.arpabet) {
            XCTAssertNil(reversed.consume(message))
        }
        XCTAssertEqual(reversed.consume(cc(38, UInt8(ascii: "u"))), .uw)
        XCTAssertNil(reversed.consume(cc(100, 127)))
        XCTAssertEqual(reversed.consume(cc(38, UInt8(ascii: "u"))), .uw,
                       "one half alone never deselects")
        XCTAssertNil(reversed.consume(cc(101, 127)))
        XCTAssertNil(reversed.consume(cc(38, UInt8(ascii: "u"))))
    }

    func testOtherRPNSelectionDeselectsNRPN() {
        // A real RPN parameter (MSB != 127) deselects outright.
        XCTAssertNil(lastResult(selectionAndDictionary(.ipa) + [cc(38, Pronunciation.aa.ipaValue), cc(101, 0), cc(38, Pronunciation.aa.ipaValue)]))
        // A real RPN LSB != 127 deselects too.
        XCTAssertNil(lastResult(selectionAndDictionary(.ipa) + [cc(38, Pronunciation.aa.ipaValue), cc(100, 64), cc(38, Pronunciation.aa.ipaValue)]))
        // After deselecting, a fresh full block decodes again.
        XCTAssertEqual(lastResult(selectionAndDictionary(.ipa) + [cc(38, Pronunciation.aa.ipaValue), cc(101, 0), cc(100, 5)]
            + selectionAndDictionary(.ipa) + [cc(38, Pronunciation.aa.ipaValue)]), .aa)
    }

    /// A fresh 0/0 selection clears any stale CC6 from an earlier one.
    func testNewSelectionClearsStaleDictionary() {
        var decoder = PronunciationDecoder()
        for message in selectionAndDictionary(.arpabet) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "i"))), .iy)
        // A new selection re-opens the parameter: the old CC6 must not
        // leak into it.
        XCTAssertNil(decoder.consume(cc(99, 0)))
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "i"))),
                     "the stale ARPAbet dictionary no longer serves")
        XCTAssertNil(decoder.consume(cc(6, 127)))
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.iy.ipaValue)), .iy)
    }

    func testStaleRPNNullHalfCannotTerminateNewSelection() {
        // A partial Null from an earlier transaction must be voided when
        // a new NRPN selection begins: the stale MSB cannot pair with a
        // later half.
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(101, 127))) // old transaction's partial Null
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message)) // new valid transaction
        }
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa, "decodes normally")
        XCTAssertNil(decoder.consume(cc(100, 127))) // single fresh half: not a Null
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa, "the selection survives it")
        XCTAssertNil(decoder.consume(cc(101, 127))) // only a fresh complete pair ends it
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.aa.ipaValue))) // cleared
    }

    func testNewSelectionVoidsReversedPartialNull() {
        // Same rule with the halves in reverse order: a stale LSB seen
        // before the selection cannot pair with a fresh MSB to end it
        // early.
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(100, 127))) // reversed partial Null
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(decoder.consume(message))
        }
        XCTAssertNil(decoder.consume(cc(101, 127)), "the stale LSB must not complete")
        XCTAssertEqual(decoder.consume(cc(38, Pronunciation.aa.ipaValue)), .aa, "the selection survives")
        XCTAssertNil(decoder.consume(cc(100, 127))) // fresh pair completes
        XCTAssertNil(decoder.consume(cc(38, Pronunciation.aa.ipaValue))) // cleared
    }

    func testDecoderIsStatelessAcrossFreshInstances() {
        // A fresh decoder knows nothing, regardless of what another one
        // saw.
        var warmedUp = PronunciationDecoder()
        for message in selectionAndDictionary(.ipa) {
            XCTAssertNil(warmedUp.consume(message))
        }
        XCTAssertEqual(warmedUp.consume(cc(38, Pronunciation.aa.ipaValue)), .aa)
        var fresh = PronunciationDecoder()
        XCTAssertNil(fresh.consume(cc(38, Pronunciation.aa.ipaValue)))
    }

    // MARK: per-channel decoder state

    /// Sixteen independent decoders, one per MIDI channel: each channel's
    /// stream selects its own phoneme, and no channel's CCs disturb
    /// another's decoder state.
    func testAllSixteenChannelsDecodeIndependently() {
        var decoders = [PronunciationDecoder](repeating: PronunciationDecoder(), count: 16)
        let phonemes = Pronunciation.allCases
        // Each channel selects a distinct phoneme through its own
        // nibbled stream — the transaction's four applying messages
        // (indices 0...3: CC99, CC98, CC6 and the applying CC38), WITHOUT
        // the trailing RPN Null pair, so every channel stays selected
        // with its dictionary armed afterwards. Channels alternate
        // dictionaries; a row the dictionary cannot encode (ARPABET with
        // an IPA-only row) is skipped.
        for channel: UInt8 in 0...15 {
            let phoneme = phonemes[(Int(channel) * 7 + 3) % phonemes.count]
            let dictionary: PronunciationDictionary = channel % 2 == 0 ? .ipa : .arpabet
            guard let value = dictionary.value(for: phoneme) else { continue }
            var applied: Pronunciation?
            for message in PronunciationNRPN.messages(for: phoneme, dictionary: dictionary,
                                                       channel: channel)[0..<4] {
                if let decoded = decoders[Int(channel)].consume(message) {
                    applied = decoded
                }
            }
            XCTAssertEqual(applied, phoneme, "channel \(channel)")
        }
        // A foreign NRPN stream arrives on channel 3: the VoiceState
        // routing hands a channel's CCs to that channel's decoder alone,
        // so only channel 3's selection deselects — every other
        // channel's decoder never sees the foreign stream.
        let hostile: [MIDIChannelVoiceMessage] = [
            cc(99, 5, status: 0xB3), cc(98, 9, status: 0xB3),
            cc(6, 127, status: 0xB3), cc(38, 11, status: 0xB3),
        ]
        for message in hostile {
            XCTAssertNil(decoders[3].consume(message),
                         "a foreign selection never selects")
        }
        // Every other channel's still-armed selection applies again with
        // its own stored dictionary.
        for channel: UInt8 in 0...15 where channel != 3 {
            let phoneme = phonemes[(Int(channel) * 7 + 3) % phonemes.count]
            let dictionary = channel % 2 == 0 ? PronunciationDictionary.ipa : .arpabet
            guard let value = dictionary.value(for: phoneme) else { continue }
            XCTAssertEqual(decoders[Int(channel)].consume(
                cc(38, value, status: 0xB0 | channel)), phoneme,
                "channel \(channel)'s selection survived channel 3's foreign stream")
        }
        XCTAssertNil(decoders[3].consume(cc(38, 11, status: 0xB3)),
                     "channel 3 alone was deselected by the foreign NRPN")
    }
}
