/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The monophonic instrument: note stack, pitch bend, sustain, panic and
/// the 16 pronunciation decoders. Tests read internal state through
/// `@testable` as the render thread (the test thread drives every render).
final class MIDINoteTests: XCTestCase {
    private var engine: ChimeraRenderEngine!
    private var time: AUEventSampleTime = 0

    override func setUp() {
        super.setUp()
        engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 4096))
        time = 0
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    /// Renders one block with the given MIDI events at the given offsets.
    private func render(midiAt offsets: [(offset: Int, status: UInt8, d1: UInt8, d2: UInt8)] = [],
                         frames: Int = 1024) -> [Float] {
        let specs = offsets.map {
            EventSpec.midi(time + AUEventSampleTime($0.offset), status: $0.status, d1: $0.d1, d2: $0.d2)
        }
        let list = buildEventList(specs)
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                   events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    private func note(_ n: UInt8, channel: UInt8 = 0, velocity: UInt8 = 100) -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (0, MIDI.noteOn(channel: channel, note: n, velocity: velocity), n, velocity)
    }

    private func off(_ n: UInt8, channel: UInt8 = 0) -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (0, MIDI.noteOff(channel: channel), n, 0)
    }

    private func cc(_ controller: UInt8, _ value: UInt8, channel: UInt8 = 0) -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (0, MIDI.control(channel: channel), controller, value)
    }

    /// A pitch-bend event for a raw 14-bit value, MIDI byte order
    /// (data1 = LSB, data2 = MSB).
    private func bendEvent(_ raw: UInt16, channel: UInt8) -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (0, MIDI.bend(channel: channel), UInt8(raw & 0x7F), UInt8(raw >> 7))
    }

    /// The pitch the raw bend implies for a 440 Hz note.
    private func bentPitch(_ raw: UInt16) -> Double {
        440.0 * pow(2.0, (Double(raw) - 8192.0) * (2.0 / 12.0) / 8192.0)
    }

    private var enginePitch: Float { chimera_get_pitch(engine.engine!) }

    func testLastNotePriorityAndResume() {
        // A on, B on (B wins), B off -> A resumes, A off -> release.
        var samples = render(midiAt: [note(60)])
        samples = render(midiAt: [note(64)])
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 64))
        samples = render(midiAt: [off(64)])
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60),
                      "releasing the current note resumes the most recent remaining one")
        XCTAssertTrue(engine.mirroredSelection().isStarted, "the resumed note is sounding")
        samples = render(midiAt: [off(60)])
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        _ = samples
    }

    func testSameKeyRetriggerMovesToTop() {
        _ = render(midiAt: [note(60), note(64)])
        _ = render(midiAt: [note(60)]) // retrigger: 60 moves to the top
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        // Releasing 64 (not on top anymore) changes nothing audible.
        _ = render(midiAt: [off(64)])
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        _ = render(midiAt: [off(60)])
        XCTAssertNil(engine.voice.audibleIdentity)
    }

    func testVelocityZeroNoteOnIsNoteOff() {
        _ = render(midiAt: [note(60)])
        _ = render(midiAt: [(0, MIDI.noteOn(channel: 0, note: 60, velocity: 0), 60, 0)])
        XCTAssertNil(engine.voice.audibleIdentity, "velocity 0 means note-off")
        XCTAssertFalse(engine.mirroredSelection().isStarted)
    }

    func testUnknownNoteOffIsIgnored() {
        _ = render(midiAt: [note(60)])
        _ = render(midiAt: [off(61)])
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertTrue(engine.mirroredSelection().isStarted)
    }

    func testNoteNumberSetsPitchAndHighNotesClamp() {
        XCTAssertEqual(Fixture.noteHz(69), 440, accuracy: 1e-9)
        _ = render(midiAt: [note(69)])
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01)
        // Note 127 exceeds the engine's pitch ceiling and clamps.
        _ = render(midiAt: [note(127)])
        XCTAssertEqual(enginePitch, 10000, accuracy: 0.01)
        _ = render(midiAt: [note(0)])
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(0)), accuracy: 0.01)
    }

    func testPitchBendTwoSemitonesPerChannel() {
        _ = render(midiAt: [note(69), bendEvent(16383, channel: 0)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05,
                       "raw 16383 is one step short of the full +2 semitones")
        XCTAssertLessThan(Double(enginePitch), 440 * pow(2, 2.0 / 12.0))
        // Bend on channel 1 leaves the channel 0 note untouched.
        _ = render(midiAt: [bendEvent(16383, channel: 1)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05)
        // A note on the bent channel starts at its bent pitch.
        _ = render(midiAt: [note(69, channel: 1)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05,
                       "retrigger uses that channel's bend")
        // Full-down bend on channel 1 moves only the channel 1 note.
        _ = render(midiAt: [bendEvent(0, channel: 1)])
        XCTAssertEqual(Double(enginePitch), bentPitch(0), accuracy: 0.05)
        XCTAssertEqual(Double(enginePitch), 440 * pow(2, -2.0 / 12.0), accuracy: 0.05,
                       "raw 0 is exactly -2 semitones")
        // Releasing the channel 1 note resumes the still-held channel 0
        // note, which carries its own channel's bend.
        _ = render(midiAt: [off(69, channel: 1)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05,
                       "the resumed channel 0 note sounds at channel 0's bend")
        _ = render(midiAt: [off(69, channel: 0)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05,
                       "the pitch is retained through the release")
    }

    func testSustainPedalHoldsAndReleases() {
        _ = render(midiAt: [note(60)])
        _ = render(midiAt: [cc(64, 127)])
        _ = render(midiAt: [off(60)])
        XCTAssertTrue(engine.mirroredSelection().isStarted, "the pedal sustains the released note")
        XCTAssertEqual(engine.voice.state(of: VoiceState.identity(channel: 0, note: 60)), .sustained)
        // Pedal up: the sustained note leaves and the voice releases.
        _ = render(midiAt: [cc(64, 0)])
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
    }

    func testPedalUpResumesOlderHeldNote() {
        _ = render(midiAt: [note(60)])
        _ = render(midiAt: [note(64)])
        _ = render(midiAt: [cc(64, 127)])
        _ = render(midiAt: [off(64)]) // sustained, stays on top
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 64))
        _ = render(midiAt: [cc(64, 0)]) // 64 leaves; 60 is still held -> resumes
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertTrue(engine.mirroredSelection().isStarted)
    }

    func testAllNotesOffSustainsUnderThePedal() {
        _ = render(midiAt: [note(60), note(64)])
        _ = render(midiAt: [cc(64, 127)])
        _ = render(midiAt: [cc(123, 0)])
        XCTAssertTrue(engine.mirroredSelection().isStarted, "CC123 parks under the held pedal")
        _ = render(midiAt: [cc(64, 0)])
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        XCTAssertNil(engine.voice.audibleIdentity)
    }

    func testAllSoundOffClearsEverythingAndResets() {
        _ = render(midiAt: [note(60), note(64, channel: 5)])
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 300))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertTrue(engine.voice.previewActive)
        _ = render(midiAt: [cc(120, 0, channel: 3)])
        XCTAssertFalse(engine.mirroredSelection().isStarted, "the voice is gone")
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertTrue(engine.voice.topIdentity() == nil, "every note left")
        XCTAssertEqual(engine.amplitude, 1)
    }

    func testResetControllersClearsBendSustainAndAppliesPitch() {
        _ = render(midiAt: [note(69), bendEvent(16128, channel: 0)])
        XCTAssertEqual(Double(enginePitch), bentPitch(16128), accuracy: 0.05)
        _ = render(midiAt: [cc(121, 0)])
        XCTAssertEqual(enginePitch, 440, accuracy: 0.05, "CC121 re-applies the current pitch")
        XCTAssertEqual(engine.voice.bends[0], 8192)
        XCTAssertFalse(engine.voice.sustainDown[0])
    }

    func testSixteenIndependentDecoders() {
        // A complete selection on channel 5 selects the phoneme.
        let stream = Fixture.nrpnStream(for: .iy, channel: 5)
        let events = stream.map { (offset: 0, status: $0.0, d1: $0.1, d2: $0.2) }
        _ = render(midiAt: events)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // A dangling half-selection with a dictionary on channel 0 does
        // not affect channel 5's decoder.
        _ = render(midiAt: [(0, MIDI.control(channel: 0), 99, 0),
                        (0, MIDI.control(channel: 0), 6, 127)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // Channel 5's decoder still works afterwards.
        let second = Fixture.nrpnStream(for: .uw, channel: 5)
        _ = render(midiAt: second.map { (offset: 0, status: $0.0, d1: $0.1, d2: $0.2) })
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.uw.rawValue))
    }

    /// Every one of the 16 channels selects through its own decoder; the
    /// engine-wide selection follows the last applied channel's phoneme.
    func testAllSixteenChannelsSelectThroughTheirOwnDecoders() {
        let phonemes = Pronunciation.allCases
        // Each channel's full exchange, all in one block.
        var events: [(offset: Int, status: UInt8, d1: UInt8, d2: UInt8)] = []
        var expected = Pronunciation.aa
        for channel: UInt8 in 0...15 {
            let phoneme = phonemes[(Int(channel) * 5 + 40) % phonemes.count]
            expected = phoneme
            for message in Fixture.nrpnStream(for: phoneme, channel: channel) {
                events.append((0, message.status, message.d1, message.d2))
            }
        }
        _ = render(midiAt: events, frames: 2048)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(expected.rawValue),
                       "the last channel's selection owns the engine-wide target")
        // An unknown dictionary on channel 2 is ignored by channel 2's
        // decoder and disturbs no other channel's state.
        let before = engine.mirroredSelection()
        _ = render(midiAt: [(0, MIDI.control(channel: 2), 6, 100),
                            (0, MIDI.control(channel: 2), 38, 100)])
        let after = engine.mirroredSelection()
        XCTAssertEqual(after.phonemeIndex, before.phonemeIndex)
        // Channel 15's decoder is live and independent: a fresh
        // selection there (no RPN Null) applies through it alone. The
        // transaction's four applying messages are indices 0...3.
        let reselect = Pronunciation.ey
        let reselectEvents = PronunciationNRPN.messages(for: reselect, channel: 15)[0..<4].map {
            (0, $0.status, $0.controller, $0.value)
        }
        _ = render(midiAt: reselectEvents)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(reselect.rawValue),
                       "channel 15's decoder still selects")
    }

    func testResetCommandClearsEverythingButThePatch() {
        _ = render(midiAt: [note(60), (0, MIDI.bend(channel: 3), 0x00, 0x7F)])
        XCTAssertTrue(engine.enqueueReset())
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertEqual(engine.voice.bends[3], 8192)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        // The patch survives the reset.
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 0)
    }

    func testCC123OnOtherChannelLeavesVoice() {
        _ = render(midiAt: [note(60, channel: 0)])
        _ = render(midiAt: [cc(123, 0, channel: 7)])
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertTrue(engine.mirroredSelection().isStarted, "CC123 is per channel")
    }
}

