/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Body-change continuity: an actual gender/age parameter or body-mix
 * change must never leave a sounding voice silent while VoiceState
 * still believes it plays. Morph-preserving engines keep the phoneme
 * across the change; engines that stop it get the very same sounding
 * phoneme restarted immediately (the legacy fallback). Same-value writes
 * are pure no-ops. Every assertion below holds on both kinds of
 * engine: it checks the outcome — still started, still the sounding
 * phoneme (after a mid-note selection change, the NEW one — the voice
 * transitions to it), pitch/amplitude/identity/preview retained, finite
 * nonzero audio — never the mechanism.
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

    /// Whether the linked engine preserves the active phoneme across an
    /// actual body change (the seamless morph), measured once on a
    /// private probe instance. The outcome assertions in this file hold
    /// on both kinds of engine; the change-block continuity assertions —
    /// the seamless morph's own guarantee — are applied only when the
    /// new path is available, and a legacy engine's restart fallback is
    /// tolerated instead.
    private static let linkedEnginePreservesPhoneme: Bool = {
        let probe = ChimeraRenderEngine()
        guard probe.allocateRenderResources(sampleRate: 44100, maximumFrames: 256),
              chimera_start(probe.engine!, "AA") == CHIMERA_OK,
              chimera_is_started(probe.engine!) != 0 else {
            probe.deallocateRenderResources()
            return false
        }
        defer { probe.deallocateRenderResources() }
        let target: Float = chimera_get_parameter(probe.engine!, CHIMERA_PARAM_GENDER) < 0.5 ? 0.75 : 0.25
        _ = chimera_set_parameter(probe.engine!, CHIMERA_PARAM_GENDER, target)
        return chimera_is_started(probe.engine!) != 0
    }()

    func testSustainedNoteSurvivesGenderAutomation() {
        _ = render(midi: [noteOn(60)])
        _ = render(frames: 4096) // develop the sustained vowel
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa, "the note sounds the selected .aa")

        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.7))
        XCTAssertEqual(engine.mirroredSlot(0), 0.7, "the optimistic target is visible before the render")

        let during = render(frames: 1024) // the block that applies the change
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0.7)
        XCTAssertTrue(engine.mirroredSelection().isStarted,
                      "still sounding after the change (preserved, or restarted if the engine stops it)")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 60),
                       "the note identity is retained")
        XCTAssertEqual(engine.voice.soundingPhoneme, .aa)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the explicit note pitch survives the body change")
        // The seamless-morph contract when the engine provides it: the
        // change block itself stays continuous (an unnecessary restart
        // would re-onset and dip); a legacy engine's restart fallback is
        // tolerated by the outcome assertions above instead.
        if Self.linkedEnginePreservesPhoneme {
            XCTAssertGreaterThanOrEqual(Signal.rms(during, range: 0..<256), 0.5 * beforeRMS,
                                        "a preserving engine is never retriggered by the adapter")
        }

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001,
                              "the sustained note keeps producing finite nonzero audio")
    }

    func testSustainedNoteSurvivesBodyMixCommand() {
        _ = render(midi: [noteOn(62)])
        _ = render(frames: 4096)
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)
        XCTAssertTrue(engine.mirroredSelection().isStarted)

        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.8, age: 0.4))
        XCTAssertEqual(engine.mirroredSlot(0), 0.8)
        XCTAssertEqual(engine.mirroredSlot(1), 0.4)

        let during = render(frames: 1024)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0.8)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0.4)
        XCTAssertTrue(engine.mirroredSelection().isStarted,
                      "still sounding after the atomic mix change")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 62))
        if Self.linkedEnginePreservesPhoneme {
            XCTAssertGreaterThanOrEqual(Signal.rms(during, range: 0..<256), 0.5 * beforeRMS,
                                        "a preserving engine is never retriggered by the adapter")
        }

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001)
    }

    func testMidNoteSelectionTransitionsAndBodyMorphRetargetsTheNewPhoneme() {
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

        // The body change preserves/restarts the sounding phoneme — now
        // the NEW one (.iy), not the original .aa.
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_AGE, value: 0.6))
        _ = render(frames: 1024)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0.6)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy,
                       "the subsequent body morph retargets the NEW phoneme")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.audibleIdentity, identity, "the note identity survives both changes")
        XCTAssertEqual(chimera_get_pitch(engine.engine!), Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the explicit note pitch survives both changes")
        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.0005)
    }

    func testSameValueWritesDoNotRetrigger() {
        _ = render(midi: [noteOn(69)])
        _ = render(frames: 4096) // develop the sustained vowel
        let before = render(frames: 2048)
        let beforeRMS = Signal.rms(before)
        XCTAssertGreaterThan(beforeRMS, 0.002)

        // A same-value GENDER write is a pure no-op: the sustained voice
        // continues seamlessly, without the near-silent onset dip a
        // wipe-and-restart would leave at the block head.
        let gender = chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: gender))
        let same = render(frames: 2048)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), gender)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThanOrEqual(Signal.rms(same, range: 0..<256), 0.5 * beforeRMS,
                                    "the sustained voice is continuous across the no-op write")

        // The same through the atomic body-mix command.
        let age = chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE)
        XCTAssertTrue(engine.enqueueBodyMix(gender: gender, age: age))
        let sameMix = render(frames: 2048)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertGreaterThanOrEqual(Signal.rms(sameMix, range: 0..<256), 0.5 * beforeRMS,
                                    "a no-op body mix leaves the voice continuous too")
    }

    func testPreviewSurvivesBodyMixChange() {
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 300))
        _ = render(frames: 2048)
        XCTAssertTrue(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), 300, accuracy: 0.01)

        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.9, age: 0.1))
        _ = render(frames: 1024)
        XCTAssertTrue(engine.voice.previewActive, "the preview state survives the body change")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(chimera_get_pitch(engine.engine!), 300, accuracy: 0.01,
                       "the explicit preview pitch is preserved")
        XCTAssertEqual(engine.voice.soundingPhoneme, .iy)

        let after = render(frames: 4096)
        XCTAssertTrue(Signal.allFinite(after))
        XCTAssertGreaterThan(Signal.rms(after), 0.001)
    }

    func testPreservedVoiceStillStopsOnNoteOff() {
        _ = render(midi: [noteOn(60)])
        _ = render(frames: 1024)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.5))
        _ = render(frames: 512)
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        _ = render(midi: [noteOff(60)])
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted,
                       "the preserved voice stops normally on note-off")
    }

    func testLifecycleRestoreDoesNotRestartWhenNoPhonemeIsActive() {
        // A pre-allocation gender target: the first allocation restores it
        // into the fresh, silent engine without attempting any phoneme.
        let fresh = ChimeraRenderEngine()
        XCTAssertTrue(fresh.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.6))
        XCTAssertTrue(fresh.allocateRenderResources(sampleRate: 44100, maximumFrames: 1024))
        XCTAssertEqual(chimera_get_parameter(fresh.engine!, CHIMERA_PARAM_GENDER), 0.6)
        XCTAssertFalse(fresh.mirroredSelection().isStarted, "the restore started nothing")
        fresh.deallocateRenderResources()
    }
}
