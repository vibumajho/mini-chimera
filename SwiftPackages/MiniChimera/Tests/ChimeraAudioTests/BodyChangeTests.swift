/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Body-write dormancy: the engine's body is FIXED MALE, and the
 * adapter's central clamp normalizes every finite GENDER/AGE value to 0
 * on every producer path. An inert body write — an immediate parameter
 * write, the atomic body-mix command, a pre-allocation patch target —
 * must therefore land as the fixed-male zeros everywhere (engine state
 * and optimistic mirrors) and must never disturb a sounding voice: no
 * re-seat, no restart, no re-onset, pitch/amplitude/identity/preview
 * retained, finite nonzero audio throughout, and the voice lifecycle
 * (note-off stops it normally) uninterrupted. Non-finite body values
 * keep failing their producers (covered in OptimisticMirrorTests and
 * MIDINoteAndPreviewTests); the morphing-era probes and real-morph
 * assertions are gone with the behavior they measured.
 */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

final class BodyChangeTests: XCTestCase {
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

    /// One block with the given MIDI events at offset 0.
    @discardableResult
    private func render(midi: [(status: UInt8, d1: UInt8, d2: UInt8)] = [],
                        frames: Int = 1024) -> [Float] {
        let specs = midi.map { EventSpec.midi(time, status: $0.status, d1: $0.d1, d2: $0.d2) }
        let list = buildEventList(specs)
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                    events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    private func noteOn(_ n: UInt8, channel: UInt8 = 0, velocity: UInt8 = 100) -> (UInt8, UInt8, UInt8) {
        (MIDI.noteOn(channel: channel, note: n, velocity: velocity), n, velocity)
    }

    private func noteOff(_ n: UInt8, channel: UInt8 = 0) -> (UInt8, UInt8, UInt8) {
        (MIDI.noteOff(channel: channel), n, 0)
    }

    func testInertGenderWriteNormalizesToZeroAndLeavesTheVoiceUntouched() {
        _ = render(midi: [noteOn(60)])
        _ = render(frames: 4096) // develop the sustained vowel
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa, "the note sounds the selected .aa")

        // Any finite value is accepted (so callers cannot distinguish the
        // dormant control by its result) and normalizes to the fixed-male
        // 0 immediately, before any render.
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.7))
        XCTAssertEqual(engine.mirroredSlot(0), 0, "the optimistic target is the fixed-male 0")

        let during = render(frames: 1024) // the block that consumes the command
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertTrue(engine.mirroredSelection().isStarted,
                      "still sounding after the inert write")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60),
                       "the note identity is retained")
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the explicit note pitch survives the inert write")
        // Nothing applies at all, so the change block stays continuous (a
        // restart would re-onset and dip).
        XCTAssertGreaterThanOrEqual(Signal.rms(during, range: 0..<256), 0.5 * beforeRMS,
                                    "the sustained voice is never retriggered by an inert write")

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001,
                              "the sustained note keeps producing finite nonzero audio")
    }

    func testInertBodyMixCommandNormalizesToZeroAndLeavesTheVoiceUntouched() {
        _ = render(midi: [noteOn(62)])
        _ = render(frames: 4096)
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        XCTAssertTrue(engine.mirroredSelection().isStarted)

        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.8, age: 0.4))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)

        let during = render(frames: 1024)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0)
        XCTAssertTrue(engine.mirroredSelection().isStarted,
                      "still sounding after the inert atomic mix command")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 62))
        XCTAssertGreaterThanOrEqual(Signal.rms(during, range: 0..<256), 0.5 * beforeRMS,
                                    "the atomic mix command disturbs nothing")

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001)
    }

    func testMidNoteSelectionThenInertBodyWriteKeepsTheTransitionedPhoneme() {
        _ = render(midi: [noteOn(60)]) // sounds the default selection, .aa
        _ = render(frames: 2048)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        let identity = VoiceState.identity(channel: 0, note: 60)

        // A selection change while the voice sounds transitions the
        // sounding phoneme to the NEW one, in place.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.iy))
        _ = render(frames: 256)
        XCTAssertEqual(engine.selected, .iy)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy,
                       "the sounding voice co-articulated to the new selection")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, identity)

        // The inert body write lands as the fixed-male 0 and changes
        // nothing about the sounding voice — which keeps sounding the
        // transitioned phoneme (.iy).
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_AGE, value: 0.6))
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        _ = render(frames: 1024)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy,
                       "the inert write leaves the transitioned phoneme sounding")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, identity, "the note identity survives both changes")
        XCTAssertEqual(chimera_get_pitch(engine.engine!), Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the explicit note pitch survives both changes")
        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.0005)
    }

    func testRepeatedInertWritesKeepTheVoiceContinuous() {
        _ = render(midi: [noteOn(69)])
        _ = render(frames: 4096) // develop the sustained vowel
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)

        // Every body write is effectively same-value (the fixed-male 0
        // the engine already holds): the sustained voice continues
        // seamlessly across a run of them, without the near-silent onset
        // dip a wipe-and-restart would leave at the block head.
        let gender = chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER)
        XCTAssertEqual(gender, 0)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: gender))
        let same = render(frames: 2048)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), gender)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThanOrEqual(Signal.rms(same, range: 0..<256), 0.5 * beforeRMS,
                                    "the sustained voice is continuous across the no-op write")

        // The same through the atomic body-mix command, and with values
        // that used to clamp before normalizing.
        XCTAssertTrue(engine.enqueueBodyMix(gender: 2.0, age: -1.0))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        let sameMix = render(frames: 2048)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThanOrEqual(Signal.rms(sameMix, range: 0..<256), 0.5 * beforeRMS,
                                    "a body-mix write leaves the voice continuous too")
    }

    func testPreviewSurvivesInertBodyMixWrite() {
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 300))
        _ = render(frames: 2048)
        XCTAssertTrue(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), 300, accuracy: 0.01)

        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.9, age: 0.1))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        _ = render(frames: 1024)
        XCTAssertTrue(engine.voice.previewActive, "the preview state survives the inert write")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), 300, accuracy: 0.01,
                       "the explicit preview pitch is preserved")
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001)
    }

    func testVoiceStillStopsOnNoteOffAfterAnInertBodyWrite() {
        _ = render(midi: [noteOn(60)])
        _ = render(frames: 1024)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.5))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        _ = render(frames: 512)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        _ = render(midi: [noteOff(60)])
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted,
                       "the voice stops normally on note-off after an inert body write")
    }

    func testPreAllocationBodyTargetRestoresNormalizedToZero() {
        // A pre-allocation gender target: accepted (so producers cannot be
        // distinguished by result) and normalized to 0 before it reaches
        // the mirror or the first allocation's patch restore; the fresh,
        // silent engine already holds the fixed-male 0, so the restore is
        // a same-value skip and starts nothing.
        let fresh = ChimeraRenderEngine()
        XCTAssertTrue(fresh.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.6))
        XCTAssertEqual(fresh.mirroredSlot(0), 0)
        XCTAssertTrue(fresh.allocateRenderResources(sampleRate: 44100, maximumFrames: 1024))
        XCTAssertEqual(chimera_get_parameter(fresh.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertFalse(fresh.mirroredSelection().isStarted, "the restore started nothing")
        fresh.deallocateRenderResources()
    }
}