/// The pronunciation NRPN exchange: incoming selection never echoes, and
/// the explicit UI send emits exactly the six-message transaction at the
/// block timestamp.
final class NRPNEchoTests: XCTestCase {
    private var engine: ChimeraRenderEngine!
    private var time: AUEventSampleTime = 0

    override func setUp() {
        super.setUp()
        engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 2048))
        time = 0
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    /// Renders one block, feeding the raw MIDI stream at offset 0.
    private func renderMIDI(_ stream: [(status: UInt8, d1: UInt8, d2: UInt8)],
                            collector: CollectingEmitter? = nil,
                            frames: Int = 128) {
        let specs = stream.map { EventSpec.midi(time, status: $0.status, d1: $0.d1, d2: $0.d2) }
        let list = buildEventList(specs)
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                   events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
    }

    func testIncomingNRPNSelectsWithoutEcho() {
        let collector = CollectingEmitter()
        renderMIDI(Fixture.nrpnStream(for: .er, channel: 2), collector: collector)
        XCTAssertEqual(collector.count, 0, "incoming NRPN never echoes")
        let snapshot = engine.mirroredSelection()
        XCTAssertEqual(snapshot.phonemeIndex, UInt32(Pronunciation.er.rawValue))
        XCTAssertEqual(snapshot.generation, 1, "the first selection change bumps the generation")
        // The second identical selection is idempotent: no extra bump.
        renderMIDI(Fixture.nrpnStream(for: .er, channel: 2), collector: collector)
        XCTAssertEqual(engine.mirroredSelection().generation, 1)
        XCTAssertEqual(collector.count, 0)
    }

    func testUnknownDictionaryAndValueAreIgnored() {
        // An unknown dictionary ID or an unknown value in a known one
        // does not select or deselect: the selection and the stored CC6
        // survive both. IY: IPA dictionary value 11 (raw index 10 + 1).
        renderMIDI([(0xB0, 99, 0), (0xB0, 98, 0), (0xB0, 6, 127), (0xB0, 38, 11)])
        let before = engine.mirroredSelection()
        XCTAssertEqual(before.phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // 100 is beyond the shifted IPA row values: ignored, dictionary
        // retained.
        renderMIDI([(0xB0, 38, 100)])
        let after = engine.mirroredSelection()
        XCTAssertEqual(after.phonemeIndex, before.phonemeIndex)
        XCTAssertEqual(after.generation, before.generation)
        // The still-active selection keeps applying: the stored
        // dictionary serves IY's value again.
        renderMIDI([(0xB0, 38, 11)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // The IPA dictionary's unused zero (0) is a no-op on replay:
        // it never selects row 0 and never disturbs the selection.
        renderMIDI([(0xB0, 38, 0)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex,
                       UInt32(Pronunciation.iy.rawValue), "the unused zero selects nothing")
        XCTAssertEqual(engine.mirroredSelection().generation,
                       after.generation, "and bumps no mirror generation")
        // An unknown dictionary (0) replayed under the still-stored
        // selection: CC6 = 0 replaces the stored dictionary with the
        // unknown 0, and CC38 = 0 is ignored.
        renderMIDI([(0xB0, 6, 0), (0xB0, 38, 0)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex,
                       UInt32(Pronunciation.iy.rawValue), "dictionary 0 / value 0 is a no-op")
        // A newer CC6 with an unknown dictionary (75) replaces the stored
        // one: its CC38s select nothing, and neither rolls back.
        renderMIDI([(0xB0, 6, 75), (0xB0, 38, 11)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // A known dictionary restores decoding — the ARPAbet one carries
        // IY's original one-letter byte 'i' (105).
        renderMIDI([(0xB0, 6, 76), (0xB0, 38, UInt8(ascii: "i"))])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
    }

    func testUISelectEmitsExactlySixAtBlockTimestamp() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw, emitMIDI: true, channel: 3))
        let blockTimestamp: AUEventSampleTime = 44000
        time = blockTimestamp
        let result = Driver.render(engine, frames: 256, timestamp: &time, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(collector.count, 6,
                       "exactly one six-message emission")
        XCTAssertEqual(collector.entries.map(\.message), PronunciationNRPN.messages(for: .uw, channel: 3))
        XCTAssertTrue(collector.entries.allSatisfy { $0.sampleTime == blockTimestamp },
                      "emitted at the current block timestamp")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.uw.rawValue))
    }

    func testUISelectWithoutEmitterStillApplies() {
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.ao, emitMIDI: true, channel: 0))
        let result = Driver.render(engine, frames: 128, timestamp: &time, midiCollector: nil)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.ao.rawValue))
    }

    /// Replaying the kernel's own emitted stream back into the engine is
    /// safe: the unused zero value and unknown dictionaries are no-ops —
    /// never selecting AA, never bumping the mirror — and only valid
    /// transactions select.
    func testReplayedEmissionAppliesExactlyItsSelections() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw, emitMIDI: true, channel: 0))
        _ = Driver.render(engine, frames: 256, timestamp: &time, midiCollector: collector)
        XCTAssertEqual(collector.count, 6)
        let emitted = collector.entries.map { entry in
            (status: entry.message.status, d1: entry.message.controller, d2: entry.message.value)
        }

        // Replay the exact recorded stream: it selects UW exactly once,
        // one generation bump, and nothing sounds mid-way (a selection
        // never emits).
        let replay = CollectingEmitter()
        renderMIDI(emitted, collector: replay)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.uw.rawValue))
        XCTAssertEqual(engine.mirroredSelection().generation, 1)
        XCTAssertEqual(replay.count, 0, "a replayed stream never echoes")
        // The AAA hazard: a lone unknown-dictionary payload or an unused
        // zero CC38 can never move the selection to row 0.
        let before = engine.mirroredSelection()
        renderMIDI([(0xB0, 99, 0), (0xB0, 98, 0), (0xB0, 6, 0), (0xB0, 38, 0)])
        renderMIDI([(0xB0, 38, 0)])
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex,
                       before.phonemeIndex, "dictionary 0 / value 0 never selects AA")
        XCTAssertEqual(engine.mirroredSelection().generation, before.generation)
    }

    func testHostParameterSelectionNeverEmits() {
        let collector = CollectingEmitter()
        let list = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciation, value: AUValue(Pronunciation.ey.rawValue)),
        ])
        defer { freeEventList(list) }
        _ = Driver.render(engine, frames: 128, timestamp: &time,
                          events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(collector.count, 0)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.ey.rawValue))
        // Idempotent through the parameter path too.
        _ = Driver.render(engine, frames: 128, timestamp: &time,
                          events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(engine.mirroredSelection().generation, 1)
    }
}

