/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * The render kernel's preview MIDI output: the exact wire sequence at the
 * actual preview state transitions — start (the six-message phoneme NRPN
 * snapshot, bend, note-on), stop, repeated start, host takeover, CC120
 * panic, reset, the non-finite watchdog, the representable boundary,
 * live retunes, and the owed-cleanup retry that keeps a refused
 * transport from ever stranding a note on the receiver. Tests read the
 * internal state through `@testable` as the render thread (the test
 * thread drives every render).
 */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

final class PreviewMIDIOutputTests: XCTestCase {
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

    // MARK: helpers

    /// Renders one block (no incoming events) through the collector.
    @discardableResult
    private func drain(frames: Int = 256, collector: CollectingEmitter? = nil) -> [Float] {
        let result = Driver.render(engine, frames: AUAudioFrameCount(frames),
                                   timestamp: &time, midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    /// Renders one block with a MIDI event at a block-relative offset.
    @discardableResult
    private func drainMIDI(_ offset: Int, status: UInt8, d1: UInt8, d2: UInt8,
                           collector: CollectingEmitter? = nil) -> [Float] {
        let list = buildEventList([
            .midi(time + AUEventSampleTime(offset), status: status, d1: d1, d2: d2),
        ])
        defer { freeEventList(list) }
        let result = Driver.render(engine, frames: AUAudioFrameCount(512),
                                   timestamp: &time, events: list.map { UnsafePointer($0) },
                                   midiCollector: collector)
        XCTAssertEqual(result.status, noErr)
        return result.left
    }

    private func noteOn(_ n: UInt8, channel: UInt8 = 0, velocity: UInt8 = 100) -> UInt8 {
        MIDI.noteOn(channel: channel, note: n, velocity: velocity)
    }

    private func noteOff(_ n: UInt8, channel: UInt8 = 0) -> UInt8 {
        MIDI.noteOff(channel: channel)
    }

    private func control(_ controller: UInt8, _ value: UInt8, channel: UInt8 = 0) -> UInt8 {
        MIDI.control(channel: channel)
    }

    /// The expected preview-start transaction for `hz` previewing
    /// `phoneme`, in wire order: the phoneme's six-message NRPN
    /// snapshot, the bend, the note-on — 8 messages. Compared as the
    /// Equatable `MIDIChannelVoiceMessage` — tuples are not.
    private func expectedStart(_ hz: Double, phoneme: Pronunciation = .iy) -> [MIDIChannelVoiceMessage] {
        guard let (note, bend) = PreviewNoteMIDI.noteAndBend(forHz: hz) else {
            return []
        }
        var expected = PronunciationNRPN.messages(for: phoneme, channel: PreviewNoteMIDI.channel)
        expected.append(PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: bend))
        expected.append(PreviewNoteMIDI.noteOnMessage(channel: PreviewNoteMIDI.channel, note: note))
        return expected
    }

    /// The cleanup pair: the note-off once, then the center bend.
    private func cleanup(_ note: UInt8) -> [MIDIChannelVoiceMessage] {
        [PreviewNoteMIDI.noteOffMessage(channel: PreviewNoteMIDI.channel, note: note),
         PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel,
                                     bend: PreviewNoteMIDI.centerBend)]
    }

    /// The collector's delivered messages (Equatable comparison type).
    private func messages(_ collector: CollectingEmitter) -> [MIDIChannelVoiceMessage] {
        collector.entries.map(\.message)
    }

    // MARK: the start/stop transaction

    func testPreviewStartEmitsSnapshotBendAndNoteOnAtBlockTimestamp() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        let blockTimestamp: AUEventSampleTime = 44100
        time = blockTimestamp
        drain(frames: 256, collector: collector)

