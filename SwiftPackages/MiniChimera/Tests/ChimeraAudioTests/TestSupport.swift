/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Test support: host-side fakes for the render kernel — AudioBufferList
 * construction, AURenderEvent list construction (Swift cannot construct
 * the C union directly, so nodes are byte-copied from the imported
 * structs and chained through the raw `next` word), and small signal
 * assertions.
 */

import AVFoundation
import AudioToolbox
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

// MARK: - MIDI status helpers

enum MIDI {
    static func noteOn(channel: UInt8, note: UInt8, velocity: UInt8) -> UInt8 { 0x90 | channel }
    static func noteOff(channel: UInt8) -> UInt8 { 0x80 | channel }
    static func control(channel: UInt8) -> UInt8 { 0xB0 | channel }
    static func bend(channel: UInt8) -> UInt8 { 0xE0 | channel }
}

// MARK: - AudioBufferList ownership

/// A two-buffer noninterleaved Float32 AudioBufferList with owned storage,
/// the way a host passes it to a render block.
final class BufferListBox {
    let list: UnsafeMutablePointer<AudioBufferList>
    let raw: UnsafeMutableRawPointer
    let channelCount: Int
    let frameCapacity: Int
    private let planeStride: Int

    /// Null-data buffers (`nullData: true`) leave `mData == nil` so the
    /// engine substitutes its owned planes; the box then deallocates only
    /// the planes it allocated itself, never the substituted ones.
    private var ownedPlanes: [Bool] = []

    init(channels: Int = 2, frameCapacity: Int, nullData: Bool = false) {
        channelCount = channels
        self.frameCapacity = frameCapacity
        let headerStride = MemoryLayout<AudioBufferList>.stride
        planeStride = MemoryLayout<AudioBuffer>.stride
        let bytes = headerStride + (channels - 1) * planeStride
        raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioBufferList>.alignment)
        list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let view = UnsafeMutableAudioBufferListPointer(list)
        list.pointee.mNumberBuffers = UInt32(channels)
        for index in 0..<channels {
            view[index].mNumberChannels = 1
            view[index].mDataByteSize = UInt32(frameCapacity * MemoryLayout<Float>.stride)
            if nullData {
                view[index].mData = nil
                ownedPlanes.append(false)
            } else {
                view[index].mData = UnsafeMutableRawPointer.allocate(byteCount: frameCapacity * MemoryLayout<Float>.stride,
                                                                    alignment: MemoryLayout<Float>.alignment)
                ownedPlanes.append(true)
            }
        }
    }

    deinit {
        let view = UnsafeMutableAudioBufferListPointer(list)
        for index in 0..<channelCount where index < ownedPlanes.count && ownedPlanes[index] {
            view[index].mData!.deallocate()
        }
        raw.deallocate()
    }

    func zero() {
        let view = UnsafeMutableAudioBufferListPointer(list)
        for index in 0..<channelCount {
            view[index].mData?.assumingMemoryBound(to: Float.self)
                .update(repeating: 0, count: frameCapacity)
        }
    }

    /// The left plane, or the substituted storage after a render.
    func left() -> [Float] {
        let view = UnsafeMutableAudioBufferListPointer(list)
        guard let data = view[0].mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self),
                                         count: frameCapacity))
    }

    func right() -> [Float] {
        let view = UnsafeMutableAudioBufferListPointer(list)
        guard channelCount > 1, let data = view[1].mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self),
                                         count: frameCapacity))
    }

    var byteSizes: [UInt32] {
        UnsafeMutableAudioBufferListPointer(list).map { $0.mDataByteSize }
    }
}

// MARK: - AURenderEvent list construction

/// One node to build into an AURenderEvent list.
enum EventSpec {
    case midi(AUEventSampleTime, status: UInt8, d1: UInt8, d2: UInt8)
    case parameter(AUEventSampleTime, address: AUParameterAddress, value: AUValue)
    case ramp(AUEventSampleTime, address: AUParameterAddress, value: AUValue, ramp: AUAudioFrameCount)
    case sysEx(AUEventSampleTime) // an ignored-type event in the list

    var sampleTime: AUEventSampleTime {
        switch self {
        case .midi(let time, _, _, _), .parameter(let time, _, _),
             .ramp(let time, _, _, _), .sysEx(let time):
            return time
        }
    }
}

