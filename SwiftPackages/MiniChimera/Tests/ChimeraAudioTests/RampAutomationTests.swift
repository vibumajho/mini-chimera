/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// Real ramped automation, end to end: linear interpolation from the
/// ramp's start value to its end value across its frames — the master
/// gain per output sample (bit-exact against a scaled reference render),
/// engine parameters on the kernel's ramp-anchored grid, a pronunciation
/// ramp's end index at its end — carried exactly across render blocks of
/// any size (including one-frame blocks), merged with MIDI in offset
/// order, and mirrored as the interpolated value while the ramp runs,
/// never the end value early.
final class RampAutomationTests: XCTestCase {
    private func makeEngine(rate: Double = 44100,
                            maximumFrames: AUAudioFrameCount = 8192) -> ChimeraRenderEngine {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: rate, maximumFrames: maximumFrames))
        return engine
    }

    /// The linear ramp value the kernel applies (Double interpolation,
    /// Float result) — the exact formula of the kernel's ramp evaluation,
    /// so per-sample and per-boundary assertions are exact.
    private func rampValue(_ start: Float, _ end: Float, elapsed: Int, duration: Int) -> Float {
        let t = min(max(Double(elapsed) / Double(duration), 0), 1)
        return Float(Double(start) + (Double(end) - Double(start)) * t)
    }

    // MARK: within one block

    /// A ring-scheduled ramp, wholly inside one block, interpolates per
    /// sample from its explicit start value — bit-exact against the
    /// reference scaled sample-by-sample — and mirrors nothing early.
    func testWithinBlockGainRampInterpolatesPerSample() {
        let reference = makeEngine()
        var refTime: AUEventSampleTime = 0
        XCTAssertTrue(reference.enqueuePreviewStart(.aa, hz: 220))
        let clean = Driver.render(reference, frames: 512, timestamp: &refTime).left

        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 1, endValue: 0.25,
                                               durationInFrames: 192, offsetSampleFrame: 64))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1,
                       "scheduling a ramp mirrors no end value early")
        let result = Driver.render(engine, frames: 512, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
        XCTAssertTrue(Signal.allFinite(result.left))
        for i in 0..<512 {
            XCTAssertEqual(result.left[i], clean[i] * rampValue(1, 0.25, elapsed: i - 64, duration: 192),
                           "sample \(i)")
        }
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.25,
                       "the end value is mirrored once the ramp ends")
    }

    // MARK: pronunciation ramps are stepped and quantize their end

    /// A pronunciation ramp never sweeps through intermediate rows: a
    /// fractional (host-sliced) end value quantizes — clamp 0...98,
    /// round half away from zero — and the nearest row selects exactly
    /// at the ramp's end. Mid-ramp the selection and the mirror keep
    /// the previous row (nothing applies at the start, nothing in
    /// between), and the end applies the exact quantized index.
    func testPronunciationRampIsSteppedAndQuantizesItsEndIndex() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertEqual(engine.selected, .aa, "the fresh selection")

        // A fractional end target just below 28 queues (never a silent
        // drop) and selects /p/ at the ramp's end.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciation,
                                               startValue: 0, endValue: 27.6,
                                               durationInFrames: 256, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 0,
                       "scheduling a ramp mirrors no end value early")
        _ = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertEqual(engine.selected, .aa, "mid-ramp no intermediate row has applied")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 0,
                       "mid-ramp the mirror keeps the previous row")

        // The end applies the exact quantized index.
        _ = Driver.render(engine, frames: 256, timestamp: &time)
        XCTAssertEqual(engine.selected, .p, "27.6 quantizes to /p/ (row 28) at the ramp's end")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue))

        // The tie and the immediate Float neighbors of 28 all land on
        // /p/ as well.
        let neighbors: [AUValue] = [27.5,
                                    AUValue(Pronunciation.p.rawValue).nextDown,
                                    AUValue(Pronunciation.p.rawValue).nextUp]
        for end in neighbors {
            XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciation,
                                                   startValue: 0, endValue: end,
                                                   durationInFrames: 64, offsetSampleFrame: 0))
            _ = Driver.render(engine, frames: 64, timestamp: &time)
            XCTAssertEqual(engine.selected, .p, "ramp end \(end) must quantize to /p/")
            XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue),
                           "mirror after ramp end \(end)")
        }

        // Out-of-range ends clamp to the end rows before queueing.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciation,
                                               startValue: 0, endValue: 500,
                                               durationInFrames: 64, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertEqual(engine.selected, Pronunciation.allCases[98], "500 clamps to row 98")
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciation,
                                               startValue: 0, endValue: -9,
                                               durationInFrames: 64, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertEqual(engine.selected, .aa, "-9 clamps to row 0")
    }

    // MARK: across blocks

    /// A ramp crossing two block boundaries continues on exactly the same
    /// line: every sample of the three-block render is the reference
    /// scaled by the interpolated value at its global frame.
    func testCrossBlockGainRampCarriesItsExactValueAndRemainingDuration() {
        func run(ramped: Bool) -> [Float] {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
            _ = Driver.render(engine, frames: 64, timestamp: &time) // warm-up: the preview starts
            if ramped {
                // Begins 64 frames into the next call (global 128) and
                // runs 384 frames to global 512: the three 256-frame
                // blocks below cross it twice.
                XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                                       startValue: 1, endValue: 0,
                                                       durationInFrames: 384, offsetSampleFrame: 64))
            }
            var samples: [Float] = []
            for _ in 0..<3 {
                samples.append(contentsOf: Driver.render(engine, frames: 256, timestamp: &time).left)
            }
            return samples
        }
        let clean = run(ramped: false)
        let ramped = run(ramped: true)
        XCTAssertEqual(clean.count, 768)
        XCTAssertTrue(Signal.allFinite(ramped))
        for i in 0..<768 {
            let global = 64 + i
            XCTAssertEqual(ramped[i], clean[i] * rampValue(1, 0, elapsed: global - 128, duration: 384),
                           "sample \(i)")
        }
    }

    /// One-frame blocks: the ramp carries its exact value and remaining
    /// duration across every boundary — each single sample is scaled by
    /// the line's value at its own frame, and the mirror after each
    /// one-frame block is the line's value at that block's end.
    func testGainRampCarriesAcrossOneFrameBlocks() {
        func run(ramped: Bool) -> (samples: [Float], mirrors: [Float]) {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
            _ = Driver.render(engine, frames: 64, timestamp: &time)
            if ramped {
                // Due 100 frames into the next call: across one-frame
                // blocks the ring carries it until global 164, then the
                // ramp runs 1 -> 0 over 240 frames to global 404.
                XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                                       startValue: 1, endValue: 0,
                                                       durationInFrames: 240, offsetSampleFrame: 100))
            }
            var samples: [Float] = []
            var mirrors: [Float] = []
            for _ in 0..<512 {
                samples.append(contentsOf: Driver.render(engine, frames: 1, timestamp: &time).left)
                mirrors.append(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain))
            }
            return (samples, mirrors)
        }
        let clean = run(ramped: false).samples
        let rampedRun = run(ramped: true)
        let ramped = rampedRun.samples
        let start = 64 + 100 // the ramp's global start
        for i in 0..<512 {
            let global = 64 + i
            XCTAssertEqual(ramped[i], clean[i] * rampValue(1, 0, elapsed: global - start, duration: 240),
                           "sample \(i)")
        }
        // The mirror after the one-frame block ending at global g is the
        // line's value at g — before the ramp (clamped to the start
        // value), through it, and at its end.
        for (index, mirror) in rampedRun.mirrors.enumerated() {
            let boundary = 65 + index
            XCTAssertEqual(mirror,
                           rampValue(1, 0, elapsed: boundary - start, duration: 240),
                           "gain mirror after the block ending at \(boundary)")
        }
    }

    /// The same ramped timeline renders byte-identically regardless of how
    /// the host slices it into blocks — the ramp's interpolation is per
    /// sample and its boundaries are anchored to the ramp, never to the
    /// blocks.
    func testGainRampBlockSizeIndependenceIsExact() {
        func buildEvents(_ base: AUEventSampleTime) -> [EventSpec] {
            [
                .midi(base + 0, status: MIDI.noteOn(channel: 0, note: 69, velocity: 127), d1: 69, d2: 127),
                .ramp(base + 1500, address: ChimeraAudioAddress.masterGain, value: 0.25, ramp: 2000),
                .midi(base + 3000, status: MIDI.noteOff(channel: 0), d1: 69, d2: 0),
                .parameter(base + 3500, address: ChimeraAudioAddress.masterGain, value: 1),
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
        XCTAssertEqual(wholeResult.left, slicedLeft, "block slicing must not change a single sample of a ramp")
    }

    // MARK: merging

    /// Multiple ramps and MIDI merge in offset order: an immediate, a
    /// from-current ramp chained onto it, a note-on between the ramps, and
    /// a second from-current ramp chained onto the first — every sample
    /// exactly the reference scaled by the piecewise ramp gain.
    func testMultipleRampsAndMidiMergeInOffsetOrder() {
        func run(withGainEvents: Bool) -> [Float] {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
            _ = Driver.render(engine, frames: 256, timestamp: &time) // warm-up
            // The list is time-ordered (the host contract); the gain
            // events interleave with the MIDI at their exact offsets.
            var specs: [EventSpec] = [
                .midi(time + 0, status: MIDI.noteOn(channel: 0, note: 64, velocity: 127), d1: 64, d2: 127),
                .midi(time + 150, status: MIDI.bend(channel: 0), d1: 0x00, d2: 0x50),
            ]
            if withGainEvents {
                specs = [
                    .parameter(time + 0, address: ChimeraAudioAddress.masterGain, value: 0.5),
                    .midi(time + 0, status: MIDI.noteOn(channel: 0, note: 64, velocity: 127), d1: 64, d2: 127),
                    .ramp(time + 100, address: ChimeraAudioAddress.masterGain, value: 1.5, ramp: 100),
                    .midi(time + 150, status: MIDI.bend(channel: 0), d1: 0x00, d2: 0x50),
                    .ramp(time + 250, address: ChimeraAudioAddress.masterGain, value: 0, ramp: 100),
                ]
            }
            let list = buildEventList(specs)
            defer { freeEventList(list) }
            return Driver.render(engine, frames: 512, timestamp: &time,
                                 events: list.map { UnsafePointer($0) }).left
        }
        let clean = run(withGainEvents: false)
        let ramped = run(withGainEvents: true)
        XCTAssertTrue(Signal.allFinite(ramped))
        for i in 0..<512 {
            let gain: Float
            if i < 100 {
                gain = 0.5
            } else if i < 200 {
                gain = rampValue(0.5, 1.5, elapsed: i - 100, duration: 100)
            } else if i < 250 {
                gain = 1.5
            } else if i < 350 {
                gain = rampValue(1.5, 0, elapsed: i - 250, duration: 100)
            } else {
                gain = 0
            }
            XCTAssertEqual(ramped[i], clean[i] * gain, "sample \(i)")
        }
    }

    /// A from-current ramp starts at the value the parameter actually
    /// holds when the ramp begins — the immediate set earlier in the same
    /// list — not at some stale or end value.
    func testFromCurrentRampStartsAtTheValueAtItsStart() {
        func run(withEvents: Bool) -> [Float] {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
            _ = Driver.render(engine, frames: 128, timestamp: &time)
            var specs: [EventSpec] = []
            if withEvents {
                specs = [
                    .parameter(time + 0, address: ChimeraAudioAddress.masterGain, value: 0.5),
                    .ramp(time + 64, address: ChimeraAudioAddress.masterGain, value: 1.5, ramp: 128),
                ]
            }
            let list = buildEventList(specs)
            defer { freeEventList(list) }
            return Driver.render(engine, frames: 256, timestamp: &time,
                                 events: list.map { UnsafePointer($0) }).left
        }
        let clean = run(withEvents: false)
        let ramped = run(withEvents: true)
        for i in 0..<256 {
            let gain = i < 64 ? 0.5 : rampValue(0.5, 1.5, elapsed: i - 64, duration: 128)
            XCTAssertEqual(ramped[i], clean[i] * gain, "sample \(i)")
        }
    }

    // MARK: mirrors and engine parameters

    /// Two ramps running at once on different addresses track
    /// independently: the gain mirror and the engine-parameter mirror
    /// each hold the exactly interpolated value at every block boundary,
    /// and the engine parameter reaches its end value exactly.
    func testConcurrentRampsOnDifferentParametersTrackIndependently() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 1, endValue: 0,
                                               durationInFrames: 256, offsetSampleFrame: 0))
        XCTAssertTrue(engine.scheduleRampEvent(address: AUParameterAddress(CHIMERA_PARAM_PRESSURE.rawValue),
                                               startValue: 8, endValue: 12,
                                               durationInFrames: 384, offsetSampleFrame: 0))
        for block in 1...3 {
            _ = Driver.render(engine, frames: 128, timestamp: &time)
            let boundary = block * 128
            XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain),
                           rampValue(1, 0, elapsed: min(boundary, 256), duration: 256),
                           "gain mirror after block \(block)")
            XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_PRESSURE.rawValue),
                           rampValue(8, 12, elapsed: min(boundary, 384), duration: 384),
                           "pressure mirror after block \(block)")
        }
        // The engine parameter reached its end exactly through the grid.
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_PRESSURE), 12)
        XCTAssertEqual(engine.mirroredSlot(UInt32(CHIMERA_PARAM_PRESSURE.rawValue)), 12)
    }

    /// A from-current ramp beginning while another ramp on the same
    /// address is still running starts from that ramp's exactly
    /// interpolated value at the hand-off — a seamless continuation.
    func testFromCurrentRampChainsSeamlesslyOntoARunningRamp() {
        func run(withGainEvents: Bool) -> [Float] {
            let engine = makeEngine()
            var time: AUEventSampleTime = 0
            XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
            _ = Driver.render(engine, frames: 128, timestamp: &time)
            var specs: [EventSpec] = []
            if withGainEvents {
                specs = [
                    .ramp(time + 64, address: ChimeraAudioAddress.masterGain, value: 0.5, ramp: 256),
                    .ramp(time + 192, address: ChimeraAudioAddress.masterGain, value: 0, ramp: 128),
                ]
            }
            let list = buildEventList(specs)
            defer { freeEventList(list) }
            return Driver.render(engine, frames: 384, timestamp: &time,
                                 events: list.map { UnsafePointer($0) }).left
        }
        let clean = run(withGainEvents: false)
        let ramped = run(withGainEvents: true)
        for i in 0..<384 {
            let gain: Float
            if i < 64 {
                gain = 1
            } else if i < 192 {
                gain = rampValue(1, 0.5, elapsed: i - 64, duration: 256)
            } else {
                // The second ramp starts from the first ramp's value at
                // 192: 1 - 0.5 * (128/256) = 0.75 exactly.
                gain = rampValue(0.75, 0, elapsed: i - 192, duration: 128)
            }
            XCTAssertEqual(ramped[i], clean[i] * gain, "sample \(i)")
        }
    }

    /// An immediate change cancels a running ramp (the newest event owns
    /// the parameter): the value snaps to the immediate's target and
    /// never drifts toward the cancelled ramp's end.
    func testImmediateCancelsARunningRamp() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 1, endValue: 0,
                                               durationInFrames: 1024, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        let midRamp = engine.mirroredSlot(ChimeraAudioMirrorSlot.gain)
        XCTAssertEqual(midRamp, rampValue(1, 0, elapsed: 64, duration: 1024))
        XCTAssertGreaterThan(midRamp, 0.9, "the ramp is running")

        // The immediate set (through the ring, the host SetParameter
        // mapping) cancels the ramp from its offset; the mirror keeps the
        // immediate's target forever after.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                    value: 0.5, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 256, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.5)
        _ = Driver.render(engine, frames: 256, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.5,
                       "the cancelled ramp never reaches its end value")
    }

    /// A new ramp on the same address replaces the running one (the
    /// newest event owns the parameter): the second ramp's line takes
    /// over from its start, and the first ramp's end value is never
    /// reached.
    func testNewRampReplacesTheActiveOne() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 1, endValue: 0,
                                               durationInFrames: 1024, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertGreaterThan(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.9)
        // The replacement: 0.5 -> 1.5 across 128 frames.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 0.5, endValue: 1.5,
                                               durationInFrames: 128, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1.5,
                       "the replacement ramp ran to its own end")
        _ = Driver.render(engine, frames: 256, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1.5,
                       "the replaced ramp's end value (0) is never reached")
    }

    // MARK: duration 0

    /// A zero-duration ramp is an immediate set of its end value at its
    /// start offset — through the ring (optimistic mirror included) and
    /// through an AURenderEvent list.
    func testDurationZeroRampBehavesImmediate() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 256, timestamp: &time)

        // Through the ring: the end value is mirrored at schedule time
        // exactly like an immediate, and applies at the start offset.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                               startValue: 1, endValue: 0,
                                               durationInFrames: 0, offsetSampleFrame: 128))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0,
                       "a zero-duration ramp mirrors its end value like an immediate")
        let first = Driver.render(engine, frames: 256, timestamp: &time)
        XCTAssertEqual(first.status, noErr)
        XCTAssertGreaterThan(Signal.rms(first.left, range: 0..<128), 0.002, "audible before the cut")
        XCTAssertEqual(Signal.maxAbs(first.left, 128..<256), 0, "cut exactly at the start offset")

        // Through the list: a zero-length .parameterRamp is an immediate
        // set at its sample time.
        let list = buildEventList([
            .ramp(time + 64, address: ChimeraAudioAddress.masterGain, value: 0.5, ramp: 0),
        ])
        defer { freeEventList(list) }
        let second = Driver.render(engine, frames: 256, timestamp: &time,
                                   events: list.map { UnsafePointer($0) })
        XCTAssertEqual(second.status, noErr)
        XCTAssertEqual(Signal.maxAbs(second.left, 0..<64), 0, "the previous cut held until the event")
        XCTAssertGreaterThan(Signal.rms(second.left, range: 64..<256), 0.0005,
                             "audible from the event's exact time")
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0.5)
    }

    // MARK: other rates

    /// The resampled path applies a gain ramp per host sample: at 48 kHz
    /// and 32 kHz alike, every host output is the reference scaled by the
    /// line's value at that host frame.
    func testGainRampInterpolatesPerSampleAtOtherRates() {
        for rate in [48000.0, 32000.0] {
            func run(ramped: Bool) -> [Float] {
                let engine = makeEngine(rate: rate, maximumFrames: 4096)
                var time: AUEventSampleTime = 0
                XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
                _ = Driver.render(engine, frames: 128, timestamp: &time)
                if ramped {
                    XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.masterGain,
                                                           startValue: 1, endValue: 0,
                                                           durationInFrames: 300, offsetSampleFrame: 100))
                }
                return Driver.render(engine, frames: 1024, timestamp: &time).left
            }
            let clean = run(ramped: false)
            let ramped = run(ramped: true)
            XCTAssertEqual(clean.count, 1024)
            XCTAssertTrue(Signal.allFinite(ramped), "rate \(rate)")
            for i in 0..<1024 {
                XCTAssertEqual(ramped[i], clean[i] * rampValue(1, 0, elapsed: i - 100, duration: 300),
                               "rate \(rate), host sample \(i)")
            }
        }
    }
}
