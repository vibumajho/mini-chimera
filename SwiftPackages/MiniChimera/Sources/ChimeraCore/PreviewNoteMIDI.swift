/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import Foundation

/*
 * The preview-note exchange: the MIDI output a host or virtual device
 * records when the UI's hold-to-sound preview plays. Pronunciation alone
 * uses NRPN (see `PronunciationNRPN`); preview notes are ordinary MIDI
 * notes whose exact microtonal pitch is carried by a 14-bit pitch bend
 * before every note-on. No sensitivity setup is sent: receivers use
 * their existing standard ±2-semitone Pitch Bend Sensitivity range.
 *
 * Wire behavior (per the recorded-protocol documentation):
 *   - channel 1 (the 0-based channel `channel`), note-on velocity 127;
 *   - every accepted preview start emits, in order, at the actual event
 *     time: the previewed phoneme's six-message NRPN snapshot (see
 *     `PronunciationNRPN`), then the pitch bend, then the note-on;
 *   - a normal release emits the note-off once, then the center bend.
 *
 * The microtonal conversion for the accepted (clamped) frequency `hz`:
 *
 *     midi = 69 + 12 * log2(hz / 440)
 *     note = clamp(round(midi), 0, 127)
 *     bend = round(8192 + (midi - note) * 4096), accepted only in 0...16383
 *
 * A frequency is representable in "note 0...127 ± 2 semitones" exactly
 * when that formula needs no bend clamping that would change the pitch:
 * below 440 * 2^(-71/12) Hz (midi < -2) and above midi 129 there is no
 * standards-correct note-plus-bend representation, and output is
 * withheld rather than recording a wrong pitch (`noteAndBend(forHz:)`
 * returns nil). Bend precision is one 14-bit step (~0.0244 cents);
 * rounding to the nearest step errs by at most approximately 0.0122
 * cents (half a step); no more precision is claimed.
 */

/// Encoder for the preview-note exchange (MIDI output side).
public enum PreviewNoteMIDI {
    /// The one preview-output channel: MIDI channel 1 (0-based 0).
    public static let channel: UInt8 = 0

    /// The preview note-on velocity.
    public static let velocity: UInt8 = 127

    /// The center pitch bend (no bend).
    public static let centerBend: UInt16 = 8192

    /// The nearest MIDI note and 14-bit pitch bend representing `hz`
    /// within note 0...127 ± 2 semitones, or `nil` when no
    /// standards-correct representation exists (the output is withheld
    /// rather than recording a wrong pitch). See the module comment for
    /// the exact conversion and boundary.
    public static func noteAndBend(forHz hz: Double) -> (note: UInt8, bend: UInt16)? {
        guard hz.isFinite, hz > 0 else { return nil }
        let midi = 69.0 + 12.0 * log2(hz / 440.0)
        guard midi.isFinite else { return nil }
        let note = min(max(Int(midi.rounded()), 0), 127)
        let rawBend = 8192.0 + (midi - Double(note)) * 4096.0
        let bend = Int(rawBend.rounded())
        // The bend range IS the ±2-semitone representation: a value the
        // clamp would move records a wrong pitch, so the frequency is
        // unrepresentable instead.
        guard bend >= 0, bend <= 16383 else { return nil }
        return (UInt8(note), UInt16(bend))
    }

    /// The pitch-bend message for a raw 14-bit value (MIDI byte order:
    /// data1 = LSB, data2 = MSB). `bend` must be 0...16383.
    public static func bendMessage(channel: UInt8, bend: UInt16) -> MIDIChannelVoiceMessage {
        precondition(channel <= 15, "MIDI channel must be 0...15")
        precondition(bend <= 16383, "pitch bend must be 0...16383")
        return MIDIChannelVoiceMessage(status: 0xE0 | channel,
                                       controller: UInt8(bend & 0x7F),
                                       value: UInt8((bend >> 7) & 0x7F))
    }

    /// The preview note-on message (velocity 127).
    public static func noteOnMessage(channel: UInt8, note: UInt8) -> MIDIChannelVoiceMessage {
        precondition(channel <= 15, "MIDI channel must be 0...15")
        precondition(note <= 127, "note must be 0...127")
        return MIDIChannelVoiceMessage(status: 0x90 | channel, controller: note, value: velocity)
    }

    /// The preview note-off message (velocity 0).
    public static func noteOffMessage(channel: UInt8, note: UInt8) -> MIDIChannelVoiceMessage {
        precondition(channel <= 15, "MIDI channel must be 0...15")
        precondition(note <= 127, "note must be 0...127")
        return MIDIChannelVoiceMessage(status: 0x80 | channel, controller: note, value: 0)
    }
}
