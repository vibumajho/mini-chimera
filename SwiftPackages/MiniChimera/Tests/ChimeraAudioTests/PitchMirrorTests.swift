/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * The pitch mirror contract: slot 30 publishes the actual current engine
 * pitch — the sounding note's (bent) pitch, a resumed note's, the
 * preview's — and never degenerates into a permanently stored manual
 * preview target. The manual target stays a separate render-side preview
 * pitch; the producer mirrors it optimistically only while no voice is
 * started, and the render thread republishes `chimera_get_pitch` at the
 * end of every block while a voice sounds.
 */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

final class PitchMirrorTests: XCTestCase {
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

    private var mirrorPitch: Float { engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch) }
    private var enginePitch: Float { chimera_get_pitch(engine.engine!) }

    /// One block with the given MIDI events at offset 0.
    @discardableResult
    private func render(midi: [(status: UInt8, d1: UInt8, d2: UInt8)] = [],
                        frames: Int = 512) -> [Float] {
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

    /// The raw 16383 bend factor for a 440 Hz note.
    private func bentPitch(_ raw: UInt16) -> Double {
        440.0 * pow(2.0, (Double(raw) - 8192.0) * (2.0 / 12.0) / 8192.0)
    }

    func testNoteOnPublishesTheActualNotePitch() {
        // A pending manual preview target must not own the display: the
        // host note takes the mirror over with its actual pitch.
        XCTAssertTrue(engine.enqueueManualPitch(hz: 233))
        XCTAssertEqual(mirrorPitch, 233, "an idle edit mirrors optimistically, before any render")
        _ = render(frames: 128)
        XCTAssertEqual(mirrorPitch, 233, "a silent render leaves the pending target displayed")
        _ = render(midi: [noteOn(69)])
        XCTAssertEqual(enginePitch, 440, accuracy: 0.01)
        XCTAssertEqual(mirrorPitch, 440, accuracy: 0.01, "note-on 69 publishes the actual 440 Hz")
        // The manual target survives as the stored preview pitch only.
        XCTAssertEqual(engine.manualPitch, 233, accuracy: 0.01)
    }

    func testPerChannelBendMovesTheMirror() {
        _ = render(midi: [noteOn(69)])
        XCTAssertEqual(mirrorPitch, 440, accuracy: 0.01)
        // Full-up bend on the note's channel moves the actual pitch and
        // with it the mirror.
        _ = render(midi: [(MIDI.bend(channel: 0), 0x7F, 0x7F)])
        XCTAssertEqual(Double(mirrorPitch), bentPitch(16383), accuracy: 0.05)
        XCTAssertEqual(Double(enginePitch), bentPitch(16383), accuracy: 0.05)
        // A bend on another channel leaves the audible note (and the
        // mirror) untouched.
        _ = render(midi: [(MIDI.bend(channel: 3), 0x00, 0x00)])
        XCTAssertEqual(Double(mirrorPitch), bentPitch(16383), accuracy: 0.05)
    }

    func testManualEditDuringAHostNoteDoesNotReplaceTheActualPitch() {
        _ = render(midi: [noteOn(60)])
        XCTAssertEqual(mirrorPitch, Float(Fixture.noteHz(60)), accuracy: 0.01)
        XCTAssertTrue(engine.enqueueManualPitch(hz: 700))
        XCTAssertEqual(mirrorPitch, Float(Fixture.noteHz(60)), accuracy: 0.01,
                      "the producer does not mirror while a voice is started")
        _ = render(frames: 256)
        XCTAssertEqual(mirrorPitch, Float(Fixture.noteHz(60)), accuracy: 0.01,
                      "the actual note pitch stays displayed through the render")
        XCTAssertEqual(enginePitch, Float(Fixture.noteHz(60)), accuracy: 0.01,
                      "the engine pitch was never touched")
        XCTAssertEqual(engine.manualPitch, 700, accuracy: 0.01,
                      "the edit became the stored preview target only")
    }

    func testPreviewAndResumeMirrorTheActualPitch() {
        _ = render(midi: [noteOn(60, channel: 2)])
        XCTAssertEqual(mirrorPitch, Float(Fixture.noteHz(60)), accuracy: 0.01)
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        _ = render(frames: 256)
        XCTAssertEqual(mirrorPitch, 220, accuracy: 0.01, "the preview's pitch is published")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertTrue(engine.enqueuePreviewStop())
        _ = render(frames: 256)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 2, note: 60))
        XCTAssertEqual(mirrorPitch, Float(Fixture.noteHz(60)), accuracy: 0.01,
                       "the resumed note's pitch replaces the preview's in the mirror")
    }

    func testAfterNoteOffTheLastActualPitchRemainsDisplayed() {
        _ = render(midi: [noteOn(69)])
        XCTAssertEqual(mirrorPitch, 440, accuracy: 0.01)
        _ = render(midi: [noteOff(69)])
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        XCTAssertEqual(mirrorPitch, 440, accuracy: 0.01,
                       "the released note's last actual pitch remains displayed while silent")
    }
}
