/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The optimistic mirror contract: the mirror holds the accepted target
/// state the moment a producer accepts it — before any render, even
/// before the first allocation — and neither the render thread nor the
/// lifecycle ever snaps it back to engine-actual state.
final class OptimisticMirrorTests: XCTestCase {
    /// The static range of one engine parameter (for clamping checks).
    private func range(of parameter: ChimeraParameter) -> ClosedRange<Float> {
        var low: Float = 0
        var high: Float = 0
        chimera_parameter_range(parameter, &low, &high)
        return low...high
    }

    func testInitSeedsDefaultsBeforeAnyAllocation() {
        // A host GetParameter or UI poll reads sensible values with no
        // allocation and no engine instance at all.
        let engine = ChimeraRenderEngine()
        for slot in 0..<ChimeraAudioMirrorSlot.parameterCount {
            XCTAssertEqual(engine.mirroredSlot(slot),
                           chimera_parameter_default(ChimeraParameter(rawValue: slot)),
                           "slot \(slot) seeded in init")
        }
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 112)
        let snapshot = engine.mirroredSelection()
        XCTAssertEqual(snapshot.phonemeIndex, 0)
        XCTAssertEqual(snapshot.generation, 0)
        XCTAssertFalse(snapshot.isStarted)
    }

    func testPreInitializationPatchSurvivesFirstAllocation() {
        // Everything the UI schedules before the first allocation:
        // a parameter, a scheduled pronunciation, the body mix and the
        // manual pitch.
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_JAW, value: 1.5))
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: AUValue(Pronunciation.iy.rawValue),
                                                   offsetSampleFrame: 0))
        XCTAssertTrue(engine.enqueueBodyMix(gender: 0.7, age: 0.3))
        XCTAssertTrue(engine.enqueueManualPitch(hz: 233))

        // All mirrored immediately, before any allocation or render. The
        // body mix normalizes to the fixed-male zeros.
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue), 1.5)
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 233)
        let scheduled = engine.mirroredSelection()
        XCTAssertEqual(scheduled.phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        XCTAssertEqual(scheduled.generation, 1)

        // The first allocation restores the patch into the fresh engine
        // instead of overwriting the mirror with engine defaults; the
        // body slots restore as the fixed-male 0 the fresh instance
        // already holds.
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 512))
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_JAW), 1.5)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0)
        XCTAssertEqual(engine.selected, .iy, "the pending selection became the engine state")
        XCTAssertEqual(engine.manualPitch, 233)
        // The mirror still shows the same accepted targets, untouched.
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue), 1.5)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 233)
        let restored = engine.mirroredSelection()
        XCTAssertEqual(restored.phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        XCTAssertEqual(restored.generation, 1, "the pending selection's generation survived")
    }

    func testPreInitializationScheduledGainClampsAndMirrors() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 5.0, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 2,
                       "the gain clamps to its range at schedule time")
        // A render applies the same clamped target and does not snap.
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 2)
    }

    func testUIValuesDoNotSnapAroundTheRender() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 1024))
        var time: AUEventSampleTime = 0

        // The optimistic target is visible before the render applies it.
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_BREATHINESS, value: 0.4))
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_BREATHINESS.rawValue), 0.4)
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.uw.rawValue))

        // A render applies the queued commands; the mirror keeps showing
        // exactly the same accepted targets — no snap to any other state.
        _ = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_BREATHINESS.rawValue), 0.4)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_BREATHINESS), 0.4,
                       "the engine caught up with the target")
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.uw.rawValue))
        XCTAssertEqual(engine.selected, .uw)
    }

    func testReallocationKeepsUnappliedSelectionAndPatch() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        // A queued selection that never rendered.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw))
        let pending = engine.mirroredSelection()
        XCTAssertEqual(pending.phonemeIndex, UInt32(Pronunciation.uw.rawValue))

        // A reallocation before the render applies it: neither release
        // nor re-allocation may overwrite the pending mirrored state.
        engine.deallocateRenderResources()
        engine.deallocateRenderResources()
        let afterRelease = engine.mirroredSelection()
        XCTAssertEqual(afterRelease.phonemeIndex, UInt32(Pronunciation.uw.rawValue))
        XCTAssertEqual(afterRelease.generation, pending.generation)

        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 256))
        let afterRealloc = engine.mirroredSelection()
        XCTAssertEqual(afterRealloc.phonemeIndex, UInt32(Pronunciation.uw.rawValue),
                      "the pending selection survived the reconfiguration")
        XCTAssertEqual(afterRealloc.generation, pending.generation)
        XCTAssertEqual(engine.selected, .uw, "the fresh engine starts from the pending target")
        // And a render afterwards applies the still-queued command
        // idempotently, without a second generation bump.
        var time: AUEventSampleTime = 0
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        XCTAssertEqual(engine.mirroredSelection().generation, pending.generation)
    }

    func testInvalidInputsAreRejectedWithoutQueueingOrMirroring() {
        let engine = ChimeraRenderEngine()
        // Snapshot the state the invalid calls must not disturb.
        let jawBefore = engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue)
        let gainBefore = engine.mirroredSlot(ChimeraAudioMirrorSlot.gain)
        let selectionBefore = engine.mirroredSelection()

        // Non-finite parameters.
        XCTAssertFalse(engine.enqueueParameter(CHIMERA_PARAM_JAW, value: .nan))
        XCTAssertFalse(engine.enqueueParameter(CHIMERA_PARAM_JAW, value: .infinity))
        XCTAssertFalse(engine.enqueueBodyMix(gender: .nan, age: 0.5))
        XCTAssertFalse(engine.enqueueBodyMix(gender: 0.5, age: .infinity))

        // The pronunciation address still refuses a non-finite value;
        // every finite value quantizes (clamp 0...98, round half away
        // from zero) and is accepted — see the quantization assertions
        // further below.
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: .nan, offsetSampleFrame: 0))

        // Non-finite gain and unknown addresses.
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: .nan, offsetSampleFrame: 0))
        XCTAssertFalse(engine.scheduleParameterEvent(address: 99_999, value: 1, offsetSampleFrame: 0))

        // Nothing was queued and nothing was mirrored.
        XCTAssertEqual(engine.droppedCommandCount, 0, "refusals happen before the queue")
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue), jawBefore)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), gainBefore)
        let after = engine.mirroredSelection()
        XCTAssertEqual(after.phonemeIndex, selectionBefore.phonemeIndex)
        XCTAssertEqual(after.generation, selectionBefore.generation)

        // The pronunciation automation quantization: out-of-range and
        // fractional finite values take their nearest row (exact
        // integers pass through), and the quantized index is what the
        // mirror shows — automation, GetParameter and the selection can
        // never disagree.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: 99, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 98, "above the range clamps to row 98")
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: -1, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 0, "below the range clamps to row 0")
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: 3.5, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 4, "a fractional value rounds half away from zero")
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                   value: AUValue(Pronunciation.p.rawValue).nextDown,
                                                   offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.p.rawValue),
                       "the Float immediately below 28 still selects /p/ (row 28)")

        // Out-of-range finite values are accepted but clamped to the
        // static ranges, and the clamp is what the mirror shows — except
        // the body mix, which normalizes every finite value to 0.
        let jawRange = range(of: CHIMERA_PARAM_JAW)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_JAW, value: 99))
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue), jawRange.upperBound)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_JAW, value: -99))
        XCTAssertEqual(engine.mirroredSlot(CHIMERA_PARAM_JAW.rawValue), jawRange.lowerBound)
        XCTAssertTrue(engine.enqueueBodyMix(gender: 2.0, age: -1.0))
        XCTAssertEqual(engine.mirroredSlot(0), 0, "the out-of-range gender normalizes to 0")
        XCTAssertEqual(engine.mirroredSlot(1), 0, "the out-of-range age normalizes to 0")
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: -5, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 0)
    }

    /// The pronunciation mirror moves only after the queue accepted the
    /// event: once the schedule ring is full, further pronunciation
    /// schedules refuse without changing what GetParameter and the UI
    /// read — never a phantom selection for an event that was dropped.
    func testFullRingRefusalDoesNotMirrorThePronunciationSelection() {
        let engine = ChimeraRenderEngine()
        // A far-future offset never comes due, so the fill events stay
        // queued and the ring stays full without any render.
        let farOffset = AUAudioFrameCount(1_000_000)
        for _ in 0..<ChimeraRenderEngine.scheduleCapacity {
            XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                       value: 10, offsetSampleFrame: farOffset),
                          "the fill must consume the whole ring")
        }
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 10)
        let generationBefore = engine.mirroredSelection().generation

        // The ring is full: a different pronunciation refuses, and the
        // mirror keeps the queued selection exactly.
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                    value: 20, offsetSampleFrame: farOffset))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 10,
                       "a refused schedule must not move the mirror")
        XCTAssertEqual(engine.mirroredSelection().generation, generationBefore,
                       "a refused schedule must not bump the generation")
    }

    /// Fixed male: every producer path normalizes finite GENDER/AGE
    /// values to 0 — immediate writes, the atomic body-mix command,
    /// scheduled immediate events and scheduled ramps — and the mirror
    /// shows the normalized target the moment each producer accepts it.
    /// The render then lands the same zeros on the engine.
    func testBodyMixValuesNormalizeToZeroOnEveryProducerPath() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_GENDER, value: 0.7))
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertTrue(engine.enqueueParameter(CHIMERA_PARAM_AGE, value: 0.9))
        XCTAssertEqual(engine.mirroredSlot(1), 0)
        XCTAssertTrue(engine.scheduleParameterEvent(address: AUParameterAddress(CHIMERA_PARAM_GENDER.rawValue),
                                                   value: 1.0, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(0), 0)

        // A ramp's endpoints normalize before queueing (so the whole ramp
        // is a constant-0 line); a ramp is a moving target, so the mirror
        // only moves at render time — to the same 0.
        XCTAssertTrue(engine.scheduleRampEvent(address: AUParameterAddress(CHIMERA_PARAM_AGE.rawValue),
                                              startValue: 0.2, endValue: 0.8,
                                              durationInFrames: 128, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(1), 0)

        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 512))
        var time: AUEventSampleTime = 0
        _ = Driver.render(engine, frames: 512, timestamp: &time)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_GENDER), 0)
        XCTAssertEqual(chimera_get_parameter(engine.engine!, CHIMERA_PARAM_AGE), 0)
        XCTAssertEqual(engine.mirroredSlot(0), 0)
        XCTAssertEqual(engine.mirroredSlot(1), 0)
    }

    /// The pronunciation address accepts every exact raw catalog index
    /// 0...98 — the whole expanded catalog schedules and mirrors.
    func testPronunciationAddressAcceptsTheFullCatalogRange() {
        let engine = ChimeraRenderEngine()
        for phoneme in Pronunciation.allCases {
            let value = AUValue(phoneme.rawValue)
            XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciation,
                                                       value: value, offsetSampleFrame: 0),
                          "row \(phoneme.rawValue) (\(phoneme.ipa)) must schedule")
            XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(phoneme.rawValue),
                           "row \(phoneme.rawValue) mirrors its accepted target")
        }
        XCTAssertEqual(engine.droppedCommandCount, 0)
    }

    func testOptimisticSelectionBumpPreservesTheStartedBit() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 512))
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 128, timestamp: &time)
        XCTAssertTrue(engine.mirroredSelection().isStarted, "the preview is sounding")

        // A UI selection while the voice sounds: the bump must keep the
        // started bit set and keep the reader consistent.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.iy))
        let snapshot = engine.mirroredSelection()
        XCTAssertEqual(snapshot.phonemeIndex, UInt32(Pronunciation.iy.rawValue))
        XCTAssertTrue(snapshot.isStarted, "the started bit survived the optimistic bump")
        XCTAssertGreaterThanOrEqual(snapshot.generation, 1)
    }
}