/// Builds a time-ordered AURenderEvent linked list the way a host would.
/// The returned nodes must be passed to `freeEventList`.
func buildEventList(_ specs: [EventSpec]) -> UnsafeMutablePointer<AURenderEvent>? {
    var nodes: [UnsafeMutablePointer<AURenderEvent>] = []
    nodes.reserveCapacity(specs.count)
    for spec in specs {
        let node = UnsafeMutablePointer<AURenderEvent>.allocate(capacity: 1)
        switch spec {
        case .midi(let time, let status, let d1, let d2):
            var event = AUMIDIEvent()
            event.eventSampleTime = time
            event.eventType = .MIDI
            event.length = 3
            event.cable = 0
            event.data = (status, d1, d2)
            event.next = nil
            withUnsafeBytes(of: event) { source in
                UnsafeMutableRawPointer(node).copyMemory(from: source.baseAddress!,
                                                        byteCount: source.count)
            }
        case .parameter(let time, let address, let value):
            var event = AUParameterEvent()
            event.eventSampleTime = time
            event.eventType = .parameter
            event.rampDurationSampleFrames = 0
            event.parameterAddress = address
            event.value = value
            event.next = nil
            withUnsafeBytes(of: event) { source in
                UnsafeMutableRawPointer(node).copyMemory(from: source.baseAddress!,
                                                        byteCount: source.count)
            }
        case .ramp(let time, let address, let value, let ramp):
            var event = AUParameterEvent()
            event.eventSampleTime = time
            event.eventType = .parameterRamp
            event.rampDurationSampleFrames = ramp
            event.parameterAddress = address
            event.value = value
            event.next = nil
            withUnsafeBytes(of: event) { source in
                UnsafeMutableRawPointer(node).copyMemory(from: source.baseAddress!,
                                                        byteCount: source.count)
            }
        case .sysEx(let time):
            var event = AUMIDIEvent()
            event.eventSampleTime = time
            event.eventType = .midiSysEx
            event.length = 6
            event.cable = 0
            event.data = (0xF0, 0x7E, 0x00)
            event.next = nil
            withUnsafeBytes(of: event) { source in
                UnsafeMutableRawPointer(node).copyMemory(from: source.baseAddress!,
                                                        byteCount: source.count)
            }
        }
        nodes.append(node)
    }
    // Chain through the raw next word (offset 0 of every union variant).
    for (index, node) in nodes.enumerated() {
        let next: UnsafeMutablePointer<AURenderEvent>? = index + 1 < nodes.count ? nodes[index + 1] : nil
        UnsafeMutableRawPointer(node).storeBytes(of: next, as: UnsafeMutablePointer<AURenderEvent>?.self)
    }
    return nodes.first
}

func freeEventList(_ head: UnsafeMutablePointer<AURenderEvent>?) {
    var current = head
    while let node = current {
        let next = UnsafeMutableRawPointer(node)
            .load(as: UnsafeMutablePointer<AURenderEvent>?.self)
        node.deallocate()
        current = next
    }
}

// MARK: - the render driver

/// Renders fixed blocks into a fresh box, returning the left plane.
enum Driver {
    /// One block; `timestamp` advances by `frames`.
    @discardableResult
    static func render(_ engine: ChimeraRenderEngine,
                       frames: AUAudioFrameCount,
                       timestamp: inout AUEventSampleTime,
                       events: UnsafePointer<AURenderEvent>? = nil,
                       scheduled: UnsafePointer<ChimeraAudioScheduledEvent>? = nil,
                       scheduledCount: Int = 0,
                       midiCollector: CollectingEmitter? = nil) -> (status: AUAudioUnitStatus, left: [Float], right: [Float]) {
        let box = BufferListBox(frameCapacity: Int(frames))
        let status: AUAudioUnitStatus
        if scheduled != nil || scheduledCount > 0 {
            status = engine.render(frameCount: frames,
                                   timestampSampleTime: timestamp,
                                   output: box.list,
                                   scheduledEvents: scheduled,
                                   scheduledEventCount: scheduledCount,
                                   midiEmitter: midiCollector.map { collector in
                                       { message, time in collector.receive(message, at: time) }
                                   })
        } else {
            status = engine.render(frameCount: frames,
                                   timestampSampleTime: timestamp,
                                   output: box.list,
                                   events: events,
                                   midiEmitter: midiCollector.map { collector in
                                       { message, time in collector.receive(message, at: time) }
                                   })
        }
        timestamp += AUEventSampleTime(frames)
        return (status, box.left(), box.right())
    }

