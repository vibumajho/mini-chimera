/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The 44100 direct path: exact frame counts, events at exact sample
/// offsets, block-size independence, and the output contract.
final class DirectRateEventTests: XCTestCase {
    private func makeEngine(maximumFrames: AUAudioFrameCount = 8192) -> ChimeraRenderEngine {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: maximumFrames))
        return engine
    }

    func testNoteOnStartsExactlyAtItsOffset() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        let onset = 1000
        let list = buildEventList([
            .midi(AUEventSampleTime(onset), status: MIDI.noteOn(channel: 0, note: 69, velocity: 100), d1: 69, d2: 100),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 2048, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        // The engine's rest state is exact silence: everything before the
        // onset frame is zero, everything after is finite and audible.
        XCTAssertEqual(Signal.maxAbs(result.left, 0..<onset), 0, "silent before the note")
        XCTAssertTrue(Signal.allFinite(result.left))
        XCTAssertGreaterThan(Signal.rms(result.left, range: (onset + 300)..<(2048 - 16)), 0.002,
                             "audible after the note")
        // The mirror reports the sounding voice.
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        // Dual-mono stereo.
        XCTAssertEqual(result.left, result.right)
    }

    /// A gain-zero parameter event cuts the preview at exactly one frame.
    func testGainEventCutsAtExactOffset() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 512, timestamp: &time) // start the preview

        let cut = 256
        let list = buildEventList([
            .parameter(AUEventSampleTime(time) + AUEventSampleTime(cut),
                       address: ChimeraAudioAddress.masterGain, value: 0),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 512, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertGreaterThan(Signal.rms(result.left, range: 0..<cut), 0.002, "preview audible before the cut")
        XCTAssertEqual(Signal.maxAbs(result.left, cut..<512), 0, "exact silence from the cut frame")
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0)
    }

    /// A list ramp event interpolates per sample: from the current value
    /// at the event's time to its target across the ramp frames — the
    /// exactly scaled reference everywhere, exact silence after the end.
    func testRampEventInterpolatesPerSample() {
        // Reference run: the same preview, no ramp.
        let reference = makeEngine()
        var refTime: AUEventSampleTime = 0
        XCTAssertTrue(reference.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(reference, frames: 256, timestamp: &refTime)
        let clean = Driver.render(reference, frames: 256, timestamp: &refTime).left

        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 256, timestamp: &time)
        let cut = 64
        let list = buildEventList([
            .ramp(AUEventSampleTime(time) + AUEventSampleTime(cut),
                  address: ChimeraAudioAddress.masterGain, value: 0, ramp: 128),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 256, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertTrue(Signal.allFinite(result.left))
        // Every sample is the reference scaled by the exactly interpolated
        // ramp value at that frame: full before the ramp's start, fading
        // across it, exact silence after its end.
        for i in 0..<256 {
            XCTAssertEqual(result.left[i], clean[i] * rampValue(1, 0, elapsed: i - cut, duration: 128),
                           "sample \(i)")
        }
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0,
                       "the ramp's end value is mirrored once it ends")
    }

    /// The linear ramp value the kernel applies (Double interpolation,
    /// Float result) — the exact formula of `ChimeraRenderEngine`'s ramp
    /// evaluation, for per-sample assertions.
    private func rampValue(_ start: Float, _ end: Float, elapsed: Int, duration: Int) -> Float {
        let t = min(max(Double(elapsed) / Double(duration), 0), 1)
        return Float(Double(start) + (Double(end) - Double(start)) * t)
    }

    /// SysEx and short MIDI are ignored without disturbing neighbors.
    func testIgnoredEventsDoNotDisturbNeighbors() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        let list = buildEventList([
            .sysEx(100),
            .midi(AUEventSampleTime(200), status: MIDI.noteOn(channel: 0, note: 60, velocity: 90), d1: 60, d2: 90),
            .sysEx(300),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 1024, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(Signal.maxAbs(result.left, 0..<200), 0)
        XCTAssertGreaterThan(Signal.rms(result.left, range: 500..<1000), 0.002, "the note event still applied")
    }

    /// The same event timeline renders byte-identically regardless of how
    /// the host slices it into blocks: the engine renders exactly
    /// frameCount per block and events land at exact offsets.
    func testBlockSizeIndependenceIsExact() {
        func buildEvents(_ base: AUEventSampleTime) -> [EventSpec] {
            [
                .midi(base + 0, status: MIDI.noteOn(channel: 0, note: 69, velocity: 96), d1: 69, d2: 96),
                .parameter(base + 1500, address: ChimeraAudioAddress.masterGain, value: 0.25),
                .midi(base + 3000, status: MIDI.noteOff(channel: 0), d1: 69, d2: 0),
                .parameter(base + 3500, address: ChimeraAudioAddress.masterGain, value: 1),
                .midi(base + 3700, status: MIDI.noteOn(channel: 2, note: 64, velocity: 64), d1: 64, d2: 64),
            ]
        }

        // Run A: one whole block.
        let whole = makeEngine()
        var timeA: AUEventSampleTime = 500
        let listA = buildEventList(buildEvents(500))
        defer { freeEventList(listA) }
        let wholeResult = Driver.render(whole, frames: 4096, timestamp: &timeA,
                                        events: listA.map { UnsafePointer($0) })
        XCTAssertEqual(wholeResult.status, noErr)

        // Run B: the same timeline in varied blocks, including 1 and odd,
        // each block carrying exactly the events that fall inside it.
        let sliced = makeEngine()
        var timeB: AUEventSampleTime = 500
        let specs = buildEvents(500)
        var slicedLeft: [Float] = []
        let sizes = [1, 3, 512, 4096, 64, 7, 1024, 511, 505]
        var produced = 0
        var index = 0
        while produced < 4096 {
            var size = sizes[index % sizes.count]
            index += 1
            if size > 4096 - produced { size = 4096 - produced }
            let blockStart = AUEventSampleTime(500 + produced)
            let blockEvents = specs.filter { $0.sampleTime >= blockStart && $0.sampleTime < blockStart + AUEventSampleTime(size) }
            let list = buildEventList(blockEvents)
            defer { freeEventList(list) }
            let result = Driver.render(sliced, frames: AUAudioFrameCount(size), timestamp: &timeB,
                                       events: list.map { UnsafePointer($0) })
            XCTAssertEqual(result.status, noErr)
            slicedLeft.append(contentsOf: result.left)
            produced += size
        }
        XCTAssertEqual(slicedLeft.count, 4096)
        XCTAssertEqual(wholeResult.left, slicedLeft, "block slicing must not change a single sample")
    }

    /// Velocity maps linearly to the audible amplitude.
    func testVelocityAmplitudeIsLinear() {
        func renderWithVelocity(_ velocity: UInt8) -> [Float] {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            let list = buildEventList([
                .midi(0, status: MIDI.noteOn(channel: 0, note: 69, velocity: velocity), d1: 69, d2: velocity),
            ])
            defer { freeEventList(list) }
            let result = Driver.render(engine, frames: 4096, timestamp: &time, events: list.map { UnsafePointer($0) })
            return result.left
        }
        let loud = renderWithVelocity(127)
        let soft = renderWithVelocity(64)
        XCTAssertTrue(Signal.allFinite(loud))
        let loudRMS = Signal.rms(loud, range: 1024..<4096)
        let softRMS = Signal.rms(soft, range: 1024..<4096)
        XCTAssertGreaterThan(loudRMS, 0.002)
        XCTAssertEqual(softRMS / loudRMS, 64.0 / 127.0, accuracy: 0.002 * (64.0 / 127.0),
                        "velocity 64 scales the voice by exactly 64/127")
    }

    /// A note-off releases into silence and clears the started mirror bit.
    func testNoteOffStopsTheVoice() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        let list = buildEventList([
            .midi(0, status: MIDI.noteOn(channel: 0, note: 69, velocity: 100), d1: 69, d2: 100),
            .midi(1500, status: MIDI.noteOff(channel: 0), d1: 69, d2: 0),
        ])
        defer { freeEventList(list) }
        _ = Driver.render(engine, frames: 4096, timestamp: &time, events: list.map { UnsafePointer($0) })
        XCTAssertFalse(engine.mirroredSelection().isStarted, "released after the note-off")
        // A following silent block stays silent and finite.
        let tail = Driver.render(engine, frames: 512, timestamp: &time)
        XCTAssertEqual(tail.status, noErr)
        XCTAssertTrue(Signal.allFinite(tail.left))
    }

    /// Null output buffers borrow the engine's owned planes, and the host
    /// can read the result through the substituted pointers.
    func testNullBuffersGetOwnedPlanes() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        let box = BufferListBox(channels: 2, frameCapacity: 512, nullData: true)
        let status = engine.render(frameCount: 512, timestampSampleTime: 0, output: box.list, events: nil)
        XCTAssertEqual(status, noErr)
        let view = UnsafeMutableAudioBufferListPointer(box.list)
        XCTAssertNotNil(view[0].mData, "the left plane was substituted")
        XCTAssertNotNil(view[1].mData, "the right plane was substituted")
        XCTAssertEqual(view[0].mDataByteSize, UInt32(512 * MemoryLayout<Float>.stride))
        XCTAssertEqual(view[1].mDataByteSize, UInt32(512 * MemoryLayout<Float>.stride))
        XCTAssertEqual(box.left(), box.right(), "dual-mono through the owned planes")
        XCTAssertGreaterThan(Signal.rms(box.left(), range: 64..<512), 0.002, "the preview is audible in the owned plane")
    }

    /// A single-channel host buffer and a third extra plane are written
    /// robustly.
    func testRobustBufferShapes() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        let box = BufferListBox(channels: 3, frameCapacity: 256)
        let status = engine.render(frameCount: 256, timestampSampleTime: 0, output: box.list, events: nil)
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(box.left().count, 256)
        XCTAssertEqual(box.left(), box.right())
        let third = UnsafeMutableAudioBufferListPointer(box.list)[2].mData!
        let thirdSamples = Array(UnsafeBufferPointer(start: third.assumingMemoryBound(to: Float.self), count: 256))
        XCTAssertEqual(box.left(), thirdSamples, "every plane carries the mono stream")

        // A too-small buffer gets its fitting prefix and a zeroed tail.
        let small = BufferListBox(channels: 1, frameCapacity: 128)
        UnsafeMutableAudioBufferListPointer(small.list)[0].mDataByteSize = 60 * 4
        let status2 = engine.render(frameCount: 128, timestampSampleTime: 0, output: small.list, events: nil)
        XCTAssertEqual(status2, noErr)
        let samples = small.left()
        XCTAssertEqual(samples.count, 128)
        XCTAssertEqual(Signal.maxAbs(samples, 60..<128), 0, "the unfit tail is zeroed")
    }
}