/// The UI preview path: hold-to-sound, the note stack underneath it, and
/// the manual preview pitch.
final class PreviewTests: XCTestCase {
    private var engine: ChimeraRenderEngine!
    private var time: AUEventSampleTime = 0

    override func setUp() {
        super.setUp()
        engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 4096))
        time = 0
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    private func drain(frames: Int = 256, collector: CollectingEmitter? = nil) -> [Float] {
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                   midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    private func midiNoteOn(_ n: UInt8, channel: UInt8 = 0, velocity: UInt8 = 90) {
        let list = buildEventList([
            .midi(time, status: MIDI.noteOn(channel: channel, note: n, velocity: velocity), d1: n, d2: velocity),
        ])
        defer { freeEventList(list) }
        _ = Driver.render(engine, frames: 128, timestamp: &time, events: list.map { UnsafePointer($0) })
    }

    private var enginePitch: Float { chimera_get_pitch(engine.engine!) }

    func testPreviewSoundsAndStops() {
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 200))
        let samples = drain(frames: 1024)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThan(Signal.rms(samples, range: 256..<1000), 0.002)
        XCTAssertTrue(engine.enqueuePreviewStop())
        let tail = drain(frames: 1024)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        _ = tail
    }

    func testPreviewKeepsTheNoteStackAndResumes() {
        midiNoteOn(60) // audible
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain()
        XCTAssertTrue(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.topIdentity(), VoiceState.identity(channel: 0, note: 60),
                       "the stack is retained under the preview")
        // Preview stop resumes the held note.
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain()
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the resumed note owns the pitch again")
    }

    func testHostNoteOnCancelsPreviewAndTakesOver() {
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain()
        XCTAssertTrue(engine.voice.previewActive)
        midiNoteOn(69) // host note-on cancels the preview
        drain()
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01, "MIDI notes own the active pitch")
        // A late preview stop must not stop the host note.
        XCTAssertTrue(engine.enqueuePreviewStop())
        let samples = drain(frames: 512)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThan(Signal.rms(samples, range: 64..<512), 0.002)
    }

    func testNoteOffDuringPreviewOnlyUpdatesTheStack() {
        midiNoteOn(60)
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain()
        XCTAssertTrue(engine.voice.previewActive)
        // The note-off for the parked note arrives while previewing.
        let list = buildEventList([
            .midi(time, status: MIDI.noteOff(channel: 0), d1: 60, d2: 0),
        ])
        defer { freeEventList(list) }
        _ = Driver.render(engine, frames: 256, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertTrue(engine.voice.previewActive, "the preview keeps sounding")
        XCTAssertNil(engine.voice.topIdentity(), "the stack updated silently")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        // Preview stop with an empty stack stops the voice.
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain()
        XCTAssertFalse(engine.mirroredSelection().isStarted)
    }

    func testManualPitchAffectsPreviewOnly() {
        // A stored manual pitch never reaches the engine's note pitch, and
        // while a voice sounds it never replaces the actual pitch in the
        // mirror either.
        XCTAssertTrue(engine.enqueueManualPitch(hz: 330))
        drain()
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 330,
                       "an idle edit is mirrored immediately and survives the render")
        midiNoteOn(69)
        drain()
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01, "the manual pitch does not touch notes")
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 440, accuracy: 0.01,
                       "the sounding note owns the pitch mirror")
        // An edit while the note sounds moves neither the engine nor the
        // display; only the stored preview target follows.
        XCTAssertTrue(engine.enqueueManualPitch(hz: 700))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 440, accuracy: 0.01,
                       "the producer leaves the mirror alone while a voice sounds")
        drain()
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 440, accuracy: 0.01,
                       "the actual note pitch stays displayed")
        XCTAssertEqual(engine.manualPitch, 700, accuracy: 0.01, "the edit became the stored preview target")
        // Preview uses the passed Hz, and manual pitch follows live.
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        drain()
        XCTAssertEqual(enginePitch, 220, accuracy: 0.01)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 220, accuracy: 0.01,
                       "the preview's pitch is published")
        XCTAssertTrue(engine.enqueueManualPitch(hz: 260))
        drain()
        XCTAssertEqual(enginePitch, 260, accuracy: 0.01)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 260, accuracy: 0.01,
                       "a live edit during the preview republishes the preview pitch")
        // After the preview, the note owns the pitch again — engine and
        // mirror both.
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain()
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 440, accuracy: 0.01,
                       "the resumed note's pitch is displayed, not the manual target")
        XCTAssertEqual(engine.manualPitch, 260, accuracy: 0.01, "the preview target is retained")
    }

    func testPreviewValidation() {
        XCTAssertFalse(engine.enqueuePreviewStart(.iy, hz: 0))
        XCTAssertFalse(engine.enqueuePreviewStart(.iy, hz: -5))
        XCTAssertFalse(engine.enqueuePreviewStart(.iy, hz: .nan))
        XCTAssertFalse(engine.enqueuePreviewStart(.iy, hz: 50000))
        XCTAssertFalse(engine.enqueueManualPitch(hz: 0))
        XCTAssertFalse(engine.enqueueSelectedPhoneme(.aa, emitMIDI: true, channel: 16))
        XCTAssertFalse(engine.enqueueBodyMix(gender: .nan, age: 0.5))
        XCTAssertFalse(engine.enqueueBodyMix(gender: 0.5, age: .infinity))
        XCTAssertEqual(engine.droppedCommandCount, 0, "refusals happen before the queue")
    }

    func testPreviewAmplitudeIsUnityOverAVelocityVoice() {
        midiNoteOn(60, velocity: 32)
        _ = drain(frames: 4096) // let the note develop past its onset
        let soft = drain(frames: 2048)
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = drain(frames: 4096) // the preview retriggers: develop again
        let loud = drain(frames: 2048)
        let softRMS = Signal.rms(soft, range: 0..<2048)
        let loudRMS = Signal.rms(loud, range: 0..<2048)
        XCTAssertGreaterThan(softRMS, 0.0005, "the soft note is audible and developed")
        XCTAssertEqual(loudRMS / softRMS, 127.0 / 32.0, accuracy: 0.25 * 127.0 / 32.0,
                       "the preview sounds at unity over the 32/127 note")
    }
}