    /// Many blocks of one size.
    @discardableResult
    static func renderBlocks(_ engine: ChimeraRenderEngine,
                              blockFrames: Int,
                              blocks: Int,
                              startingAt timestamp: AUEventSampleTime = 0) -> (left: [Float], timestamps: [AUEventSampleTime]) {
        var time = timestamp
        var left: [Float] = []
        var stamps: [AUEventSampleTime] = []
        left.reserveCapacity(blockFrames * blocks)
        for _ in 0..<blocks {
            let result = render(engine, frames: AUAudioFrameCount(blockFrames), timestamp: &time)
            left.append(contentsOf: result.left)
            stamps.append(timestamp)
        }
        return (left, stamps)
    }
}

/// A MIDI output collector standing in for the host's MIDI output block.
/// Records every delivered message and reports acceptance (`true`) for
/// each — a test can subclass or replace it to simulate transport
/// refusals (the base class is deliberately non-final so a same-module
/// test double can override `receive`).
class CollectingEmitter {
    struct Entry: Equatable {
        var message: MIDIChannelVoiceMessage
        var sampleTime: AUEventSampleTime
    }

    private(set) var entries: [Entry] = []

    var count: Int { entries.count }

    /// Records one emitted message at its sample time; returns `true`
    /// (accepted), the emitter contract of `ChimeraRenderEngine.render`.
    @discardableResult
    func receive(_ message: MIDIChannelVoiceMessage, at sampleTime: AUEventSampleTime) -> Bool {
        entries.append(Entry(message: message, sampleTime: sampleTime))
        return true
    }

    func reset() { entries.removeAll(keepingCapacity: true) }
}

/// A collector that refuses messages once a budget of deliveries is
/// exhausted — the test double for a transport whose capacity ran out.
/// The kernel's owed-note retry design must recover from exactly this.
final class BudgetedEmitter: CollectingEmitter {
    private let budget: Int
    private(set) var refused: [MIDIChannelVoiceMessage] = []

    init(budget: Int) {
        self.budget = budget
        super.init()
    }

    override func receive(_ message: MIDIChannelVoiceMessage, at sampleTime: AUEventSampleTime) -> Bool {
        guard count < budget else {
            refused.append(message)
            return false
        }
        return super.receive(message, at: sampleTime)
    }
}

// MARK: - signal assertions

enum Signal {
    static func maxAbs(_ samples: [Float]) -> Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    static func maxAbs(_ samples: [Float], _ range: Range<Int>) -> Float {
        var peak: Float = 0
        for i in range where i < samples.count {
            peak = max(peak, abs(samples[i]))
        }
        return peak
    }

    static func rms(_ samples: [Float], range: Range<Int>? = nil) -> Double {
        guard !samples.isEmpty else { return 0 }
        let span = range ?? 0..<samples.count
        var total = 0.0
        var count = 0
        for i in span where i < samples.count && i >= 0 {
            total += Double(samples[i]) * Double(samples[i])
            count += 1
        }
        return count > 0 ? (total / Double(count)).squareRoot() : 0
    }

    static func allFinite(_ samples: [Float]) -> Bool {
        samples.allSatisfy { $0.isFinite }
    }
}

// MARK: - shared fixtures

enum Fixture {
    /// A4 = 440 Hz at note 69.
    static func noteHz(_ note: UInt8) -> Double { 440.0 * pow(2.0, (Double(note) - 69.0) / 12.0) }

    /// The six-message pronunciation NRPN transaction for one phoneme
    /// through the IPA dictionary (CC6 = 127, CC38 = the shifted raw
    /// catalog index / `ipaValue` = raw index + 1), as raw (status, d1,
    /// d2) triples.
    static func nrpnStream(for phoneme: Pronunciation, channel: UInt8) -> [(status: UInt8, d1: UInt8, d2: UInt8)] {
        var stream: [(UInt8, UInt8, UInt8)] = []
        PronunciationNRPN.forEachMessage(for: phoneme, channel: channel) { message in
            stream.append((message.status, message.controller, message.value))
        }
        return stream
    }
}