        XCTAssertEqual(messages(collector), expectedStart(220),
                       "the phoneme snapshot first, then the bend, the note-on")
        XCTAssertEqual(collector.count, 8,
                       "six snapshot messages, the bend, the note-on")
        XCTAssertEqual(Array(messages(collector).prefix(6)),
                       PronunciationNRPN.messages(for: .iy, channel: PreviewNoteMIDI.channel),
                       "the initial snapshot precedes the note")
        XCTAssertTrue(collector.entries.allSatisfy { $0.sampleTime == blockTimestamp },
                      "every message at the command's sample offset (the block timestamp)")
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57,
                       "220 Hz is note 57; the receiver holds it")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
        XCTAssertEqual(engine.voice.previewActive, true)

        // A cycle with no preview event emits nothing further — in
        // particular no duplicate snapshot.
        drain(frames: 256, collector: collector)
        XCTAssertEqual(collector.count, 8, "no duplicate output on a quiet cycle")
    }

    func testPreviewStopEmitsNoteOffThenCenterBendOnce() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 440))
        drain(frames: 128, collector: collector)
        collector.reset()

        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(69),
                       "the normal release: note-off once, then the center bend")
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
        collector.reset()

        // A further quiet cycle emits nothing; a stale stop is a no-op.
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(collector.count, 0, "a stale stop emits nothing")
    }

    func testRepeatedPreviewStartReplacesTheEmittedNoteExactlyOnce() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        collector.reset()

        // A second accepted start on the still-active preview releases
        // the emitted note exactly once, then plays the full new
        // transaction — snapshot and all, for the NEW phoneme.
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 330))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(57) + expectedStart(330, phoneme: .aa),
                       "note-off + center bend for the old note, then snapshot + bend + note-on")
        XCTAssertEqual(collector.count, 10)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 64, "330 Hz is note 64")

        // Stopping releases only the new note.
        collector.reset()
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(64))
    }

    // MARK: the cancellation paths

    func testHostNoteOnTakeoverCleansUpAtTheEventOffsetAndStaleStopIsSilent() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 440))
        drain(frames: 128, collector: collector)
        collector.reset()

        // The host note-on arrives 100 frames into the block: the
        // takeover cleanup stamps exactly there.
        let blockTimestamp = time
        drainMIDI(100, status: noteOn(69), d1: 69, d2: 100, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(69),
                       "the takeover releases the preview's note exactly once")
        XCTAssertEqual(collector.entries.map(\.sampleTime),
                       Array(repeating: blockTimestamp + 100, count: 2),
                       "the cleanup lands at the takeover's sample offset")
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69))

        // The stale preview stop after the takeover emits nothing.
        collector.reset()
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 256, collector: collector)
        XCTAssertEqual(collector.count, 0, "a stale stop after a takeover emits nothing")
        XCTAssertEqual(engine.voice.audibleIdentity, VoiceState.identity(channel: 0, note: 69),
                       "the host note keeps sounding")
    }

    func testCC120PanicCleansUpTheEmittedNote() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        collector.reset()

        let blockTimestamp = time
        drainMIDI(50, status: control(120, 0, channel: 3), d1: 120, d2: 0, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(57),
                       "CC120 on any channel releases the preview's note")
        XCTAssertEqual(collector.entries.map(\.sampleTime),
                       Array(repeating: blockTimestamp + 50, count: 2))
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertNil(engine.voice.topIdentity(), "CC120 cleared every note")
    }

    func testResetCommandCleansUpTheEmittedNote() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        collector.reset()

        XCTAssertTrue(engine.enqueueReset())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(57))
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertEqual(engine.voice.bends[0], 8192, "the reset cleared the bends")
    }

    func testNonfiniteWatchdogCleansUpTheEmittedNote() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57)
        collector.reset()

        // The watchdog recovery (the segment render's non-finite branch):
        // the engine reset clears the preview, and the receiver's note is
        // cleaned up exactly once at the segment's sample time.
        engine.recoverFromNonFiniteSegment(at: time + 33, midiEmitter: { message, sampleTime in
            collector.receive(message, at: sampleTime)
        })
        XCTAssertEqual(messages(collector), cleanup(57))
        XCTAssertEqual(collector.entries.map(\.sampleTime),
                       Array(repeating: time + 33, count: 2))
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
        XCTAssertNil(engine.voice.audibleIdentity)
        XCTAssertEqual(engine.amplitude, 1)
    }

    // MARK: the representable boundary

    func testUnrepresentableStartWithholdsOutputAndReportsTheBoundary() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 5))
        drain(frames: 256, collector: collector)
        XCTAssertEqual(collector.count, 0, "a 5 Hz preview records nothing rather than a wrong pitch")
        XCTAssertEqual(engine.previewMIDIUnrepresentableCount, 1, "the boundary is reported")
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertTrue(engine.voice.previewActive, "the local preview still sounds")
        XCTAssertTrue(engine.mirroredSelection().isStarted)
    }

    func testBoundaryEntryAndExitDuringOneActivePreview() {
        let collector = CollectingEmitter()
        // Start unrepresentable, become representable mid-preview: the
        // output starts then (full transaction).
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 5))
        drain(frames: 128, collector: collector)
        collector.reset()

        XCTAssertTrue(engine.enqueueManualPitch(hz: 220))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), expectedStart(220),
                       "entering the representable range starts the output (snapshot included)")
        XCTAssertEqual(collector.count, 8)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57)

        // Leave the range again mid-preview: the emitted note is cleaned
        // up, the local audio continues.
        collector.reset()
        XCTAssertTrue(engine.enqueueManualPitch(hz: 4))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(57))
        XCTAssertEqual(engine.previewMIDIUnrepresentableCount, 2)
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertTrue(engine.voice.previewActive)

        // Re-enter: the output starts again, exactly once.
        collector.reset()
        XCTAssertTrue(engine.enqueueManualPitch(hz: 300))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), expectedStart(300))
        XCTAssertEqual(collector.count, 8)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 62, "300 Hz is note 62")
    }

    // MARK: live retunes

    func testLivePitchSameNoteUpdatesBendOnly() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 440))
        drain(frames: 128, collector: collector)
        collector.reset()

        XCTAssertTrue(engine.enqueueManualPitch(hz: 450))
        drain(frames: 128, collector: collector)
        guard let (note, bend) = PreviewNoteMIDI.noteAndBend(forHz: 450) else {
            return XCTFail("450 Hz is representable")
        }
        XCTAssertEqual(note, 69, "450 Hz keeps the nearest note")
        let bendMessage = PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: bend)
        XCTAssertEqual(messages(collector), [bendMessage],
                       "the same nearest note re-bends in place — no note-off, no new note-on")
        XCTAssertEqual(collector.count, 1)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 69)
    }

    func testLivePitchCrossingNoteReleasesOldStartsNew() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 440))
        drain(frames: 128, collector: collector)
        collector.reset()

        // 480 Hz crosses to a new nearest note: note-off old, then bend
        // and note-on new, with the cleanup exactly once.
        XCTAssertTrue(engine.enqueueManualPitch(hz: 480))
        drain(frames: 128, collector: collector)
        guard let (newNote, newBend) = PreviewNoteMIDI.noteAndBend(forHz: 480) else {
            return XCTFail("480 Hz is representable")
        }
        let bendMessage = PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: newBend)
        let on = PreviewNoteMIDI.noteOnMessage(channel: PreviewNoteMIDI.channel, note: newNote)
        XCTAssertEqual(messages(collector),
                       cleanup(69) + [bendMessage, on],
                       "note-off old + center bend, then bend + note-on new (no snapshot repeat)")
        XCTAssertEqual(collector.count, 4)
        XCTAssertEqual(engine.previewMIDIEmittedNote, newNote)
    }

    // MARK: the transport-refusal safety net

    func testRefusedCleanupRetriesAtNextCycleStartBeforeAnythingElse() {
        // The start delivers exactly its 8 messages (budget exhausted).
        let start = BudgetedEmitter(budget: 8)
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: start)
        XCTAssertEqual(start.count, 8)
        XCTAssertEqual(engine.previewMIDIRefusedCount, 0)

        // A stop whose cleanup the transport refuses: the note stays
        // owed, nothing is silently dropped.
        let full = BudgetedEmitter(budget: 0)
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: full)
        XCTAssertEqual(full.count, 0)
        XCTAssertEqual(full.refused.count, 2, "note-off and center bend were both refused")
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57, "the receiver still holds the note")
        XCTAssertEqual(engine.previewMIDIRefusedCount, 2)

        // The next cycle start re-attempts the owed cleanup FIRST.
        let retry = CollectingEmitter()
        drain(frames: 128, collector: retry)
        XCTAssertEqual(messages(retry), cleanup(57))
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertFalse(engine.voice.previewActive)
    }

    func testNoNewNoteOnWhileACleanupDebtIsOutstanding() {
        let start = BudgetedEmitter(budget: 8)
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: start)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57)

        // A repeated start whose cleanup is refused: no new note-on this
        // cycle — the receiver must never hold two preview notes.
        let full = BudgetedEmitter(budget: 0)
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 330))
        drain(frames: 128, collector: full)
        XCTAssertEqual(full.count, 0)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57, "the old note is still owed")
        XCTAssertTrue(engine.voice.previewActive, "the replacement preview sounds locally")

        // The next cycle start settles the debt, then plays the new
        // transaction: exactly one note-on, after the old note-off — the
        // replacement's own snapshot included.
        let retry = CollectingEmitter()
        drain(frames: 128, collector: retry)
        XCTAssertEqual(messages(retry), cleanup(57) + expectedStart(330, phoneme: .aa))
        XCTAssertEqual(engine.previewMIDIEmittedNote, 64)
    }

    func testRefusedEstablishmentRetriesWithTheSnapshotWithoutClaimingANote() {
        // The transport refuses the note-on (budget 7 = the snapshot and
        // the bend).
        let tight = BudgetedEmitter(budget: 7)
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: tight)
        XCTAssertEqual(tight.count, 7,
                       "the snapshot and the bend went out, the note-on was refused")
        XCTAssertEqual(tight.refused.map(\.controller), [57], "the refused message was the note-on")
        XCTAssertNil(engine.previewMIDIEmittedNote,
                     "a refused note-on is never claimed as emitted")
        XCTAssertEqual(engine.previewOutputRetry, .establish)

        // The next cycle start re-attempts the FULL transaction — the
        // snapshot rides again (idempotent for the decoder: the receiver
        // must end up with the phoneme plus exactly one note-on).
        let retry = CollectingEmitter()
        drain(frames: 128, collector: retry)
        XCTAssertEqual(messages(retry), expectedStart(220))
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57)
    }

    func testRefusedRetuneRetriesBendAndNoteOnWithoutSnapshot() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 440))
        drain(frames: 128, collector: collector)
        collector.reset()

        // The note-crossing retune loses its note-on (budget: note-off +
        // center bend only).
        let tight = BudgetedEmitter(budget: 2)
        XCTAssertTrue(engine.enqueueManualPitch(hz: 480))
        drain(frames: 128, collector: tight)
        XCTAssertEqual(messages(tight), cleanup(69), "the old note's cleanup went out")
        XCTAssertEqual(tight.refused.count, 1, "the retune's bend was refused; the note-on never sent")
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertEqual(engine.previewOutputRetry, .retune)

        // The cycle start completes the retune: bend + note-on, no
        // snapshot repeat (the receiver already holds it from the start —
        // a retune never re-sends the establishment).
        let retry = CollectingEmitter()
        drain(frames: 128, collector: retry)
        guard let (newNote, newBend) = PreviewNoteMIDI.noteAndBend(forHz: 480) else {
            return XCTFail("480 Hz is representable")
        }
        let bendMessage = PreviewNoteMIDI.bendMessage(channel: PreviewNoteMIDI.channel, bend: newBend)
        let on = PreviewNoteMIDI.noteOnMessage(channel: PreviewNoteMIDI.channel, note: newNote)
        XCTAssertEqual(messages(retry), [bendMessage, on])
        XCTAssertEqual(engine.previewMIDIEmittedNote, newNote)
    }

    // MARK: the no-echo invariant and order with the pronunciation echo

    func testIncomingNotesNeverEmitAndPronunciationCoexistsInOrder() {
        let collector = CollectingEmitter()
        // An incoming note plays; nothing is emitted for it.
        drainMIDI(0, status: noteOn(60), d1: 60, d2: 100, collector: collector)
        XCTAssertEqual(collector.count, 0, "incoming notes never echo")
        drainMIDI(0, status: noteOff(60), d1: 60, d2: 0, collector: collector)
        XCTAssertEqual(collector.count, 0)

        // One cycle can carry the pronunciation NRPN echo for the
        // selected phoneme and the preview's full establishment for its
        // OWN phoneme — echo + snapshot + bend + note-on — in command
        // order. The transport bound must cover both (14 messages): the
        // recording starts with the selected phoneme's echo and then
        // re-snapshots the previewed phoneme ahead of its note.
        XCTAssertTrue(engine.enqueueSelectedPhoneme(.uw, emitMIDI: true, channel: 0))
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 440))
        drain(frames: 256, collector: collector)
        let expected = PronunciationNRPN.messages(for: .uw, channel: 0)
            + expectedStart(440, phoneme: .aa)
        XCTAssertEqual(messages(collector), expected)
        XCTAssertEqual(collector.count, 14)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 69)

        // A same-cycle stop after the pronunciation echo is covered too.
        collector.reset()
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(69))
    }

    func testRepeatedStopsAndTakeoverNeverDuplicateNoteOffs() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        collector.reset()

        // Three queued stops apply in one cycle: only the first is
        // non-stale — exactly one note-off pair.
        XCTAssertTrue(engine.enqueuePreviewStop())
        XCTAssertTrue(engine.enqueuePreviewStop())
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(collector.entries.filter { $0.message.status & 0xF0 == 0x80 }.count, 1,
                       "exactly one note-off despite repeated stops")
        XCTAssertEqual(messages(collector), cleanup(57))
    }

    // MARK: the initial phoneme snapshot

    /// The initial snapshot follows the preview's OWN phoneme, not the
    /// current selection, and every accepted start re-snapshots: after a
    /// stop (the state is cleared), a new preview of another phoneme
    /// opens with that phoneme's snapshot exactly once.
    func testSnapshotTracksThePreviewedPhonemeAcrossStopsAndRestarts() {
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(Array(messages(collector).prefix(6)),
                       PronunciationNRPN.messages(for: .iy, channel: PreviewNoteMIDI.channel))
        collector.reset()

        // Stop: the preview output state — the snapshot subject with it —
        // clears; the release emits only the cleanup pair.
        XCTAssertTrue(engine.enqueuePreviewStop())
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), cleanup(57))
        collector.reset()

        // A quiet cycle after the stop emits nothing.
        drain(frames: 128, collector: collector)
        XCTAssertEqual(collector.count, 0, "a stopped preview re-emits nothing")

        // A new preview of another phoneme opens with ITS snapshot,
        // exactly once, ahead of its note.
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 330))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), expectedStart(330, phoneme: .aa))
        XCTAssertEqual(Array(messages(collector).prefix(6)),
                       PronunciationNRPN.messages(for: .aa, channel: PreviewNoteMIDI.channel))
        XCTAssertEqual(collector.count, 8)
    }

    /// A preview started while no receiver is installed claims nothing;
    /// the pending establishment replays the full transaction — snapshot
    /// included — when a receiver appears, exactly once.
    func testPendingEstablishmentReplaysSnapshotWhenReceiverAppears() {
        // Start with NO emitter at all: nothing delivered, nothing
        // claimed, the establishment stays pending.
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128)
        XCTAssertNil(engine.previewMIDIEmittedNote)
        XCTAssertEqual(engine.previewOutputRetry, .establish)

        // The next cycle with a receiver replays the full establishment:
        // the snapshot precedes the bend and note-on, and a further
        // quiet cycle adds nothing.
        let collector = CollectingEmitter()
        drain(frames: 128, collector: collector)
        XCTAssertEqual(messages(collector), expectedStart(220))
        XCTAssertEqual(collector.count, 8)
        XCTAssertEqual(engine.previewMIDIEmittedNote, 57)
        collector.reset()
        drain(frames: 128, collector: collector)
        XCTAssertEqual(collector.count, 0, "the replay happened exactly once")
    }

    /// The snapshot is subject to the same refusal economics as the rest
    /// of the establishment: with NO receiver nothing is emitted at all
    /// (the withheld establishment claims nothing), and the
    /// unrepresentable boundary still withholds the whole transaction —
    /// the snapshot never goes out without its note's representability.
    func testSnapshotWithheldWithoutReceiverOrRepresentation() {
        // No receiver: the establishment is attempted and refused as a
        // whole — nothing is emitted, nothing claimed.
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 220))
        drain(frames: 128)
        XCTAssertEqual(engine.previewMIDIRefusedCount, 0,
                       "a nil emitter is not a transport refusal; nothing was claimed")
        XCTAssertNil(engine.previewMIDIEmittedNote)
        engine.finalizePreviewMIDIOutput(midiEmitter: nil)

        // Unrepresentable start: the whole establishment — snapshot
        // included — is withheld rather than recording a wrong pitch.
        let collector = CollectingEmitter()
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 5))
        drain(frames: 128, collector: collector)
        XCTAssertEqual(collector.count, 0,
                       "no snapshot without a representable note; the output is withheld")
        XCTAssertEqual(engine.previewMIDIUnrepresentableCount, 1)
        XCTAssertNil(engine.previewMIDIEmittedNote)
    }
}
