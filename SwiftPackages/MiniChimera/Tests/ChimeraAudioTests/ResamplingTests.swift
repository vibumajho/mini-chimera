/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The streaming resampler: deterministic, finite, continuous stereo
/// output at host rates above and below 44100, across arbitrary block
/// sizes including 1 and odd counts.
final class ResamplingTests: XCTestCase {
    private func makeEngine(rate: Double, maximumFrames: AUAudioFrameCount = 8192) -> ChimeraRenderEngine {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: rate, maximumFrames: maximumFrames))
        return engine
    }

    /// Renders `blocks` blocks of the given cycling sizes with a preview
    /// sounding, returning the interleaved left plane.
    private func renderVariedBlocks(_ engine: ChimeraRenderEngine,
                                    sizes: [Int], blocks: Int,
                                    startingAt timestamp: AUEventSampleTime = 0) -> [Float] {
        var time = timestamp
        var samples: [Float] = []
        samples.reserveCapacity(sizes.reduce(0, +) * blocks / max(1, sizes.count) + sizes.count * blocks)
        for block in 0..<blocks {
            let size = sizes[block % sizes.count]
            let result = Driver.render(engine, frames: AUAudioFrameCount(size), timestamp: &time)
            XCTAssertEqual(result.status, noErr)
            samples.append(contentsOf: result.left)
        }
        return samples
    }

    private func startPreview(_ engine: ChimeraRenderEngine, hz: Float = 220) {
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: hz))
        var time: AUEventSampleTime = 0
        _ = Driver.render(engine, frames: 64, timestamp: &time) // drain the command
    }

    func testFiniteBoundedStereoAt48kAcrossBlockSizes() {
        let engine = makeEngine(rate: 48000)
        startPreview(engine)
        let sizes = [1, 3, 64, 512, 4096, 7, 1000, 511]
        let samples = renderVariedBlocks(engine, sizes: sizes, blocks: 24)
        XCTAssertTrue(Signal.allFinite(samples), "every sample finite")
        XCTAssertLessThanOrEqual(Signal.maxAbs(samples), 1.05, "bounded amplitude")
        // Audible and sustained: no block-boundary collapse or reset.
        let tail = samples.count - 2048
        XCTAssertGreaterThan(Signal.rms(samples, range: tail..<samples.count), 0.002,
                             "still sounding after many blocks")
        XCTAssertGreaterThan(samples.count, 12_000, "a long stretch of audio")
    }

    func testDeterminismSameBlockPatternAt48k() {
        func run() -> [Float] {
            let engine = makeEngine(rate: 48000)
            startPreview(engine)
            return renderVariedBlocks(engine, sizes: [1, 3, 64, 512, 7, 1000], blocks: 16)
        }
        XCTAssertEqual(run(), run(), "the same schedule must be bit-identical")
    }

    func testFiniteStereoAt32kDownsampling() {
        let engine = makeEngine(rate: 32000)
        startPreview(engine)
        let sizes = [1, 5, 333, 1024, 3, 512, 2048, 17]
        let samples = renderVariedBlocks(engine, sizes: sizes, blocks: 20)
        XCTAssertTrue(Signal.allFinite(samples))
        XCTAssertLessThanOrEqual(Signal.maxAbs(samples), 1.05)
        XCTAssertGreaterThan(Signal.rms(samples, range: (samples.count - 1024)..<samples.count), 0.002)
    }

    func testOneFrameBlocksAt48kAnd32k() {
        for rate in [48000.0, 32000.0] {
            let engine = makeEngine(rate: rate, maximumFrames: 4096)
            startPreview(engine)
            var time: AUEventSampleTime = 0
            var samples: [Float] = []
            for _ in 0..<3000 {
                let result = Driver.render(engine, frames: 1, timestamp: &time)
                XCTAssertEqual(result.status, noErr)
                samples.append(result.left.first ?? .nan)
            }
            XCTAssertTrue(Signal.allFinite(samples), "rate \(rate)")
            XCTAssertLessThanOrEqual(Signal.maxAbs(samples), 1.05, "rate \(rate)")
            XCTAssertGreaterThan(Signal.rms(samples, range: 1500..<3000), 0.002,
                                 "rate \(rate): audible through one-frame blocks")
        }
    }

    /// The gain applies after resampling, so a scheduled gain-0 event cuts
    /// at an exact HOST offset even at 48k.
    func testGainEventCutsAtExactHostOffsetAt48k() {
        let engine = makeEngine(rate: 48000, maximumFrames: 2048)
        startPreview(engine)
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 0, offsetSampleFrame: 300))
        let result = Driver.render(engine, frames: 1024, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        XCTAssertGreaterThan(Signal.rms(result.left, range: 32..<300), 0.002, "audible before the cut")
        XCTAssertEqual(Signal.maxAbs(result.left, 300..<1024), 0, "exact host-domain silence from the cut")
    }

    /// A note scheduled at a host offset becomes audible around that
    /// offset (within a few frames of resampler slop).
    func testNoteOnsetApproximatelyAtOffsetAt48k() {
        let engine = makeEngine(rate: 48000, maximumFrames: 2048)
        var time: AUEventSampleTime = 0
        let onset = 400
        XCTAssertTrue(engine.scheduleMIDIEvent(status: MIDI.noteOn(channel: 0, note: 69, velocity: 100),
                                               data1: 69, data2: 100, offsetSampleFrame: AUAudioFrameCount(onset)))
        let result = Driver.render(engine, frames: 2048, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        // Well before the onset: silence (the engine's rest floor is tiny).
        XCTAssertLessThan(Signal.maxAbs(result.left, 0..<(onset - 8)), 1e-7)
        // After: finite, and crossing an audible threshold within ~200
        // frames of the onset.
        let window = result.left
        var crossing = window.count
        for offset in (onset - 8)..<window.count where abs(window[offset]) > 0.001 {
            crossing = offset
            break
        }
        XCTAssertLessThan(crossing, onset + 200, "the note becomes audible near its offset")
    }

    func testDualMonoStereoAt48k() {
        let engine = makeEngine(rate: 48000, maximumFrames: 2048)
        startPreview(engine)
        var time: AUEventSampleTime = 0
        for _ in 0..<4 {
            let result = Driver.render(engine, frames: 511, timestamp: &time)
            XCTAssertEqual(result.left, result.right, "dual-mono at every block")
        }
    }

    func testNullBuffersGetOwnedPlanesAt48k() {
        let engine = makeEngine(rate: 48000, maximumFrames: 2048)
        startPreview(engine)
        let box = BufferListBox(channels: 2, frameCapacity: 512, nullData: true)
        let status = engine.render(frameCount: 512, timestampSampleTime: 0, output: box.list, events: nil)
        XCTAssertEqual(status, noErr)
        let view = UnsafeMutableAudioBufferListPointer(box.list)
        XCTAssertNotNil(view[0].mData)
        XCTAssertNotNil(view[1].mData)
        XCTAssertEqual(view[0].mDataByteSize, UInt32(512 * MemoryLayout<Float>.stride))
        XCTAssertEqual(box.left(), box.right())
        XCTAssertGreaterThan(Signal.rms(box.left(), range: 64..<512), 0.002)
    }

    /// The stream survives a reallocation mid-phrase: a fresh engine
    /// starts from rest, and rendering continues finitely.
    func testStreamContinuesAcrossReallocation() {
        let engine = makeEngine(rate: 48000)
        startPreview(engine)
        _ = renderVariedBlocks(engine, sizes: [512, 7, 1000], blocks: 3)
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 2048))
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 200))
        let result = Driver.render(engine, frames: 2048, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        XCTAssertTrue(Signal.allFinite(result.left))
        XCTAssertGreaterThan(Signal.rms(result.left, range: 1024..<2048), 0.002)
    }

    /// Odd and prime block sizes at 44100 keep the direct path exact, and a
    /// scheduled cut carries across small blocks to its global offset.
    func testOddBlocksAtDirectRateStayExact() {
        let engine = makeEngine(rate: 44100)
        startPreview(engine)
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 0, offsetSampleFrame: 1000))
        var samples: [Float] = []
        for size in [1, 3, 512, 521] {
            samples += Driver.render(engine, frames: AUAudioFrameCount(size), timestamp: &time).left
        }
        XCTAssertEqual(samples.count, 1037)
        // The preview sounded from frame 0; the cut carries through the
        // 1- and 3-frame blocks and lands at global offset exactly 1000.
        XCTAssertGreaterThan(Signal.rms(samples, range: 0..<1000), 0.002, "audible before the cut")
        XCTAssertEqual(Signal.maxAbs(samples, 1000..<1037), 0, "exact silence from the cut")
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0)
    }
}
