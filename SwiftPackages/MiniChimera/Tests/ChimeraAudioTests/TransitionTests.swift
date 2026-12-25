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
