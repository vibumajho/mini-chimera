/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// Allocation lifecycle, defaults, the mirror, and the bridge queue.
final class MirrorAndLifecycleTests: XCTestCase {
    func testAllocateRejectsInvalidConfiguration() {
        let engine = ChimeraRenderEngine()
        XCTAssertFalse(engine.isAllocated)
        XCTAssertFalse(engine.allocateRenderResources(sampleRate: 0, maximumFrames: 512))
        XCTAssertFalse(engine.allocateRenderResources(sampleRate: -44100, maximumFrames: 512))
        XCTAssertFalse(engine.allocateRenderResources(sampleRate: .nan, maximumFrames: 512))
        XCTAssertFalse(engine.allocateRenderResources(sampleRate: .infinity, maximumFrames: 512))
        XCTAssertFalse(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 0))
        XCTAssertFalse(engine.isAllocated)
    }

    func testDefaultsSeedTheMirror() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 4096))
        // Engine parameters 0...28 mirror the engine's own defaults.
        for slot in 0..<ChimeraAudioMirrorSlot.parameterCount {
            XCTAssertEqual(engine.mirroredSlot(slot),
                           chimera_parameter_default(ChimeraParameter(rawValue: slot)),
                           "slot \(slot) default")
        }
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1)
        // The fresh male body's default speaking pitch.
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), 112)
        // The default selection is Pronunciation index 0, at generation 0,
        // silent.
        let snapshot = engine.mirroredSelection()
        XCTAssertEqual(snapshot.phonemeIndex, 0)
        XCTAssertEqual(snapshot.generation, 0)
        XCTAssertFalse(snapshot.isStarted)
        XCTAssertEqual(engine.mirroredSelectedPhoneme, .aa)
        XCTAssertEqual(engine.droppedCommandCount, 0)
    }

    func testReallocationRestoresTheAcceptedPatch() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 4096))
        var time: AUEventSampleTime = 0
        // A parameter through the command queue, a gain through a
        // scheduled parameter event, a selection, and a manual pitch.
        XCTAssertTrue(engine.enqueueParameter(ChimeraParameter(rawValue: 12), value: 2.75))
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.iy))
        XCTAssertTrue(engine.enqueueManualPitch(hz: 233))
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.masterGain,
                                                   value: 1.5, offsetSampleFrame: 0))
        _ = Driver.render(engine, frames: 64, timestamp: &time)
        let beforeGain = engine.mirroredSlot(ChimeraAudioMirrorSlot.gain)
        let beforeParam = engine.mirroredSlot(12)
        let beforePitch = engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch)
        let beforeSelection = engine.mirroredSelection()
        XCTAssertEqual(beforeGain, 1.5, accuracy: 1e-6)
        XCTAssertEqual(beforeSelection.phonemeIndex, UInt32(Pronunciation.iy.rawValue))

        // A rate change re-allocates the engine instance; the patch comes
        // back from the mirror, and the selection generation continues.
        engine.deallocateRenderResources()
        XCTAssertFalse(engine.isAllocated)
        engine.deallocateRenderResources() // idempotent
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 2048))
        XCTAssertEqual(engine.mirroredSlot(12), beforeParam)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), beforeGain)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch), beforePitch)
        let afterSelection = engine.mirroredSelection()
        XCTAssertEqual(afterSelection.phonemeIndex, beforeSelection.phonemeIndex)
        XCTAssertEqual(afterSelection.generation, beforeSelection.generation)
        XCTAssertFalse(afterSelection.isStarted)
    }

    func testFirstReallocationAfterBareAllocateSeedsDefaults() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        engine.deallocateRenderResources()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        // No patch was ever accepted, so the defaults are back.
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.gain), 1)
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, 0)
    }

    func testUnallocatedRenderZeroesAndReports() {
        let engine = ChimeraRenderEngine()
        let box = BufferListBox(frameCapacity: 128)
        let prefill = UnsafeMutableAudioBufferListPointer(box.list)[0].mData!
        prefill.assumingMemoryBound(to: Float.self).update(repeating: 0.5, count: 128)
        let status = engine.render(frameCount: 128, timestampSampleTime: 0, output: box.list, events: nil)
        XCTAssertEqual(status, kAudioUnitErr_Uninitialized)
        XCTAssertEqual(box.left(), Array(repeating: Float(0), count: 128))
    }

    func testZeroFrameRenderIsNoErr() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        var time: AUEventSampleTime = 0
        let result = Driver.render(engine, frames: 0, timestamp: &time)
        XCTAssertEqual(result.status, noErr)
    }

    func testOversizedBlockIsRejected() {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 64))
        var time: AUEventSampleTime = 0
        let result = Driver.render(engine, frames: 65, timestamp: &time)
        XCTAssertEqual(result.status, kAudioUnitErr_TooManyFramesToProcess)
    }

    func testQueueRefusalIsCounted() {
        let engine = ChimeraRenderEngine()
        // Fill the whole 1024-slot queue from the producer side.
        var accepted = 0
        for _ in 0..<ChimeraRenderEngine.queueCapacity {
            if engine.enqueueManualPitch(hz: 220) { accepted += 1 }
        }
        XCTAssertEqual(accepted, Int(ChimeraRenderEngine.queueCapacity))
        XCTAssertFalse(engine.enqueueManualPitch(hz: 220), "the full queue refuses")
        XCTAssertEqual(engine.droppedCommandCount, 1)
        // A render drains everything bounded; the queue accepts again.
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        var time: AUEventSampleTime = 0
        _ = Driver.render(engine, frames: 32, timestamp: &time)
        XCTAssertTrue(engine.enqueueManualPitch(hz: 220))
        XCTAssertEqual(engine.droppedCommandCount, 1)
    }

    func testPronunciationCatalogIsEngineOrdered() {
        // The engine cross-checks at allocation; pin the invariant here
        // so a drift fails loudly at allocate time.
        XCTAssertEqual(chimera_arpabet_count(), 39)
        for index in 0..<39 {
            let symbol = String(cString: chimera_arpabet_symbol(UInt32(index))!)
            XCTAssertEqual(symbol, Pronunciation(rawValue: UInt8(index))?.twoLetter)
        }
    }
}
