/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * The preview-note wire encoder (PreviewNoteMIDI): the microtonal
 * note/bend conversion and its representable boundary, and the exact
 * message bytes of the bend and note messages. No sensitivity setup is
 * part of the protocol: receivers use their standard ±2 range.
 */

import ChimeraCore
import Foundation
import XCTest

/// The exact conversion and boundary of `PreviewNoteMIDI.noteAndBend(forHz:)`:
/// `midi = 69 + 12*log2(hz/440)`, `note = clamp(round(midi), 0, 127)`,
/// `bend = round(8192 + (midi - note) * 4096)`, accepted only in 0...16383 and withheld
/// (nil) whenever clamping would change the pitch — below
/// 440 * 2^(-71/12) Hz and above midi 129 there is no standards-correct
/// note 0...127 ± 2 semitones representation.
final class PreviewNoteConversionTests: XCTestCase {
    /// The played pitch a (note, bend) pair represents, in Hz.
    private func playedHz(note: UInt8, bend: UInt16) -> Double {
        440.0 * pow(2.0, (Double(note) - 69.0 + (Double(bend) - 8192.0) / 4096.0) / 12.0)
    }

    /// The pitch-accuracy bound every conversion check uses: one bend
    /// step rounded up to 0.025 cents (the worst rounding error is at
    /// most approximately 0.0122 cents, half a step) plus a 1e-9 Hz
    /// floating-point epsilon. Relative to the pitch, so it scales with
    /// frequency.
    private func bendStepAccuracy(_ hz: Double) -> Double {
        hz * (pow(2.0, 0.025 / 1200.0) - 1.0) + 1e-9
    }

    /// Asserts one conversion's note and bend fields. Tuples are not
    /// `Equatable`, so the optional pair is unwrapped field by field;
    /// a withheld (nil) conversion fails both assertions.
    private func assertNoteAndBend(_ hz: Double, note: UInt8, bend: UInt16,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let pair = PreviewNoteMIDI.noteAndBend(forHz: hz)
        XCTAssertNotNil(pair, "\(hz) Hz is representable", file: file, line: line)
        XCTAssertEqual(pair?.note, note, "\(hz) Hz note", file: file, line: line)
        XCTAssertEqual(pair?.bend, bend, "\(hz) Hz bend", file: file, line: line)
    }

    func testExactSemitonesMapToCenterBend() {
        assertNoteAndBend(440, note: 69, bend: 8192)
        assertNoteAndBend(220, note: 57, bend: 8192)
        assertNoteAndBend(880, note: 81, bend: 8192)
        // C0: note 0 at center.
        let c0 = 440.0 * pow(2.0, -69.0 / 12.0) // 8.1758 Hz
        assertNoteAndBend(c0, note: 0, bend: 8192)
    }

    func testMicrotonalPitchesLandOnTheNearestNoteWithABend() {
        // 450 Hz is midi 69.389: nearest note 69, bend up ~0.389 semitones.
        let up = PreviewNoteMIDI.noteAndBend(forHz: 450)!
        XCTAssertEqual(up.note, 69)
        XCTAssertEqual(Int(up.bend), 9786)
        XCTAssertEqual(playedHz(note: up.note, bend: up.bend), 450, accuracy: 0.01,
                       "the represented pitch is the requested one within one bend step")

        // 445 Hz is midi 69.1956: note 69, bend 8993.
        let small = PreviewNoteMIDI.noteAndBend(forHz: 445)!
        XCTAssertEqual(small.note, 69)
        XCTAssertEqual(Int(small.bend), 8993)
        XCTAssertEqual(playedHz(note: small.note, bend: small.bend), 445, accuracy: 0.01)

        // 330 Hz is midi 64.0195: note 64, bend 8272.
        let down = PreviewNoteMIDI.noteAndBend(forHz: 330)!
        XCTAssertEqual(down.note, 64)
        XCTAssertEqual(Int(down.bend), 8272)
        XCTAssertEqual(playedHz(note: down.note, bend: down.bend), 330, accuracy: 0.01)

        // A pitch between two notes rounds to the NEAREST note (midi
        // 70.506 rounds to 71) with a negative bend — the represented
        // pitch stays exact.
        let between = PreviewNoteMIDI.noteAndBend(forHz: 480)!
        XCTAssertEqual(between.note, 71)
        XCTAssertEqual(playedHz(note: between.note, bend: between.bend), 480, accuracy: 0.01)

        // Every representable conversion must represent its exact input
        // within one bend step: one 14-bit step is approximately 0.0244
        // cents (200 cents / 8192), and the conversion's worst rounding
        // error is at most approximately 0.0122 cents (half a step) —
        // the bound here is one step rounded up to 0.025 cents (about
        // 2x margin), plus a 1e-9 Hz floating-point epsilon.
        for hz in stride(from: 8.0, through: 10000.0, by: 7.0) {
            let pair = PreviewNoteMIDI.noteAndBend(forHz: hz)
            XCTAssertNotNil(pair, "\(hz) Hz is representable")
            if let pair {
                XCTAssertEqual(playedHz(note: pair.note, bend: pair.bend), hz,
                               accuracy: bendStepAccuracy(hz),
                               "\(hz) Hz must be represented within one bend step")
            }
        }
    }

