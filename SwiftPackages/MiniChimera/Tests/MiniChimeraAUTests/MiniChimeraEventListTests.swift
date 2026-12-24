/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * MIDIEventList compatibility tests: the UMP input entry
 * (kMusicDeviceMIDIEventListSelect 0x0107) and the event-list output
 * property (kAudioUnitProperty_MIDIOutputEventListCallback 63) — driven
 * directly through the mc_* callbacks with a fake instance — the same
 * path the macOS AU dispatch exercises when a host calls
 * MusicDeviceMIDIEvent or sets an output property.
 */

import AudioToolbox
import ChimeraComponent
import ChimeraCore
import ChimeraEngine
import MiniChimeraAU
import XCTest

// MARK: - harness (self-contained; the other test files are not edited)

private final class EventListComponentBox {
    let impl: UnsafeMutableRawPointer
    private let fakeSelf: UnsafeMutableRawPointer
    private let fakeInstanceStorage: UnsafeMutableRawPointer

    init() {
        fakeSelf = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        fakeInstanceStorage = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        memset(fakeInstanceStorage, 0, 64)
        let instance = unsafeBitCast(fakeInstanceStorage, to: AudioComponentInstance.self)
        impl = mc_construct(fakeSelf, instance)!
    }

    deinit {
        mc_destruct(impl)
        fakeSelf.deallocate()
        fakeInstanceStorage.deallocate()
    }
}

private final class EventListRenderBox {
    let list: UnsafeMutablePointer<AudioBufferList>
    let raw: UnsafeMutableRawPointer
    let frameCapacity: Int

    init(frameCapacity: Int) {
        self.frameCapacity = frameCapacity
        let bytes = MemoryLayout<AudioBufferList>.stride + MemoryLayout<AudioBuffer>.stride
        raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioBufferList>.alignment)
        list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let view = UnsafeMutableAudioBufferListPointer(list)
        list.pointee.mNumberBuffers = 2
        for index in 0..<2 {
            view[index].mNumberChannels = 1
            view[index].mDataByteSize = UInt32(frameCapacity * MemoryLayout<Float>.stride)
            view[index].mData = UnsafeMutableRawPointer.allocate(byteCount: frameCapacity * MemoryLayout<Float>.stride,
                                                                 alignment: MemoryLayout<Float>.stride)
        }
    }

    deinit {
        let view = UnsafeMutableAudioBufferListPointer(list)
        for index in 0..<2 where view[index].mData != nil {
            view[index].mData!.deallocate()
        }
        raw.deallocate()
    }

    func plane(_ index: Int) -> [Float] {
        let view = UnsafeMutableAudioBufferListPointer(list)
        guard let data = view[index].mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: frameCapacity))
    }
}

