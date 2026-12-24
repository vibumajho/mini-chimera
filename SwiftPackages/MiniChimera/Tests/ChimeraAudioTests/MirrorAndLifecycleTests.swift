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

    /// The Swift catalog and the C engine's phoneme table are one: count,
    /// the NRPN dictionary constants, row-by-row IPA, X-SAMPA, base
    /// ARPAbet, the canonical ID ↔ AU index mapping in both directions,
    /// the original one-letter ARPAbet values and both index lookups, and
    /// the resolver's own acceptance of every row's IPA. (The allocation
    /// path cross-checks the same contract every time; this pins it with
    /// per-row failure messages.)
    func testPronunciationCatalogMatchesEngineTable() {
        XCTAssertEqual(chimera_phoneme_count(), UInt32(Pronunciation.allCases.count))
        XCTAssertEqual(chimera_phoneme_count(), 99)
        // The wire dictionary IDs are the protocol's own: IPA 127 and
        // ARPABET 76 — the latter also the engine's exported
        // CHIMERA_NRPN_DICTIONARY_ARPABET constant.
        XCTAssertEqual(PronunciationDictionary.ipa.rawValue, 127)
        XCTAssertEqual(PronunciationDictionary.arpabet.rawValue, UInt8(CHIMERA_NRPN_DICTIONARY_ARPABET))
        for phoneme in Pronunciation.allCases {
            let index = Int(phoneme.rawValue)
            let message = "\(index) \(phoneme.ipa)"
            let ipaC = chimera_phoneme_ipa(UInt32(index))
            XCTAssertNotNil(ipaC, message)
            if let ipaC {
                XCTAssertEqual(String(cString: ipaC), phoneme.ipa, message)
            }
            let xSampaC = chimera_phoneme_xsampa(UInt32(index))
            XCTAssertNotNil(xSampaC, message)
            if let xSampaC {
                XCTAssertEqual(String(cString: xSampaC), phoneme.xSampa, message)
            }
            if let arpabet = phoneme.arpabet {
                let arpabetC = chimera_phoneme_arpabet(UInt32(index))
                XCTAssertNotNil(arpabetC, message)
                if let arpabetC {
                    XCTAssertEqual(String(cString: arpabetC), arpabet, message)
                    XCTAssertEqual(chimera_phoneme_index(arpabet), Int32(index), message)
                }
            } else {
                XCTAssertNil(chimera_phoneme_arpabet(UInt32(index)),
                             "\(message): an IPA-only row has no base ARPAbet")
            }
            // The canonical IPA-number ID and the AU raw index agree
            // row by row in both directions.
            XCTAssertEqual(chimera_phoneme_id(UInt32(index)), phoneme.id,
                           "\(message): C canonical ID")
            XCTAssertEqual(chimera_phoneme_index_for_id(phoneme.id), Int32(index),
                           "\(message): C reverse canonical ID lookup")
            // The original one-letter ARPAbet values agree row by row
            // (-1 where the ARPAbet dictionary has no value), and each
            // byte resolves back to its row.
            let arpabetValue = phoneme.arpabetValue.map { Int32($0) } ?? -1
            XCTAssertEqual(chimera_phoneme_arpabet_value(UInt32(index)), arpabetValue, message)
            if let oneLetter = phoneme.arpabetValue {
                XCTAssertEqual(chimera_phoneme_index_for_arpabet_value(UInt32(oneLetter)),
                               Int32(index), message)
            }
            XCTAssertEqual(chimera_phoneme_index(phoneme.ipa), Int32(index),
                           "\(message): the resolver accepts the row's canonical IPA")
            XCTAssertEqual(chimera_phoneme_valid(phoneme.ipa), 1,
                           "\(message): the engine would start the row's canonical IPA")
        }
        // Invalid-index and unknown-ID sentinels.
        XCTAssertEqual(chimera_phoneme_id(UInt32(Pronunciation.allCases.count)), 0)
        XCTAssertEqual(chimera_phoneme_index_for_id(0), -1)
    }

    /// Every string the render/preview paths hand the engine
    /// (`chimera_start`/`chimera_transition` receive `symbols[raw]`) is
    /// the row's canonical IPA, captured from the engine's own stable
    /// catalog — never an ARPAbet spelling.
    func testRenderCatalogStringsAreCanonicalIPA() throws {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 256))
        XCTAssertEqual(engine.symbols.count, Pronunciation.allCases.count)
        for phoneme in Pronunciation.allCases {
            let cString = try XCTUnwrap(engine.symbols[Int(phoneme.rawValue)],
                                        "row \(phoneme.rawValue)")
            XCTAssertEqual(String(cString: cString), phoneme.ipa,
                           "row \(phoneme.rawValue) renders through its canonical IPA")
        }
        // A second allocation re-captures the same catalog.
        engine.deallocateRenderResources()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 256))
        XCTAssertEqual(engine.symbols.count, Pronunciation.allCases.count)
        XCTAssertEqual(String(cString: engine.symbols[98]), Pronunciation.rhoticSchwa.ipa)
    }
}