    func testBoundaryBelowTwoSemitonesUnderNoteZeroIsWithheld() {
        // midi -2 (440 * 2^(-71/12) Hz ≈ 7.28) is exactly representable
        // at bend 0; anything below it is not.
        let boundary = 440.0 * pow(2.0, -71.0 / 12.0)
        let at = PreviewNoteMIDI.noteAndBend(forHz: boundary)
        XCTAssertEqual(at?.note, 0)
        XCTAssertEqual(at?.bend, 0)
        // Just below the boundary: no representation.
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 7.2),
                     "7.2 Hz (midi ≈ -2.2) has no correct note+bend form")
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 5.0))
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 1.0))
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 0.1))
        // 7.4 Hz (midi ≈ -1.73) is representable: note 0, bend ~1122.
        let low = PreviewNoteMIDI.noteAndBend(forHz: 7.4)!
        XCTAssertEqual(low.note, 0)
        XCTAssertEqual(playedHz(note: low.note, bend: low.bend), 7.4, accuracy: 0.01)
    }

    func testBoundaryAboveNote127IsWithheld() {
        // 20000 Hz is midi ~135: no representation within ±2 semitones
        // of note 127.
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 20000))
        // 10000 Hz (the engine's own pitch ceiling) is midi ~123:
        // representable. The represented pitch carries the same
        // justified one-bend-step relative tolerance as the exhaustive
        // loop (an absolute 0.02 Hz bound would be tighter than the
        // quantization floor at this frequency).
        let high = PreviewNoteMIDI.noteAndBend(forHz: 10000)!
        XCTAssertEqual(high.note, 123)
        XCTAssertEqual(playedHz(note: high.note, bend: high.bend), 10000,
                       accuracy: bendStepAccuracy(10000))
    }

    func testInvalidFrequenciesAreWithheld() {
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: 0))
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: -440))
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: .nan))
        XCTAssertNil(PreviewNoteMIDI.noteAndBend(forHz: .infinity))
    }
}

/// The exact message bytes the encoder spells.
final class PreviewNoteMessageTests: XCTestCase {
    func testBendNoteOnAndNoteOffBytes() {
        // MIDI byte order: data1 LSB, data2 MSB.
        XCTAssertEqual(PreviewNoteMIDI.bendMessage(channel: 0, bend: 8192),
                       MIDIChannelVoiceMessage(status: 0xE0, controller: 0x00, value: 0x40))
        XCTAssertEqual(PreviewNoteMIDI.bendMessage(channel: 3, bend: 0),
                       MIDIChannelVoiceMessage(status: 0xE3, controller: 0, value: 0))
        XCTAssertEqual(PreviewNoteMIDI.bendMessage(channel: 0, bend: 16383),
                       MIDIChannelVoiceMessage(status: 0xE0, controller: 0x7F, value: 0x7F))
        XCTAssertEqual(PreviewNoteMIDI.noteOnMessage(channel: 0, note: 57),
                       MIDIChannelVoiceMessage(status: 0x90, controller: 57, value: 127),
                       "preview note-ons carry velocity 127")
        XCTAssertEqual(PreviewNoteMIDI.noteOffMessage(channel: 0, note: 57),
                       MIDIChannelVoiceMessage(status: 0x80, controller: 57, value: 0))
        XCTAssertEqual(PreviewNoteMIDI.channel, 0, "the fixed preview output channel is MIDI channel 1")
        XCTAssertEqual(PreviewNoteMIDI.centerBend, 8192)
    }
}
