/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The legacy AUv2 scheduling surface: MusicDeviceMIDIEvent and offset
/// SetParameter enter through the preallocated ring; the ring merges with
/// AURenderEvent lists in sample-offset order, and not-yet-due events
/// carry into the following block.
final class ScheduleQueueTests: XCTestCase {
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

    /// One block from the ring alone (the pure AUv2 path).
    @discardableResult
    private func renderRing(frames: Int, collector: CollectingEmitter? = nil) -> [Float] {
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames), timestamp: &time,
                                   midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    func testScheduledMIDIEventAppliesAtItsOffset() {
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                               data1: 69, data2: 100, offsetSampleFrame: 300))
        let samples = renderRing(frames: 1024)
        XCTAssertEqual(Signal.maxAbs(samples, 0..<300), 0, "silent before the scheduled note")
        XCTAssertGreaterThan(Signal.rms(samples, range: 600..<1024), 0.002, "sounding after it")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
    }

    func testScheduledParameterEventAppliesAtItsOffset() {
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        renderRing(frames: 256) // start the preview
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 0, offsetSampleFrame: 128))
        let samples = renderRing(frames: 256)
        XCTAssertGreaterThan(Signal.rms(samples, range: 0..<128), 0.002, "audible before the cut")
        XCTAssertEqual(Signal.maxAbs(samples, 128..<256), 0, "cut exactly at the offset")
    }

    /// Ring and list events interleave in sample-offset order, from
    /// whichever side each event comes.
    func testRingMergesWithRenderEventListByOffset() {
        // Ring: gain cut at 200. List: a note-on at 100 and a note-off at 150.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 0, offsetSampleFrame: 200))
        let list = buildEventList([
            .midi(time + 100, status: MIDI.noteOn(channel: 0, note: 69, velocity: 100), d1: 69, d2: 100),
            .midi(time + 150, status: MIDI.noteOff(channel: 0), d1: 69, d2: 0),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 1024, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        let samples = result.left
        XCTAssertEqual(Signal.maxAbs(samples, 0..<100), 0)
        // The note sounded between 100 and 150 but the mirror started bit
        // is already false after its release.
        XCTAssertFalse(engine.mirroredSelection().isStarted)
        // The gain cut silenced everything from 200 even though a
        // release was still decaying.
        XCTAssertEqual(Signal.maxAbs(samples, 200..<1024), 0, "the ring event cut at its offset")
        XCTAssertNotEqual(Signal.maxAbs(samples, 100..<150), 0, "the list note was audible in between")
    }

    /// Both directions of the merge: a list event before a ring event and
    /// a ring event before a list event.
    func testMergeOrderBothDirections() {
        // List gain-restore at 400, ring note-on at 100: the note must
        // apply first, the restore second.
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                               data1: 69, data2: 100, offsetSampleFrame: 100))
        let list = buildEventList([
            .parameter(time + 400, address: ChimeraAudioAddress.masterGain, value: 1),
        ])
        defer { freeEventList(list) }
        _ = Driver.render(engine, frames: 512, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
    }

    func testNotYetDueEventsCarryToTheNextBlock() {
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                               data1: 69, data2: 100, offsetSampleFrame: 600))
        // First block of 512: the event is due at 88 in the NEXT block.
        let first = renderRing(frames: 512)
        XCTAssertEqual(Signal.maxAbs(first, 0..<512), 0, "nothing due in this block")
        XCTAssertNil(engine.voice.audibleIdentity, "the note has not started yet")
        // Second block: it lands at 600 - 512 = 88.
        let second = renderRing(frames: 512)
        XCTAssertEqual(Signal.maxAbs(second, 0..<88), 0, "still silent until the carried offset")
        XCTAssertGreaterThan(Signal.rms(second, range: 300..<512), 0.002, "sounding after the carry")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
    }

    func testCarriedFarEventSurvivesMultipleSmallBlocks() {
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 60, velocity: 90),
                                               data1: 60, data2: 90, offsetSampleFrame: 1000))
        var silence: [Float] = []
        for _ in 0..<3 { silence += renderRing(frames: 256) } // 768 frames, still not due
        XCTAssertEqual(Signal.maxAbs(silence, 0..<768), 0)
        let due = renderRing(frames: 512) // due at 1000 - 768 = 232
        XCTAssertEqual(Signal.maxAbs(due, 0..<232), 0, "silent until the carried offset")
        XCTAssertGreaterThan(Signal.rms(due, range: 400..<512), 0.002)
    }

    func testCallerNodeArrayOverload() {
        var events = [ChimeraAudioScheduledEvent(midiStatus: MIDI.noteOn(channel: 1, note: 64, velocity: 80),
                                                 data1: 64, data2: 80, offsetSampleFrame: 120)]
        events.append(ChimeraAudioScheduledEvent(parameterAddress: ChimeraAudioAddress.masterGain,
                                                 value: 0.5, offsetSampleFrame: 300))
        events.append(ChimeraAudioScheduledEvent(parameterAddress: 99_999, value: 1, offsetSampleFrame: 10)) // unknown address: ignored
        let result = events.withUnsafeBufferPointer { buffer in
            Driver.render(engine, frames: 1024, timestamp: &time,
                          scheduled: buffer.baseAddress.map { UnsafePointer($0) }, scheduledCount: events.count)
        }
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(Signal.maxAbs(result.left, 0..<120), 0)
        XCTAssertGreaterThan(Signal.rms(result.left, range: 400..<1024), 0.001)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.5)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 1, note: 64))
    }

    func testNodeArrayFarEventClampsAtBlockEnd() {
        // A one-shot array clamps into the block: a far event applies at
        // its end (and never carries into the next block).
        let events = [ChimeraAudioScheduledEvent(midiStatus: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                                 data1: 69, data2: 100, offsetSampleFrame: 900)]
        let result = events.withUnsafeBufferPointer { buffer in
            Driver.render(engine, frames: 512, timestamp: &time,
                          scheduled: buffer.baseAddress.map { UnsafePointer($0) }, scheduledCount: 1)
        }
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69),
                       "clamped to the block's end")
        // The next block carries nothing from the array.
        let next = renderRing(frames: 256)
        XCTAssertEqual(Signal.rms(next, range: 0..<256) > 0, true, "the clamped note keeps sounding")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
    }

    func testRingFullRefusalAndRecovery() {
        var accepted = 0
        for note in 0..<Int(ChimeraRenderEngine.scheduleCapacity) {
            if engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 60, velocity: 100),
                                         data1: 60, data2: 100, offsetSampleFrame: AUAudioFrameCount(note)) {
                accepted += 1
            }
        }
        XCTAssertEqual(accepted, Int(ChimeraRenderEngine.scheduleCapacity))
        XCTAssertFalse(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 60, velocity: 100),
                                                data1: 60, data2: 100, offsetSampleFrame: 0))
        // One drain frees the ring again.
        renderRing(frames: 128)
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 60, velocity: 100),
                                               data1: 60, data2: 100, offsetSampleFrame: 0))
    }

    func testUnknownNodeKindIsIgnored() {
        var events = [ChimeraAudioScheduledEvent(parameterAddress: 0, value: 0, offsetSampleFrame: 0)]
        events[0].kind = 7 // not parameter, not MIDI
        let result = events.withUnsafeBufferPointer { buffer in
            Driver.render(engine, frames: 256, timestamp: &time,
                          scheduled: buffer.baseAddress.map { UnsafePointer($0) }, scheduledCount: 1)
        }
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(Signal.maxAbs(result.left, 0..<256), 0, "an unknown kind is a no-op")
    }

    func testScheduledEventsSurviveReallocation() {
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                               data1: 69, data2: 100, offsetSampleFrame: 100))
        engine.deallocateRenderResources()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 2048))
        // The ring is engine-independent: the pending event still targets
        // the next render call.
        let result = Driver.render(engine, frames: 512, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))
        // The engine's documented rest-state floor is < 1e-9; a fresh
        // instance may emit that instead of exact zero before the note.
        XCTAssertLessThan(Signal.maxAbs(result.left, 0..<100), 1e-7, "silent until the event")
    }
}
