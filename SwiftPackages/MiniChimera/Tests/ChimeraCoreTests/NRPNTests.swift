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

    /// Selection (99=0, 98=0) plus ARPABET dictionary (6=76), then phoneme.
    private func selectionAndDict() -> [MIDIChannelVoiceMessage] {
        [cc(99, 0), cc(98, 0), cc(6, Pronunciation.arpabetDictionary)]
    }

    /// Feeds `stream` through a fresh decoder, returning every result in order.
    private func results(_ stream: [MIDIChannelVoiceMessage]) -> [Pronunciation?] {
        var decoder = PronunciationDecoder()
        return stream.map { decoder.consume($0) }
    }

    /// Feeds `stream` through a fresh decoder; the result of its final message.
    private func lastResult(_ stream: [MIDIChannelVoiceMessage]) -> Pronunciation? {
        results(stream).last ?? nil
    }

    // MARK: encoder

    func testEncoderEmitsExactBytesInProtocolOrder() {
        XCTAssertEqual(PronunciationNRPN.messages(for: .aa, channel: 0), [
            MIDIChannelVoiceMessage(status: 0xB0, controller: 99, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 98, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 6, value: 76),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 38, value: 0x61), // 'a'
            MIDIChannelVoiceMessage(status: 0xB0, controller: 101, value: 0x7F),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 100, value: 0x7F),
        ])
    }

    func testEncoderEncodesEveryChannelNibble() {
        for channel: UInt8 in 0...15 {
            let messages = PronunciationNRPN.messages(for: .zh, channel: channel)
            XCTAssertEqual(messages.count, 6)
            XCTAssertEqual(messages.map(\.status), Array(repeating: 0xB0 | channel, count: 6))
            XCTAssertEqual(messages.map(\.controller), [99, 98, 6, 38, 101, 100])
            XCTAssertEqual(messages.map(\.value), [0, 0, 76, UInt8(ascii: "Z"), 127, 127])
        }
    }

    func testForEachMessageMatchesArrayAPI() {
        // Representative phonemes: first/last catalog entries, one-letter and
        // two-letter spellings; channels including both nibble extremes.
        let representatives: [(Pronunciation, UInt8)] = [
            (.aa, 0), (.zh, 15), (.er, 7), (.ch, 3), (.ih, 12),
        ]
        for (phoneme, channel) in representatives {
            let fromArray = PronunciationNRPN.messages(for: phoneme, channel: channel)
            XCTAssertEqual(fromArray.count, 6)
            var visited: [MIDIChannelVoiceMessage] = []
            visited.reserveCapacity(6)
            var count = 0
            PronunciationNRPN.forEachMessage(for: phoneme, channel: channel) { message in
                count += 1
                visited.append(message)
            }
            XCTAssertEqual(count, 6, "visitor must emit exactly six messages")
            XCTAssertEqual(visited, fromArray,
                           "visitor bytes must match array API byte-for-byte (\(phoneme.twoLetter) ch\(channel))")
        }
    }

    func testEncoderOutputDecodesExhaustively() {
        for (index, phoneme) in Pronunciation.allCases.enumerated() {
            for channel in [UInt8(0), UInt8(index % 16)] {
                let decoded = results(PronunciationNRPN.messages(for: phoneme, channel: channel))
                XCTAssertEqual(decoded.count, 6)
                XCTAssertEqual(decoded[0], nil, "\(phoneme.twoLetter) ch\(channel)")
                XCTAssertEqual(decoded[1], nil)
                XCTAssertEqual(decoded[2], nil)
                XCTAssertEqual(decoded[3], phoneme, "phoneme must decode at the CC38 event")
                XCTAssertEqual(decoded[4], nil)
                XCTAssertEqual(decoded[5], nil)
            }
        }
    }

    // MARK: encoder — dictionary-aware overloads

    /// The dictionary-aware encoder spells the identical six-message
    /// sequence, CC6 carrying the supplied dictionary.
    func testDictionaryAwareEncoderEmitsExactBytesInProtocolOrder() {
        XCTAssertEqual(PronunciationNRPN.messages(for: .aa, dictionary: 76, channel: 0), [
            MIDIChannelVoiceMessage(status: 0xB0, controller: 99, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 98, value: 0),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 6, value: 76),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 38, value: 0x61), // 'a'
            MIDIChannelVoiceMessage(status: 0xB0, controller: 101, value: 0x7F),
            MIDIChannelVoiceMessage(status: 0xB0, controller: 100, value: 0x7F),
        ])
    }

    /// Only CC6 differs when the supplied dictionary differs; order,
    /// channel nibbles and the phoneme byte are untouched.
    func testDictionaryAwareEncoderCarriesSuppliedDictionaryInCC6Only() {
        for dictionary: UInt8 in [0, 1, 75, 77, 100, 127] {
            let messages = PronunciationNRPN.messages(for: .er, dictionary: dictionary, channel: 2)
            XCTAssertEqual(messages.count, 6, "dictionary \(dictionary)")
            XCTAssertEqual(messages.map(\.status), Array(repeating: 0xB2, count: 6))
            XCTAssertEqual(messages.map(\.controller), [99, 98, 6, 38, 101, 100])
            XCTAssertEqual(messages.map(\.value),
                           [0, 0, dictionary, UInt8(ascii: "R"), 127, 127])
        }
    }

    func testDictionaryAwareVisitorMatchesArrayAPI() {
        let representatives: [(Pronunciation, UInt8, UInt8)] = [
            (.aa, 76, 0), (.zh, 75, 15), (.ih, 127, 7), (.ch, 1, 3),
        ]
        for (phoneme, dictionary, channel) in representatives {
            let fromArray = PronunciationNRPN.messages(for: phoneme, dictionary: dictionary, channel: channel)
            XCTAssertEqual(fromArray.count, 6)
            var visited: [MIDIChannelVoiceMessage] = []
            visited.reserveCapacity(6)
            var count = 0
            PronunciationNRPN.forEachMessage(for: phoneme, dictionary: dictionary, channel: channel) { message in
                count += 1
                visited.append(message)
            }
            XCTAssertEqual(count, 6, "visitor must emit exactly six messages")
            XCTAssertEqual(visited, fromArray,
                           "visitor bytes must match array API byte-for-byte " +
                           "(\(phoneme.twoLetter) dict\(dictionary) ch\(channel))")
        }
    }

    /// The existing APIs are exact dict-76 delegates of the new overloads:
    /// one protocol sequence, never a duplicated one.
    func testLegacyAPIsDelegateToARPABETDictionary() {
        for phoneme in Pronunciation.allCases {
            XCTAssertEqual(PronunciationNRPN.messages(for: phoneme, channel: 3),
                           PronunciationNRPN.messages(for: phoneme,
                                                      dictionary: Pronunciation.arpabetDictionary,
                                                      channel: 3),
                           "\(phoneme.twoLetter)")
        }
        var visited: [MIDIChannelVoiceMessage] = []
        visited.reserveCapacity(6)
        PronunciationNRPN.forEachMessage(for: .aw, channel: 9) { visited.append($0) }
        XCTAssertEqual(visited, PronunciationNRPN.messages(for: .aw,
                                                           dictionary: Pronunciation.arpabetDictionary,
                                                           channel: 9))
    }

    /// The decoder stays strict 76: a stream emitted under any other
    /// dictionary never applies — a dictionary is never treated as
    /// ARPABET data on the way in.
    func testNonARPABETDictionaryEmissionNeverDecodes() {
        for dictionary: UInt8 in [0, 1, 75, 77, 100, 127] where dictionary != Pronunciation.arpabetDictionary {
            let decoded = results(PronunciationNRPN.messages(for: .aa, dictionary: dictionary, channel: 0))
            XCTAssertEqual(decoded.count, 6)
            for (position, result) in decoded.enumerated() {
                XCTAssertNil(result, "dictionary \(dictionary) message \(position) must not decode")
            }
        }
    }

    // MARK: decoder — valid streams

    func testFragmentedValidStreamDecodesAtCC38Event() {
        var decoder = PronunciationDecoder()
        let stream = PronunciationNRPN.messages(for: .er, channel: 4)
        XCTAssertNil(decoder.consume(stream[0])) // CC99 = 0
        XCTAssertNil(decoder.consume(stream[1])) // CC98 = 0
        XCTAssertNil(decoder.consume(stream[2])) // CC6 = 76 (ARPABET)
        XCTAssertEqual(decoder.consume(stream[3]), .er) // applied at this event's offset
        XCTAssertNil(decoder.consume(stream[4])) // RPN null MSB
        XCTAssertNil(decoder.consume(stream[5])) // RPN null LSB
    }

    func testDictionaryPersistsForPhonemeStreams() {
        var decoder = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        for expected in [Pronunciation.aa, .aw, .zh, .ih] {
            XCTAssertEqual(decoder.consume(cc(38, expected.oneLetter)), expected)
        }
    }

    func testInterleavedIrrelevantCCAffectsNothing() {
        var decoder = PronunciationDecoder()
        let noise = [cc(7, 100), cc(11, 64), cc(74, 50), cc(1, 0)]
        for message in zip(selectionAndDict(), noise) {
            XCTAssertNil(decoder.consume(message.0))
            XCTAssertNil(decoder.consume(message.1))
        }
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "i"))), .iy) // lowercase 'i' is IY
    }

    func testNoteAndOtherNonCCMessagesAreIgnored() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x90, controller: 60, value: 100)))
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x80, controller: 60, value: 0)))
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0xE0, controller: 0, value: 64)))
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        XCTAssertNil(decoder.consume(MIDIChannelVoiceMessage(status: 0x90, controller: 61, value: 1)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "u"))), .uw)
    }

    // MARK: decoder — invalid data

    func testWrongDictionaryYieldsNothing() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(99, 0)))
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(6, 75)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a"))))
        XCTAssertNil(decoder.consume(cc(6, 77)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a"))))
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa)
    }

    func testInvalidOneLetterYieldsNothingAndKeepsSelection() {
        var decoder = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        for byte: UInt8 in [200, 0, 33, 127] {
            XCTAssertNil(decoder.consume(cc(38, byte)), "byte \(byte) must not decode")
        }
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "R"))), .er)
    }

    func testCC38RequiresSelectionThenDictionary() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a")))) // no selection at all
        XCTAssertNil(decoder.consume(cc(99, 0))) // selection opened, LSB missing
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a"))))
        XCTAssertNil(decoder.consume(cc(98, 0))) // selected, dictionary missing
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a"))))
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa)
    }

    func testPreSelectionCC6IsIgnored() {
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(6, 76))) // dictionary before any selection
        XCTAssertNil(decoder.consume(cc(99, 0)))
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a")))) // stale dict must not count
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa)
    }

    func testForeignNRPNSelectionsNeverDecode() {
        // A different NRPN parameter ID must never decode, even with our data.
        XCTAssertNil(lastResult([cc(99, 42), cc(98, 7), cc(6, 76), cc(38, UInt8(ascii: "a"))]))
        // Our MSB with a foreign LSB is not our parameter.
        XCTAssertNil(lastResult([cc(99, 0), cc(98, 1), cc(6, 76), cc(38, UInt8(ascii: "a"))]))
        // A foreign MSB after a valid selection deselects.
        var decoder = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa)
        XCTAssertNil(decoder.consume(cc(99, 3))) // another NRPN selection opens
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a")))) // dictionary was reset
    }

    // MARK: decoder — cancellation and reset

    func testRPNNullClearsSelectionOnceBothNullsSeen() {
        // Canonical order: 101 then 100.
        var decoder = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        XCTAssertNil(decoder.consume(cc(101, 127)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa) // null not yet complete
        XCTAssertNil(decoder.consume(cc(100, 127)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "a")))) // selection cleared

        // Either order counts: 100 then 101.
        var reversed = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(reversed.consume($0)) }
        XCTAssertNil(reversed.consume(cc(100, 127)))
        XCTAssertNil(reversed.consume(cc(101, 127)))
        XCTAssertNil(reversed.consume(cc(38, UInt8(ascii: "a"))))
    }

    func testOtherRPNSelectionDeselectsNRPN() {
        // A real RPN parameter (MSB != 127) deselects outright.
        XCTAssertNil(lastResult(selectionAndDict() + [cc(101, 0), cc(38, UInt8(ascii: "a"))]))
        // A real RPN LSB != 127 deselects too.
        XCTAssertNil(lastResult(selectionAndDict() + [cc(100, 64), cc(38, UInt8(ascii: "a"))]))
        // After deselecting, a fresh full block decodes again.
        XCTAssertEqual(lastResult(selectionAndDict() + [cc(101, 0), cc(100, 5)]
            + selectionAndDict() + [cc(38, UInt8(ascii: "a"))]), .aa)
    }

    func testNewNRPNSelectionResetsDictionary() {
        var decoder = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa)
        // A new selection re-opens the parameter: the old dictionary must not leak.
        XCTAssertNil(decoder.consume(cc(99, 0)))
        XCTAssertNil(decoder.consume(cc(98, 0)))
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "r"))))
        XCTAssertNil(decoder.consume(cc(6, 76)))
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "r"))), .r)
    }

    func testStaleRPNNullHalfCannotTerminateNewSelection() {
        // A partial Null from an earlier transaction must be voided when a new
        // NRPN selection begins: the stale MSB cannot pair with a later half.
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(101, 127))) // old transaction's partial Null
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) } // new valid transaction
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "a"))), .aa) // decodes normally
        XCTAssertNil(decoder.consume(cc(100, 127))) // single fresh half: not a Null
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "r"))), .r) // selection survives it
        XCTAssertNil(decoder.consume(cc(101, 127))) // only a fresh complete pair ends it
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "v")))) // cleared
    }

    func testNewSelectionVoidsReversedPartialNull() {
        // Same rule with the halves in reverse order: a stale LSB seen before
        // the selection cannot pair with a fresh MSB to end it early.
        var decoder = PronunciationDecoder()
        XCTAssertNil(decoder.consume(cc(100, 127))) // reversed partial Null
        selectionAndDict().forEach { XCTAssertNil(decoder.consume($0)) }
        XCTAssertNil(decoder.consume(cc(101, 127))) // stale LSB must not complete
        XCTAssertEqual(decoder.consume(cc(38, UInt8(ascii: "W"))), .aw) // selection survives
        XCTAssertNil(decoder.consume(cc(100, 127))) // fresh pair completes
        XCTAssertNil(decoder.consume(cc(38, UInt8(ascii: "z")))) // cleared
    }

    func testDecoderIsStatelessAcrossFreshInstances() {
        // A fresh decoder knows nothing, regardless of what another one saw.
        var warmedUp = PronunciationDecoder()
        selectionAndDict().forEach { XCTAssertNil(warmedUp.consume($0)) }
        var fresh = PronunciationDecoder()
        XCTAssertNil(fresh.consume(cc(38, UInt8(ascii: "a"))))
    }
}
