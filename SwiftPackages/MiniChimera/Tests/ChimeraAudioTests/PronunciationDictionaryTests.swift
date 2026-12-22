/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// The pronunciation dictionary parameter (address `0x8002`, mirror slot
/// 31): seeded at 76 (the ARPABET dictionary), settable to the exact
/// ARPABET value only, preserved across (re)allocation, carried by the
/// `selectPhoneme` emission, and never applied from a wrong-dictionary
/// stream.
final class PronunciationDictionaryTests: XCTestCase {
    private var engine: ChimeraRenderEngine!
    private var time: AUEventSampleTime = 0

    override func setUp() {
        super.setUp()
        engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 2048))
        time = 0
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    /// Renders one block from the ring alone, collecting MIDI output.
    @discardableResult
    private func renderRing(collector: CollectingEmitter? = nil, frames: Int = 128) -> [Float] {
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames),
                                   timestamp: &time, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    /// One complete incoming NRPN transaction on channel 0 with the given
    /// dictionary byte and phoneme.
    private func nrpnStream(dictionary: UInt8, phoneme: Pronunciation,
                            channel: UInt8 = 0) -> [(status: UInt8, d1: UInt8, d2: UInt8)] {
        var stream: [(UInt8, UInt8, UInt8)] = []
        PronunciationNRPN.forEachMessage(for: phoneme, dictionary: dictionary, channel: channel) {
            stream.append(($0.status, $0.controller, $0.value))
        }
        return stream
    }

    private func renderMIDI(_ stream: [(status: UInt8, d1: UInt8, d2: UInt8)],
                            collector: CollectingEmitter? = nil) {
        let specs = stream.map { EventSpec.midi(time, status: $0.status, d1: $0.d1, d2: $0.d2) }
        let list = buildEventList(specs)
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 128, timestamp: &time,
                                   events: list.map { UnsafePointer($0) }, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
    }

    // MARK: metadata and the seeded default

    func testAddressAndMirrorSlotConstants() {
        XCTAssertEqual(ChimeraAudioAddress.pronunciationDictionary, 0x8002)
        XCTAssertEqual(ChimeraAudioAddress.pronunciationDictionaryMinimum, 0)
        XCTAssertEqual(ChimeraAudioAddress.pronunciationDictionaryMaximum, 127)
        XCTAssertEqual(ChimeraAudioAddress.pronunciationDictionaryDefault, 76)
        XCTAssertEqual(ChimeraAudioAddress.pronunciationDictionaryDefault,
                       Float(Pronunciation.arpabetDictionary))
        XCTAssertEqual(ChimeraAudioMirrorSlot.dictionary, 31)
        XCTAssertEqual(ChimeraAudioMirrorSlot.count, 32)
    }

    func testMirrorSeedsTheARPABETDictionaryBeforeAnyAllocation() {
        let fresh = ChimeraRenderEngine()
        XCTAssertEqual(fresh.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76,
                       "the dictionary mirror is seeded before the first allocation")
        XCTAssertEqual(fresh.selectedDictionary, Pronunciation.arpabetDictionary)
    }

    func testDefaultsSeedTheDictionary() {
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76,
                       "the allocation seeds and keeps the ARPABET dictionary")
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)
    }

    // MARK: exact validation

    func testScheduleAcceptsOnlyTheExactARPABETDictionary() {
        // The exact supported value: accepted and mirrored optimistically.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                   value: 76, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        renderRing()

        // Every other whole number is refused: unsupported dictionaries
        // are never accepted, let alone treated as ARPABET.
        for other: AUValue in [0, 1, 75, 77, 100, 127, -1, 200] {
            XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                         value: other, offsetSampleFrame: 0),
                           "dictionary \(other) must be refused")
        }
        // Fractional and non-finite values are refused too.
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                     value: 76.5, offsetSampleFrame: 0))
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                     value: .nan, offsetSampleFrame: 0))
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                     value: .infinity, offsetSampleFrame: 0))
        XCTAssertFalse(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                     value: -.infinity, offsetSampleFrame: 0))
        // Nothing was queued (refusals happen before the ring) and the
        // mirror still holds exactly the accepted value.
        XCTAssertEqual(engine.droppedCommandCount, 0)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)
        XCTAssertEqual(engine.mirroredSelection().generation, 0,
                       "a dictionary refusal never touches the selection")
    }

    func testScheduledDictionaryEventAppliesAtItsOffsetWithoutDisturbance() {
        let before = renderRing(frames: 32)
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                   value: 76, offsetSampleFrame: 16))
        let after = renderRing(frames: 128)
        XCTAssertEqual(after.count, 128)
        XCTAssertEqual(before, Array(after[0..<32]), "the dictionary event disturbs no audio")
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
    }

    func testDictionaryRampIsRefused() {
        // A dictionary is a selection, not a modulation target.
        XCTAssertFalse(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                startValue: 76, endValue: 76,
                                                durationInFrames: 64, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        renderRing()
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
    }

    func testZeroDurationDictionaryRampBehavesLikeTheImmediateSet() {
        // A zero-duration ramp is an immediate set: validated exactly like
        // the direct path.
        XCTAssertTrue(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                               startValue: 76, endValue: 76,
                                               durationInFrames: 0, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        XCTAssertFalse(engine.scheduleRampEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                startValue: 75, endValue: 75,
                                                durationInFrames: 0, offsetSampleFrame: 0))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        renderRing()
    }

    // MARK: host list events (no producer validation upstream)

    func testHostListDictionaryEventAppliesExactValueOnly() {
        // A wrong value from a host event list is ignored: no state, no
        // mirror write.
        let wrong = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciationDictionary, value: 75),
            .parameter(time, address: ChimeraAudioAddress.pronunciationDictionary, value: 76.5),
            .parameter(time, address: ChimeraAudioAddress.pronunciationDictionary, value: .nan),
        ])
        defer { freeEventList(wrong) }
        let result = Driver.render(engine, frames: 64, timestamp: &time,
                                   events: wrong.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76,
                       "a wrong dictionary is ignored, never applied")
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)

        // The exact value applies (a host-sourced change mirrors at
        // render).
        let exact = buildEventList([
            .parameter(time, address: ChimeraAudioAddress.pronunciationDictionary, value: 76),
        ])
        defer { freeEventList(exact) }
        _ = Driver.render(engine, frames: 64, timestamp: &time,
                          events: exact.map { UnsafePointer($0) })
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)
    }

    func testHostListDictionaryRampIsIgnored() {
        let list = buildEventList([
            .ramp(time, address: ChimeraAudioAddress.pronunciationDictionary,
                  value: 76, ramp: 32),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: 128, timestamp: &time,
                                   events: list.map { UnsafePointer($0) })
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76)
    }

    // MARK: preservation across allocation

    func testDictionarySurvivesDeallocateAndReallocation() {
        // The accepted target is set before, between and after
        // reconfigurations: neither release nor re-allocation may reset
        // the mirror slot or the render-side emission dictionary.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                   value: 76, offsetSampleFrame: 0))
        renderRing(frames: 32)
        engine.deallocateRenderResources()
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76,
                       "the dictionary survives the release")
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 48000, maximumFrames: 512))
        XCTAssertEqual(engine.mirroredSlot(ChimeraAudioMirrorSlot.dictionary), 76,
                       "the dictionary survives the re-allocation")
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)
    }

    // MARK: the selectPhoneme emission carries the selected dictionary

    func testUISelectEmitsSixMessagesWithTheSelectedDictionary() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw, emitMIDI: true, channel: 3))
        let blockTimestamp: AUEventSampleTime = 88_200
        time = blockTimestamp
        renderRing(collector: collector, frames: 256)
        XCTAssertEqual(collector.count, 6, "exactly one six-message emission")
        XCTAssertEqual(collector.entries.map(\.message),
                       PronunciationNRPN.messages(for: .uw, dictionary: 76, channel: 3),
                       "CC6 carries the selected (ARPABET) dictionary")
        XCTAssertTrue(collector.entries.allSatisfy { $0.sampleTime == blockTimestamp })
    }

    func testHostChangesNeverEmitAndWrongDictionaryStreamsNeverApply() {
        let collector = CollectingEmitter()
        // Incoming stream under a wrong dictionary: ignored wholesale, no
        // echo, no selection change.
        let before = engine.mirroredSelection()
        renderMIDI(nrpnStream(dictionary: 75, phoneme: .er), collector: collector)
        renderMIDI(nrpnStream(dictionary: 77, phoneme: .iy), collector: collector)
        XCTAssertEqual(collector.count, 0, "incoming NRPN never echoes")
        let after = engine.mirroredSelection()
        XCTAssertEqual(after.phonemeIndex, before.phonemeIndex,
                       "a wrong-dictionary phoneme is never applied")
        XCTAssertEqual(after.generation, before.generation)

        // The dictionary parameter itself never emits either.
        XCTAssertTrue(engine.scheduleParameterEvent(address: ChimeraAudioAddress.pronunciationDictionary,
                                                   value: 76, offsetSampleFrame: 0))
        renderRing(collector: collector)
        XCTAssertEqual(collector.count, 0, "host parameter changes never emit")

        // The correct dictionary still selects.
        renderMIDI(nrpnStream(dictionary: Pronunciation.arpabetDictionary, phoneme: .er))
        XCTAssertEqual(engine.mirroredSelection().phonemeIndex, UInt32(Pronunciation.er.rawValue))
    }

    func testSelectPhonemeCommandCarriesTheDictionaryInAuxiliaryBits() throws {
        // The producer stamps the mirror's selected dictionary into the
        // command's bits 16...23; the render emits exactly that byte.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.ao, emitMIDI: true, channel: 1))
        // Drain the queued command manually: the render applies it.
        let collector = CollectingEmitter()
        renderRing(collector: collector)
        XCTAssertEqual(collector.entries.map(\.message),
                       PronunciationNRPN.messages(for: .ao, dictionary: 76, channel: 1))
        XCTAssertEqual(engine.selectedDictionary, Pronunciation.arpabetDictionary)
    }
}