/// Builds one in-memory MIDIProtocolID 1_0 MIDIEventList exactly as the
/// CoreMIDI layout rules demand (contiguous packets per
/// MIDIEventPacketNext) and hands its pointer to `body`.
func withEventList(protocolID: Int32 = 1,
                           packets: [(timestamp: UInt64, words: [UInt32])],
                           packetCountOverride: UInt32? = nil,
                           wordCountOverride: [UInt32]? = nil,
                           _ body: (UnsafePointer<MIDIEventList>) -> Void) {
    // Packet span per the MIDIEventPacketNext rule: header (timeStamp +
    // wordCount, 12 bytes) plus the words.
    let span = packets.reduce(0) { $0 + 12 + $1.words.count * 4 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: 8 + span, alignment: 8)
    raw.storeBytes(of: protocolID, as: Int32.self)
    raw.storeBytes(of: packetCountOverride ?? UInt32(packets.count), toByteOffset: 4, as: UInt32.self)
    var cursor = raw + 8
    for (index, packet) in packets.enumerated() {
        // The MIDIEventPacketNext rule leaves non-first packets 4-byte
        // aligned only: store the UInt64 timeStamp as two aligned words
        // instead of a checked (trapping) UInt64 store.
        cursor.storeBytes(of: UInt32(truncatingIfNeeded: packet.timestamp), as: UInt32.self)
        cursor.storeBytes(of: UInt32(truncatingIfNeeded: packet.timestamp >> 32),
                          toByteOffset: 4, as: UInt32.self)
        let wordCount = wordCountOverride?[safe: index] ?? UInt32(packet.words.count)
        cursor.storeBytes(of: wordCount, toByteOffset: 8, as: UInt32.self)
        for (wordIndex, word) in packet.words.enumerated() {
            cursor.storeBytes(of: word, toByteOffset: 12 + wordIndex * 4, as: UInt32.self)
        }
        cursor += 12 + packet.words.count * 4
    }
    body(raw.assumingMemoryBound(to: MIDIEventList.self))
    raw.deallocate()
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// One MIDI-1.0 channel-voice UMP word, the encoding the system produces
/// when converting legacy bytes: message type 2, group 0, full MIDI-1.0
/// status byte, two 7-bit data bytes.
func ump1(status: UInt8, data1: UInt8, data2: UInt8) -> UInt32 {
    (2 << 28) | (0 << 24) | UInt32(status) << 16 | UInt32(data1 & 0x7f) << 8 | UInt32(data2 & 0x7f)
}

/// A MIDI 2.0 channel-voice word (message type 4) — never claimed.
private func ump2Word() -> UInt32 {
    (4 << 28) | (0 << 24) | 0x5499_0000
}

// MARK: - the tests

final class MiniChimeraEventListTests: XCTestCase {
    private var box: EventListComponentBox!

    override func setUp() {
        super.setUp()
        box = EventListComponentBox()
    }

    override func tearDown() {
        box = nil
        super.tearDown()
    }

    // MARK: helpers

    private func initialize() -> OSStatus {
        mc_initialize(box.impl)
    }

    /// The component behind the box's impl pointer (what every mc_*
    /// callback borrows).
    private var component: MiniChimeraComponent {
        Unmanaged<MiniChimeraComponent>.fromOpaque(box.impl).takeUnretainedValue()
    }

    /// The UI's explicit phoneme send on the main thread (XCTest runs
    /// test methods on the main thread). The symbol is the phoneme's
    /// canonical IPA — "i" for IY.
    private func uiSelectIY() {
        let target = component // Sendable (@unchecked) snapshot for the hop
        MainActor.assumeIsolated {
            target.uiSelectPhoneme("i")
        }
    }

    /// The UI's hold-to-sound preview start on the main thread: accepted
    /// when it returns 0.
    @discardableResult
    private func uiStartPreview(_ hz: Float) -> Int32 {
        let target = component
        return MainActor.assumeIsolated {
            target.uiStartPreview("i", hz)
        }
    }

    /// The UI's preview release on the main thread.
    private func uiStopPreview() {
        let target = component
        MainActor.assumeIsolated {
            target.uiStopPreview()
        }
    }

    /// The mirror's started state on the main thread.
    @discardableResult
    private func uiIsStarted() -> Bool {
        let target = component
        return MainActor.assumeIsolated {
            target.uiIsStarted()
        }
    }

    @discardableResult
    private func render(frames: Int, sampleTime: Double) -> OSStatus {
        let buffers = EventListRenderBox(frameCapacity: frames)
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTime
        timestamp.mFlags = AudioTimeStampFlags.sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        let status = mc_render(box.impl, &flags, &timestamp, 0, UInt32(frames), buffers.list)
        if status == noErr {
            lastPlane = buffers.plane(0)
        }
        return status
    }

    private var lastPlane: [Float] = []

    private func getParameter(_ id: AudioUnitParameterID) -> Float {
        var value: AudioUnitParameterValue = -1
        XCTAssertEqual(mc_getParameter(box.impl, id, kAudioUnitScope_Global, 0, &value), noErr)
        return value
    }

    private func maxAbs(_ samples: [Float], _ range: Range<Int>) -> Float {
        range.filter { $0 < samples.count }.reduce(Float(0)) { max($0, abs(samples[$1])) }
    }

    private func rms(_ samples: [Float], _ range: Range<Int>) -> Double {
        var total = 0.0
        var count = 0
        for i in range where i < samples.count {
            total += Double(samples[i]) * Double(samples[i])
            count += 1
        }
        return count > 0 ? (total / Double(count)).squareRoot() : 0
    }

    /// The six pronunciation NRPN words for IY on channel 0, in protocol
    /// order (matches ChimeraCore's PronunciationNRPN message stream):
    /// CC6 carries the IPA dictionary (127), CC38 the shifted catalog
    /// index of IY (11 = raw index 10 + 1).
    private let iyWords: [UInt32] = [
        ump1(status: 0xB0, data1: 99, data2: 0),
        ump1(status: 0xB0, data1: 98, data2: 0),
        ump1(status: 0xB0, data1: 6, data2: 127),
        ump1(status: 0xB0, data1: 38, data2: 11),
        ump1(status: 0xB0, data1: 101, data2: 127),
        ump1(status: 0xB0, data1: 100, data2: 127),
    ]

    // MARK: input path

    func testEventListInputTwoPacketsWithOffsets() {
        XCTAssertEqual(initialize(), noErr)
        // Packet A (ts 0, base offset 100): the selection completes;
        // packet B (ts 3): the RPN null transaction end at offset 103.
        withEventList(packets: [
            (0, [iyWords[0], iyWords[1], iyWords[2], iyWords[3]]),
            (3, [iyWords[4], iyWords[5]]),
        ]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 100, list), noErr)
        }
        // The note arrives in a second list at a different base offset.
        withEventList(packets: [
            (0, [ump1(status: 0x90, data1: 69, data2: 100)]),
        ]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 200, list), noErr)
        }

        XCTAssertEqual(render(frames: 512, sampleTime: 0), noErr)
        // The packet timestamps were added to the base offsets: exact
        // silence before offset 100, the voice sounding after 200.
        XCTAssertEqual(maxAbs(lastPlane, 0..<100), 0, "silent until the first packet's offset")
        XCTAssertGreaterThan(rms(lastPlane, 250..<512), 0.002, "the note from the second list is audible")
        XCTAssertEqual(getParameter(0x8000), 10, "IY selected through the UMP NRPN stream")
        // A note-off through the same path releases cleanly.
        withEventList(packets: [
            (0, [ump1(status: 0x80, data1: 69, data2: 0)]),
        ]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), noErr)
        }
        XCTAssertEqual(render(frames: 512, sampleTime: 512), noErr)
    }

    func testEventListIgnoresUnsupportedWordsAndRejectsAbuse() {
        XCTAssertEqual(initialize(), noErr)
        let before = getParameter(0x8000)

        // Unsupported word types (MIDI 2.0 channel voice, system common)
        // are ignored without any state change or crash.
        withEventList(packets: [
            (0, [ump2Word(), (0 << 28) | 0x1234_5678, iyWords[0]]),
        ]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), noErr)
        }
        XCTAssertEqual(getParameter(0x8000), before, "no channel-voice word was decoded except the first CC")

        // MIDI 2.0 lists are refused: the AU does not claim them.
        withEventList(protocolID: 2, packets: [(0, [iyWords[0]])]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), kAudioUnitErr_InvalidPropertyValue)
        }
        // Absurd packet counts and per-packet word counts are refused.
        withEventList(packets: [(0, [iyWords[0]])], packetCountOverride: 100_000) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), kAudioUnitErr_InvalidParameterValue)
        }
        withEventList(packets: [(0, [iyWords[0]])], wordCountOverride: [65]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), kAudioUnitErr_InvalidParameterValue)
        }
        // A NULL list is an argument error.
        XCTAssertEqual(mc_midiEventList(box.impl, 0, nil), kAudio_ParamError)
    }

    // MARK: output path

    private final class EventListRecorder: @unchecked Sendable {
        struct Call {
            var sampleTime: AUEventSampleTime
            var cable: UInt8
            var protocolID: Int32
            var words: [UInt32]
            var timestamps: [UInt64]
        }

        private let lock = NSLock()
        private(set) var calls: [Call] = []

        func record(_ time: AUEventSampleTime, _ cable: UInt8, _ list: UnsafePointer<MIDIEventList>?) {
            lock.lock()
            defer { lock.unlock() }
            guard let list else { return }
            var words: [UInt32] = []
            var stamps: [UInt64] = []
            var cursor = UnsafeRawPointer(list).advanced(by: 8)
            for _ in 0..<Int(list.pointee.numPackets) {
                let wordCount = cursor.load(fromByteOffset: 8, as: UInt32.self)
                // Non-first packets can be 4-byte aligned (MIDIEventPacketNext
                // rule): assemble the UInt64 timeStamp from two words.
                let low = cursor.load(as: UInt32.self)
                let high = cursor.load(fromByteOffset: 4, as: UInt32.self)
                stamps.append(UInt64(low) | UInt64(high) << 32)
                for wordIndex in 0..<Int(wordCount) {
                    words.append(cursor.load(fromByteOffset: 12 + wordIndex * 4, as: UInt32.self))
                }
                cursor = cursor.advanced(by: 12 + Int(wordCount) * 4)
            }
            calls.append(Call(sampleTime: time, cable: cable,
                              protocolID: list.pointee.protocol.rawValue, words: words, timestamps: stamps))
        }
    }

    /// Keeps the installed block alive for the whole test: the component
    /// borrows the pointer (never consumes), matching the macOS router's
    /// contract, so the test owns the lifetime.
    private var blockKeepAlive: AnyObject?

    private func installEventListRecorder() -> EventListRecorder {
        let recorder = EventListRecorder()
        let block: @convention(block) (AUEventSampleTime, UInt8, UnsafePointer<MIDIEventList>?) -> OSStatus =
            { time, cable, list in
                recorder.record(time, cable, list)
                return noErr
            }
        let holder = unsafeBitCast(block, to: AnyObject.self)
        blockKeepAlive = holder
        var pointer = Unmanaged.passUnretained(holder).toOpaque()
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                      kAudioUnitScope_Global, 0, &pointer,
                                      UInt32(MemoryLayout<UnsafeRawPointer>.size)), noErr)
        return recorder
    }

    func testEventListOutputBlockDeliversSixUmpMessagesOnce() {
        let eventList = installEventListRecorder()
        XCTAssertEqual(initialize(), noErr)

        // The UI's explicit phoneme send: the engine's render drain emits
        // exactly the six-message pronunciation NRPN (channel 0),
        // delivered as one block call — the only MIDI-output transaction.
        uiSelectIY()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100), noErr)

        XCTAssertEqual(eventList.calls.count, 1, "exactly one event-list block call")
        if let call = eventList.calls.first {
            XCTAssertEqual(call.sampleTime, 44100, "the render call's sample time")
            XCTAssertEqual(call.cable, 0, "output number 0")
            XCTAssertEqual(call.protocolID, 1, "MIDIProtocolID 1_0")
            XCTAssertEqual(call.words, iyWords, "the six UMP words in protocol order")
            XCTAssertEqual(call.timestamps, Array(repeating: UInt64(0), count: 6),
                          "every packet at the cycle's sample offset")
        }

        // Clearing the property (a NULL block) means no output at all: the
        // queued selection still applies inside the engine, but no block is
        // called and nothing is delivered.
        var cleared: UnsafeRawPointer? = nil
        let clearStatus = withUnsafeMutablePointer(to: &cleared) { pointer in
            mc_setProperty(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                            kAudioUnitScope_Global, 0, UnsafeRawPointer(pointer),
                            UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }
        XCTAssertEqual(clearStatus, noErr)
        uiSelectIY()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 256), noErr)
        XCTAssertEqual(eventList.calls.count, 1, "a cleared block delivers nothing")

        // A reinstalled block resumes delivery with the same one-call shape.
        let resumed = installEventListRecorder()
        uiSelectIY()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 512), noErr)
        XCTAssertEqual(resumed.calls.count, 1, "the reinstalled block resumes")
        XCTAssertEqual(resumed.calls.first?.words, iyWords)
    }

    func testEventListPropertyInfoAndHostProtocolGate() {
        var size: UInt32 = 0
        var writable = DarwinBoolean(false)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                          kAudioUnitScope_Global, 0, &size, &writable), noErr)
        XCTAssertEqual(size, UInt32(MemoryLayout<UnsafeRawPointer>.size))
        XCTAssertTrue(writable.boolValue)

        var scratch = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(scratch.withUnsafeMutableBytes { raw in
            var ioSize = UInt32(16)
            return mc_getProperty(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                  kAudioUnitScope_Global, 0, raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidProperty, "write-only property")

        // HostMIDIProtocol is settable only before initialization.
        var one: UInt32 = 1
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol,
                                      kAudioUnitScope_Global, 0, &one, 4), noErr)
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol,
                                      kAudioUnitScope_Global, 0, &one, 4), kAudioUnitErr_Initialized)
    }

    // MARK: preview-note recording

    /// The pronunciation NRPN words for one phoneme on channel 0, in
    /// protocol order (the initial snapshot's six-message encoding). For
    /// IY this is exactly `iyWords`.
    private func nrpnWords(_ phoneme: Pronunciation) -> [UInt32] {
        PronunciationNRPN.messages(for: phoneme, channel: 0).map {
            ump1(status: $0.status, data1: $0.controller, data2: $0.value)
        }
    }

    /// The full preview-start transaction for one exact-semitone `note`
    /// (its bend is the center 8192), in wire order: the previewed
    /// phoneme's six-message NRPN snapshot first, the bend, then the
    /// note-on at velocity 127 — 8 messages. No sensitivity setup rides
    /// along: receivers use their standard ±2 range.
    private func previewStartWords(_ phoneme: Pronunciation, note: UInt8) -> [UInt32] {
        nrpnWords(phoneme) + [
            ump1(status: 0xE0, data1: 0x00, data2: 0x40), // bend 8192 (center)
            ump1(status: 0x90, data1: note, data2: 127),  // velocity 127
        ]
    }

    /// The normal release: note-off once, then the center bend.
    private let previewStopWords57: [UInt32] = [
        ump1(status: 0x80, data1: 57, data2: 0),
        ump1(status: 0xE0, data1: 0x00, data2: 0x40),
    ]

    func testPreviewNoteRecordingThroughTheEventListOutput() {
        let eventList = installEventListRecorder()
        XCTAssertEqual(initialize(), noErr)

        // An accepted preview start records the full 8-message sequence
        // — the phoneme snapshot first, then the bend, the note-on — at
        // the cycle's sample offset, in one block call.
        XCTAssertEqual(uiStartPreview(220), 0)
        XCTAssertEqual(render(frames: 256, sampleTime: 44100), noErr)
        XCTAssertEqual(eventList.calls.count, 1, "one event-list block call")
        if let call = eventList.calls.first {
            XCTAssertEqual(call.sampleTime, 44100)
            XCTAssertEqual(call.cable, 0)
            XCTAssertEqual(call.protocolID, 1)
            XCTAssertEqual(call.words, previewStartWords(.iy, note: 57))
            XCTAssertEqual(call.timestamps, Array(repeating: UInt64(0), count: 8),
                           "every packet at the cycle's sample offset")
        }

        // The release records note-off + center bend, exactly once.
        uiStopPreview()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 256), noErr)
        XCTAssertEqual(eventList.calls.count, 2)
        XCTAssertEqual(eventList.calls.last?.words, previewStopWords57)
        XCTAssertEqual(eventList.calls.last?.timestamps, Array(repeating: UInt64(0), count: 2))

        // A stale stop emits nothing.
        uiStopPreview()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 512), noErr)
        XCTAssertEqual(eventList.calls.count, 2)
    }

    /// A render cycle with no property-63 block installed has no MIDI
    /// output receiver: the kernel must not claim a delivered note-on for
    /// a preview started in such a cycle (previously the transport
    /// buffered the messages and the kernel claimed emission although no
    /// host block ever carried them). Installing a block later settles
    /// the pending establishment at the next cycle start with the full
    /// sequence — snapshot included.
    func testPreviewStartWithoutOutputBlockClaimsNothingAndSettlesWhenInstalledLater() {
        XCTAssertEqual(initialize(), noErr)

        // The preview starts and sounds with no receiver: nothing is
        // delivered, and nothing is claimed as emitted.
        XCTAssertEqual(uiStartPreview(220), 0)
        XCTAssertEqual(render(frames: 256, sampleTime: 44100), noErr)
        XCTAssertTrue(uiIsStarted(),
                      "the preview sounds locally without any MIDI output")
        XCTAssertNil(component.engine.previewMIDIEmittedNote,
                     "without a host block nothing was delivered and nothing is claimed")

        // Installing the block afterwards settles the pending
        // establishment at the next cycle's start: the full start
        // transaction — snapshot included — arrives exactly once, then
        // nothing further.
        let eventList = installEventListRecorder()
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 256), noErr)
        XCTAssertEqual(eventList.calls.count, 1, "the settled establishment is one delivery")
        if let call = eventList.calls.first {
            XCTAssertEqual(call.sampleTime, 44100 + 256)
            XCTAssertEqual(call.cable, 0)
            XCTAssertEqual(call.protocolID, 1)
            XCTAssertEqual(call.words, previewStartWords(.iy, note: 57))
            XCTAssertEqual(call.timestamps, Array(repeating: UInt64(0), count: 8),
                           "every packet at the settling cycle's sample offset")
        }
        XCTAssertEqual(component.engine.previewMIDIEmittedNote, 57,
                       "the note-on is claimed only once it was actually delivered")

        // A quiet cycle with the block installed emits nothing further.
        XCTAssertEqual(render(frames: 256, sampleTime: 44100 + 512), noErr)
        XCTAssertEqual(eventList.calls.count, 1)
    }

    func testPronunciationEchoAndPreviewShareOneCycleWithinCapacity() {
        let eventList = installEventListRecorder()
        XCTAssertEqual(initialize(), noErr)

        // Both commands queue before one render: the pronunciation NRPN
        // echo for the selected phoneme (6 words) and the preview's full
        // establishment — snapshot (6) + bend + note-on (8) — ride the
        // same cycle in command order: 14 messages, inside the transport
        // bound. The helper previews
        // canonical "i", so the preview's own phoneme is .iy here — the
        // same phoneme as the just-made selection, meaning the snapshot
        // directly repeats the echo's transaction (the protocol mandates
        // the re-presentation: a recording starts with the phoneme the
        // note sounds as, regardless of what was echoed earlier). The
        // differing-phoneme case is exercised at the kernel level
        // (PreviewMIDIOutputTests: a .uw selection followed by an .aa
        // preview).
        uiSelectIY()
        XCTAssertEqual(uiStartPreview(440), 0)
        XCTAssertEqual(render(frames: 256, sampleTime: 88200), noErr)
        XCTAssertEqual(eventList.calls.count, 1)
        let expectedWords = iyWords + previewStartWords(.iy, note: 69)
        XCTAssertEqual(eventList.calls.first?.words, expectedWords)
        XCTAssertEqual(eventList.calls.first?.words.count, 14)

        // The release rides the next cycle alone.
        uiStopPreview()
        XCTAssertEqual(render(frames: 256, sampleTime: 88200 + 256), noErr)
        XCTAssertEqual(eventList.calls.count, 2)
        XCTAssertEqual(eventList.calls.last?.words, [
            ump1(status: 0x80, data1: 69, data2: 0),
            ump1(status: 0xE0, data1: 0x00, data2: 0x40),
        ])
    }

    func testUninitializeDeliversTheOwedPreviewCleanup() {
        let eventList = installEventListRecorder()
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(uiStartPreview(220), 0)
        XCTAssertEqual(render(frames: 256, sampleTime: 44100), noErr)
        XCTAssertEqual(eventList.calls.count, 1, "the note-on was delivered")

        // Uninitialize with the preview's note still emitted (the UI
        // hold was never released): the teardown seam delivers the owed
        // note-off + center bend exactly once, outside the render cycle.
        XCTAssertEqual(mc_uninitialize(box.impl), noErr)
        XCTAssertEqual(eventList.calls.count, 2)
        if let call = eventList.calls.last {
            XCTAssertEqual(call.sampleTime, 0, "no render block context at teardown")
            XCTAssertEqual(call.cable, 0)
            XCTAssertEqual(call.protocolID, 1)
            XCTAssertEqual(call.words, previewStopWords57)
        }
        XCTAssertNil(component.engine.previewMIDIEmittedNote,
                     "the owed state cleared with the delivery")

        // A second uninitialize (or the final close) emits nothing: the
        // cleanup is exactly once.
        XCTAssertEqual(mc_uninitialize(box.impl), noErr, "uninitialize is idempotent")
        XCTAssertEqual(eventList.calls.count, 2)
    }
}

