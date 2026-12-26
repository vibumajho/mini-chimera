/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Mid-note co-articulation: a selection change that lands while a voice
 * sounds transitions the sounding phoneme in place (`chimera_transition`)
 * at the event's sample offset. Pitch, amplitude, note identity, preview
 * state and the started state are preserved, the audio stays continuous
 * and finite, and `VoiceState.soundingPhoneme` follows the NEW phoneme,
 * which a subsequent inert body write leaves sounding (the body mix is
 * fixed male). While silent a selection keeps
 * arming the next voice start (the engine is never transitioned there),
 * and a same-value selection is a pure no-op. Every source transitions —
 * incoming NRPN, host parameter events, pronunciation ramps' ends and the
 * UI's queued selection — while only the UI's explicit send ever emits
 * the pronunciation NRPN back out.
 */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

final class TransitionTests: XCTestCase {
    private var engine: ChimeraRenderEngine!
    private var time: AUEventSampleTime = 0

    override func setUp() {
        super.setUp()
        engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 8192))
        time = 0
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    private var enginePitch: Float { chimera_get_pitch(engine.engine!) }

    /// One block with the given MIDI events at the given offsets.
    @discardableResult
    private func render(midiAt offsets: [(offset: Int, status: UInt8, d1: UInt8, d2: UInt8)] = [],
                        frames: Int = 1024,
                        collector: CollectingEmitter? = nil) -> [Float] {
        let specs = offsets.map {
            EventSpec.midi(time + AUEventSampleTime($0.offset), status: $0.status, d1: $0.d1, d2: $0.d2)
        }
        let list = buildEventList(specs)
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                   events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    /// The six-message pronunciation NRPN transaction for one phoneme,
    /// at one offset.
    private func nrpn(_ phoneme: Pronunciation, at offset: Int = 0, channel: UInt8 = 0)
        -> [(offset: Int, status: UInt8, d1: UInt8, d2: UInt8)] {
        Fixture.nrpnStream(for: phoneme, channel: channel).map { (offset, $0.status, $0.d1, $0.d2) }
    }

    private func noteOn(_ n: UInt8, at offset: Int = 0, channel: UInt8 = 0, velocity: UInt8 = 100)
        -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (offset, MIDI.noteOn(channel: channel, note: n, velocity: velocity), n, velocity)
    }

    private func noteOff(_ n: UInt8, at offset: Int = 0, channel: UInt8 = 0)
        -> (offset: Int, status: UInt8, d1: UInt8, d2: UInt8) {
        (offset, MIDI.noteOff(channel: channel), n, 0)
    }

    // MARK: NRPN mid-note transition

    func testNRPNMidNoteTransitionsRetainingPitchAmplitudeAndStartedState() {
        _ = render(midiAt: [noteOn(60)])
        _ = render(frames: 4096) // develop the sustained vowel (.aa)
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        XCTAssertEqual(engine.selected, .aa)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01)
        XCTAssertEqual(engine.amplitude, 100.0 / 127.0, accuracy: 1e-6)
        let identity = VoiceState.identity(channel: 0, note: 60)

        // The NRPN lands mid-block: everything before its offset still
        // sounds the old phoneme, the transition applies at the offset.
        let during = render(midiAt: nrpn(.iy, at: 512), frames: 1024)

        // The selection and the sounding phoneme both moved, once each.
        XCTAssertEqual(engine.selected, .iy)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy,
                       "the sounding voice co-articulated to the new phoneme")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        // Everything else is retained.
        XCTAssertTrue(engine.mirroredSelection().isStarted, "the started state is preserved")
        XCTAssertEqual(engine.voice.audibleIdentity, identity, "the note identity is untouched")
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01, "the pitch is untouched")
        XCTAssertEqual(engine.amplitude, 100.0 / 127.0, accuracy: 1e-6, "the amplitude is untouched")
        XCTAssertFalse(engine.voice.previewActive)
        // Continuity: the pre-offset segment still sounds the old phoneme
        // (nothing restarted at the block head), the block stays finite,
        // and the voice keeps sounding audibly afterwards.
        XCTAssertGreaterThanOrEqual(Signal.rms(during, range: 0..<512), 0.5 * beforeRMS,
                                    "nothing is restarted at the block head")
        XCTAssertTrue(Signal.allFinite(during))
        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.0005,
                             "the transitioned voice keeps producing finite audible audio")
    }

    func testNoteOffsAfterATransitionUseTheNewState() {
        _ = render(midiAt: [noteOn(60), noteOn(64, at: 512)])
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa, "note 64 started the selection at its time")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 64))

        // Transition the sounding voice mid-note to .iy.
        _ = render(midiAt: nrpn(.iy), frames: 256)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)
        XCTAssertTrue(engine.mirroredSelection().isStarted)

        // First note-off (64): the most recent remaining note (60)
        // resumes — as a retrigger it sounds the NEW selection.
        _ = render(midiAt: [noteOff(64)], frames: 256)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy, "the resumed note sounds the new selection")
        XCTAssertTrue(engine.mirroredSelection().isStarted)

        // Second note-off (60): the voice stops normally — the transition
        // preserved the started lifecycle, so the stack and the engine
        // agree all the way down.
        _ = render(midiAt: [noteOff(60)], frames: 256)
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
    }

    // MARK: host parameter and UI selection transitions

    func testHostParameterSelectionTransitionsWithoutEmitting() {
        let collector = CollectingEmitter()
        _ = render(midiAt: [noteOn(60)])
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)

        let list = buildEventList([
            .parameter(time + 256, address: ChimeraAudioAddress.pronunciation,
                       value: AUValue(Pronunciation.er.rawValue)),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 1024, timestamp: &time,
                                   events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(collector.count, 0, "host parameter automation never emits")

        XCTAssertEqual(engine.selected, .er)
        XCTAssertEqual(engine.voice.soundingPhoneme, .er, "the host parameter event transitioned the voice")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01)
        XCTAssertEqual(engine.mirroredSelection().generation, 1,
                       "the host-sourced change mirrors its selection generation bump")
    }

    func testUISelectionTransitionsWhileSoundingAndEmitsExactlyOnce() {
        let collector = CollectingEmitter()
        _ = render(midiAt: [noteOn(60)])
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)

        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw, emitMIDI: true, channel: 3))
        let blockTimestamp = time
        _ = render(frames: 1024, collector: collector)
        XCTAssertEqual(collector.count, 6,
                       "the explicit UI send emits exactly once (six messages)")
        XCTAssertEqual(collector.entries.map(\.message), PronunciationNRPN.messages(for: .uw, channel: 3))
        XCTAssertTrue(collector.entries.allSatisfy { $0.sampleTime == blockTimestamp },
                      "emitted at the current block timestamp")
        // The transaction carries the IPA dictionary and the shifted
        // value at its CC6/CC38.
        XCTAssertEqual(Array(collector.entries.map(\.message)[0..<6].map(\.value)),
                       [0, 0, 127, Pronunciation.uw.ipaValue, 127, 127],
                       "the transaction selects through the IPA dictionary")
        XCTAssertEqual(engine.selected, .uw)
        XCTAssertEqual(engine.voice.soundingPhoneme, .uw, "the UI selection transitioned the voice")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))

        // An incoming NRPN afterwards never echoes.
        let before = collector.count
        _ = render(midiAt: nrpn(.iy), frames: 256)
        XCTAssertEqual(collector.count, before, "incoming NRPN never echoes")
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)
    }

    // MARK: pronunciation ramp end

    func testPronunciationRampEndTransitionsWhileSounding() {
        _ = render(midiAt: [noteOn(60)])
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)

        // A ramp to .iy ending mid-block: nothing applies at its start or
        // while it runs; its end index selects (and transitions) at the
        // ramp's end.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciation,
                                               startValue: 0, endValue: AUValue(Pronunciation.iy.rawValue),
                                               durationInFrames: 512, offsetSampleFrame: 0))
        _ = render(frames: 256)
        XCTAssertEqual(engine.selected, .aa, "the ramp publishes nothing before its end")
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa, "the voice is untouched while the ramp runs")
        XCTAssertTrue(engine.mirroredSelection().isStarted)

        let end = render(frames: 512)
        XCTAssertEqual(engine.selected, .iy, "the ramp's end index selects at the ramp's end")
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy, "the ramp end transitioned the sounding voice")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01)
        XCTAssertTrue(Signal.allFinite(end))
    }

    // MARK: automation quantization (the Logic /p/ regression)

    /// The Logic reproduction, as a synthetic same-buffer analog: the
    /// project's pronunciation automation node leads its note-on by
    /// 9 ticks (~225 samples at 48 kHz) — longer than a 128-frame
    /// render call, so the pair cannot literally share one — and the
    /// events here are moved to frames 50/100 to do exactly that. As in
    /// the repro, a host ramp's slice can carry a fractional value for
    /// the node's integer. The canonical quantization must map the
    /// values immediately around 28 (the /p/ row) to /p/ itself at the
    /// event's offset, so the note in the same block starts /p/ — not
    /// the previous selection.
    func testSameBufferFractionalPronunciationBeforeNoteAt128Frames() {
        let p = Pronunciation.p
        XCTAssertEqual(p.rawValue, 28)
        let list = buildEventList([
            .parameter(time + 50, address: ChimeraAudioAddress.pronunciation,
                       value: AUValue(p.rawValue).nextDown),
            .midi(time + 100, status: MIDI.noteOn(channel: 0, note: 60, velocity: 100),
                  d1: 60, d2: 100),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 128, timestamp: &time,
                                   events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .p,
                       "the Float immediately below 28 quantizes to /p/ at its offset")
        XCTAssertEqual(engine.voice.soundingPhoneme, .p,
                       "the note-on 50 frames later in the same block starts /p/")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue))
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60))
    }

    /// A fractional render-list immediate quantizes at its offset (this
    /// path always rounded; it now clamps too), and a fractional
    /// render-list ramp end — the per-buffer slicing of a host
    /// automation ramp, silently dropped before — quantizes and selects
    /// at the ramp's end. The pronunciation ramp stays stepped: mid-ramp
    /// no row applies.
    func testRenderListFractionalImmediateAndRampEndQuantize() {
        // Fractional immediate: 27.6 selects /p/ at its offset.
        let immediateList = buildEventList([
            .parameter(time + 10, address: ChimeraAudioAddress.pronunciation, value: 27.6),
        ])
        defer { freeEventList(immediateList) }
        var result = Driver.render(engine, frames: 128, timestamp: &time,
                                   events: immediateList.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .p)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue))

        // Move back to a known different row in its own block.
        let zeroList = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciation, value: 0),
        ])
        defer { freeEventList(zeroList) }
        result = Driver.render(engine, frames: 64, timestamp: &time,
                               events: zeroList.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .aa)

        // The fractional ramp end (previously a silent drop): the
        // quantized row waits for the ramp's end — mid-ramp nothing
        // applies, at the end /p/ selects.
        let rampList = buildEventList([
            .ramp(time + 16, address: ChimeraAudioAddress.pronunciation, value: 27.6, ramp: 192),
        ])
        defer { freeEventList(rampList) }
        result = Driver.render(engine, frames: 128, timestamp: &time,
                               events: rampList.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .aa,
                       "the fractional ramp is stepped: mid-ramp no row has applied")

        result = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .p,
                       "the quantized end index selects at the ramp's end")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue))
    }

    /// A render-list immediate far outside the catalog clamps to the end
    /// rows (huge finite values never trap or get ignored).
    func testRenderListOutOfRangeImmediateClampsToTheEndRows() {
        let hugeList = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciation, value: 1e30),
        ])
        defer { freeEventList(hugeList) }
        var result = Driver.render(engine, frames: 64, timestamp: &time,
                                   events: hugeList.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, Pronunciation.allCases[98], "1e30 clamps to row 98")

        let tinyList = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciation, value: -1e30),
        ])
        defer { freeEventList(tinyList) }
        result = Driver.render(engine, frames: 64, timestamp: &time,
                               events: tinyList.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.selected, .aa, "-1e30 clamps to row 0")
    }

    // MARK: silent selection arms the next start

    func testSilentSelectionArmsTheNextNoteWithoutTransitioning() {
        // Silent selection: nothing sounds and the engine is not touched
        // (with no phoneme sounding a transition would BE a start); it
        // only arms the next voice start.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.iy))
        let silent = render(frames: 512)
        XCTAssertEqual(engine.selected, .iy)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        XCTAssertEqual(Signal.maxAbs(silent), 0, accuracy: 1e-9, "nothing sounds")
        XCTAssertNil(engine.voice.soundingPhoneme)

        // The next note-on sounds the armed selection.
        _ = render(midiAt: [noteOn(69)], frames: 4096)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThan(Signal.rms(render(frames: 2048)), 0.0005)
    }

    // MARK: same-value no-op

    func testSameValueSelectionWhileSoundingIsANoOp() {
        _ = render(midiAt: [noteOn(69)])
        _ = render(frames: 4096) // develop .aa
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        let generation = engine.mirroredSelection().generation

        // The same phoneme again, mid-note: no mirror traffic, no engine
        // call, no audible disturbance.
        let same = render(midiAt: nrpn(.aa, at: 256), frames: 1024)
        XCTAssertEqual(engine.mirroredSelection().generation, generation,
                       "a same-value selection bumps nothing")
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThanOrEqual(Signal.rms(same, range: 0..<256), 0.5 * beforeRMS,
                                    "the sustained voice is continuous across the no-op")
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(69)), accuracy: 0.01)
        XCTAssertEqual(engine.amplitude, 100.0 / 127.0, accuracy: 1e-6)
    }

    // MARK: inert body write after a mid-note transition

    func testTransitionedPhonemeKeepsSoundingThroughAnInertBodyMixWrite() {
        _ = render(midiAt: [noteOn(62)])
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)

        // Transition mid-note: the voice co-articulates to the NEW
        // phoneme in place.
        _ = render(midiAt: nrpn(.iy), frames: 256)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)

        // The body mix is fixed male: the atomic write normalizes to the
        // fixed-male zeros, changes nothing on the engine, and the
        // transitioned phoneme keeps sounding undisturbed.
        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.8, age: 0.4))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        let during = render(frames: 1024)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy,
                       "the transitioned phoneme keeps sounding through the inert write")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 62))
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(62)), accuracy: 0.01,
                       "the note pitch survives the inert write")
        XCTAssertTrue(Signal.allFinite(during))
        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.0005)
    }

    // MARK: preview state

    func testSelectionDuringAPreviewTransitionsThePreviewVoice() {
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = render(frames: 2048)
        XCTAssertTrue(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        XCTAssertEqual(enginePitch, 220, accuracy: 0.01)

        XCTAssertTrue(engine.enqueueSelectedPhoneme(.iy))
        let during = render(frames: 1024)
        XCTAssertTrue(engine.voice.previewActive, "the preview state is untouched")
        XCTAssertNil(engine.voice.audibleIdentity, "the preview still owns the audible voice")
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy, "the sounding preview voice transitions too")
        XCTAssertEqual(enginePitch, 220, accuracy: 0.01, "the preview pitch is untouched")
        XCTAssertEqual(engine.amplitude, 1, accuracy: 1e-6, "the preview amplitude is untouched")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertTrue(Signal.allFinite(during))
    }
}