/// The ChimeraMIDIOutput transport contract itself: the per-cycle bound,
/// the refusal past it, and the per-message sample offsets landing in
/// each packet's timeStamp.
final class ChimeraMIDIOutputTransportTests: XCTestCase {
    func testCapacityBoundRefusalAndPerMessageOffsets() {
        guard let context = ChimeraMIDIOutputCreate() else {
            return XCTFail("the transport context allocates")
        }
        defer { ChimeraMIDIOutputDestroy(context) }

        XCTAssertEqual(ChimeraMIDIOutputBegin(context, nil, 0, 0), 0)
        let capacity = Int(CHIMERA_MIDI_MAX_MESSAGES)
        XCTAssertEqual(capacity, 32,
                       "the bound covers the documented worst case (23 messages) plus headroom; a pronunciation NRPN echo plus a full preview establishment is 6 + 8 = 14")
        for index in 0..<capacity {
            XCTAssertEqual(ChimeraMIDIOutputAppend(context, 0x90, UInt8(index % 128), 127,
                                                   UInt64(index * 10)), 0,
                           "append \(index) within the bound")
        }
        XCTAssertEqual(ChimeraMIDIOutputAppend(context, 0x90, 99, 127, 0), -1,
                       "the per-cycle bound refuses further appends instead of truncating")

        // The list carries exactly the bound's one-word packets, each
        // stamped with its own offset.
        guard let list = ChimeraMIDIOutputEventList(context) else {
            return XCTFail("the cycle's event list is available")
        }
        XCTAssertEqual(list.pointee.protocol.rawValue, 1, "MIDIProtocolID 1_0")
        XCTAssertEqual(list.pointee.numPackets, UInt32(capacity))
        var cursor = UnsafeRawPointer(list).advanced(by: MemoryLayout<MIDIEventList>.offset(of: \.packet) ?? 8)
        for index in 0..<capacity {
            let wordCount = cursor.load(fromByteOffset: 8, as: UInt32.self)
            XCTAssertEqual(wordCount, 1)
            let low = cursor.load(as: UInt32.self)
            let high = cursor.load(fromByteOffset: 4, as: UInt32.self)
            XCTAssertEqual(UInt64(low) | UInt64(high) << 32, UInt64(index * 10),
                           "packet \(index) carries its own sample offset")
            cursor = cursor.advanced(by: 12 + Int(wordCount) * 4)
        }
    }

    func testEmptyCycleAndNoBeginRefuseTheEventList() {
        guard let context = ChimeraMIDIOutputCreate() else {
            return XCTFail("the transport context allocates")
        }
        defer { ChimeraMIDIOutputDestroy(context) }
        XCTAssertNil(ChimeraMIDIOutputEventList(context), "no Begin yet")
        XCTAssertEqual(ChimeraMIDIOutputBegin(context, nil, 0, 0), 0)
        XCTAssertNil(ChimeraMIDIOutputEventList(context), "nothing appended: refuse rather than publish an empty list")
        XCTAssertEqual(ChimeraMIDIOutputAppend(context, 0xB0, 101, 0, 7), 0)
        guard let list = ChimeraMIDIOutputEventList(context) else {
            return XCTFail("the cycle's event list is available")
        }
        XCTAssertEqual(list.pointee.numPackets, 1)
        var cursor = UnsafeRawPointer(list).advanced(by: MemoryLayout<MIDIEventList>.offset(of: \.packet) ?? 8)
        let low = cursor.load(as: UInt32.self)
        let high = cursor.load(fromByteOffset: 4, as: UInt32.self)
        XCTAssertEqual(UInt64(low) | UInt64(high) << 32, 7, "the single packet carries its offset")
    }
}
