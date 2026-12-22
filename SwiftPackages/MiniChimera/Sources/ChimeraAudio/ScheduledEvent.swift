/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Legacy (AUv2-style) scheduled events: MusicDeviceMIDIEvent and offset
 * AudioUnitSetParameter arrive outside any AURenderEvent list, before the
 * next render call, with an offset in frames into that next block. This
 * file provides the preallocated fixed-capacity scheduling queue those
 * calls feed, the C-compatible event node for callers that keep their own
 * list, and the internal normalized event feed both render paths consume.
 *
 * Threading:
 *   - `scheduleMIDIEvent`/`scheduleParameterEvent` are the single-producer
 *     side. All scheduling calls must be serialized with each other — the
 *     standard AUv2 host contract (the host drives MusicDeviceMIDIEvent,
 *     offset SetParameter and AudioUnitRender from one scheduling context,
 *     or serializes its own music thread; a shim facing genuinely
 *     concurrent host threads funnels them through one serialized entry
 *     point, as Apple's own MusicDevice dispatcher does). Producers may
 *     run on a different thread than render: the slot writes are ordered
 *     against the published tail by full memory barriers, so the ring is
 *     safe for one producer and the one render consumer in any relative
 *     timing. No lock is ever taken; a full ring refuses and returns
 *     false so the caller can retry.
 *   - The render thread is the only consumer. Events pushed while a block
 *     renders land after the block's snapshot and apply to the next block.
 */

import AVFoundation
import AudioToolbox
import ChimeraCore

// MARK: - public scheduled event node

/// One legacy scheduled event in a fixed, C-compatible layout: no
/// Foundation objects, no allocation to build, a plain value a C shim can
/// mirror field-for-field.
///
/// `offsetSampleFrame` counts frames into the render call the event was
/// scheduled for (the AUv2 `MusicDeviceMIDIEvent`/`AudioUnitSetParameter`
/// convention), not an absolute timestamp. A parameter event carries one
/// of the Chimera AU addresses; a MIDI event carries one complete
/// 3-byte channel-voice message; a ramp event carries one parameter
/// address plus its start value, end value and duration in frames.
///
/// When handed to a render call, events apply in offset order, merged
/// with any AURenderEvent list and with the internal schedule ring. A
/// parameter event applies at exactly its offset; a ramp event *starts*
/// at its offset and interpolates linearly to its end value across
/// `durationInFrames` frames, continuing exactly across render blocks. An
/// offset beyond the block's end applies at the block's end (a ramp
/// event scheduled through the ring carries, still unstarted, with its
/// offset reduced).
@frozen
public struct ChimeraAudioScheduledEvent: Equatable, Sendable {
    /// Event discriminators: `0` a parameter event, `1` a MIDI event,
    /// `2` a parameter ramp. Anything else is ignored.
    public static let kindParameter: UInt32 = 0
    public static let kindMIDI: UInt32 = 1
    public static let kindRamp: UInt32 = 2

    /// `kindParameter`, `kindMIDI` or `kindRamp`. Anything else is
    /// ignored.
    public var kind: UInt32 = Self.kindParameter

    /// Frames into the render call this event targets: the application
    /// offset of a parameter or MIDI event, the start offset of a ramp.
    public var offsetSampleFrame: AUAudioFrameCount = 0

    /// Parameter and ramp events: the AU parameter address (engine
    /// parameter index `0...28`, pronunciation, pronunciation dictionary,
    /// or master gain).
    public var address: AUParameterAddress = 0

    /// Parameter events: the new value. Ramp events: the end value.
    public var value: AUValue = 0

    /// MIDI events: the full status byte, channel nibble included.
    public var status: UInt8 = 0

    /// MIDI events: the first data byte.
    public var data1: UInt8 = 0

    /// MIDI events: the second data byte.
    public var data2: UInt8 = 0

    /// Ramp events: the value the ramp starts from, at
    /// `offsetSampleFrame`.
    public var startValue: AUValue = 0

    /// Ramp events: the ramp's length in frames. A length of 0 behaves
    /// exactly like an immediate parameter event carrying the end value.
    public var durationInFrames: AUAudioFrameCount = 0

    /// A zero parameter event at offset 0: the placeholder for
    /// preallocated storage. Internal.
    init() {
        self.init(parameterAddress: 0, value: 0, offsetSampleFrame: 0)
    }

    /// A parameter event for `address` at `value`, `offsetSampleFrame`
    /// frames into the targeted render call.
    public init(parameterAddress address: AUParameterAddress,
                value: AUValue,
                offsetSampleFrame: AUAudioFrameCount) {
        kind = Self.kindParameter
        self.offsetSampleFrame = offsetSampleFrame
        self.address = address
        self.value = value
        status = 0
        data1 = 0
        data2 = 0
        startValue = 0
        durationInFrames = 0
    }

    /// A complete 3-byte channel-voice message, `offsetSampleFrame`
    /// frames into the targeted render call.
    public init(midiStatus status: UInt8,
                data1: UInt8,
                data2: UInt8,
                offsetSampleFrame: AUAudioFrameCount) {
        kind = Self.kindMIDI
        self.offsetSampleFrame = offsetSampleFrame
        address = 0
        value = 0
        self.status = status
        self.data1 = data1
        self.data2 = data2
        startValue = 0
        durationInFrames = 0
    }

    /// A parameter ramp for `address`: the value interpolates linearly
    /// from `startValue` to `endValue` across `durationInFrames` frames,
    /// beginning `offsetSampleFrame` frames into the targeted render call
    /// and continuing exactly across render blocks while it runs. A
    /// `durationInFrames` of 0 behaves exactly like an immediate
    /// parameter event carrying `endValue`.
    public init(parameterAddress address: AUParameterAddress,
                startValue: AUValue,
                endValue: AUValue,
                durationInFrames: AUAudioFrameCount,
                offsetSampleFrame: AUAudioFrameCount) {
        kind = Self.kindRamp
        self.offsetSampleFrame = offsetSampleFrame
        self.address = address
        value = endValue
        status = 0
        data1 = 0
        data2 = 0
        self.startValue = startValue
        self.durationInFrames = durationInFrames
    }
}

// MARK: - internal normalized event

/// The engine-internal shape of one realtime event after source
/// normalization: what `applyRealtimeEvent` consumes. A stack value.
struct RealtimeEvent {
    /// The event's block-relative offset as published by its source
    /// (before flooring to the walk position).
    var rawOffset: Int
    /// True for a 3-byte MIDI message, false for a parameter event
    /// (immediate or ramp).
    var isMIDI: Bool
    /// True for a parameter ramp (a moving target across
    /// `durationInFrames`); false for an immediate parameter event.
    var isRamp: Bool
    /// Ramps sourced from AURenderEvent lists (`.parameterRamp`) carry no
    /// start value — the AU contract ramps from the parameter's current
    /// value at the ramp's start. Ring, carry and caller-node ramps carry
    /// an explicit `startValue`.
    var rampFromCurrent: Bool
    /// True when the event's producer already mirrored its accepted
    /// target optimistically (schedule-ring immediate events): the render
    /// applies the value to the engine without re-mirroring. Host list
    /// events and caller node arrays are false and mirror at render. Ramp
    /// events ignore this flag — a ramp's target moves, so nothing is
    /// mirrored at schedule time and the render publishes the
    /// interpolated value as the ramp progresses.
    var optimistic: Bool
    var status: UInt8
    var data1: UInt8
    var data2: UInt8
    var address: AUParameterAddress
    var value: AUValue
    /// Ramp events: the explicit start value (used when `rampFromCurrent`
    /// is false).
    var startValue: AUValue
    /// Ramp events: the length in frames. A zero length never reaches
    /// registration — the source realizes it as an immediate end-value
    /// event.
    var durationInFrames: Int
}

// MARK: - the event feed

/// What `EventFeed.poll()` yields for one scheduled source event.
enum FeedItem {
    /// All sources exhausted for this block.
    case done
    /// An internal-ring or carried event whose offset lies at or beyond
    /// the block: it carries into the next block with its offset reduced
    /// by this block's length.
    case carry(ChimeraAudioScheduledEvent)
    /// One event to apply; nil marks an ignored payload (SysEx, short
    /// MIDI, unknown node kind), which only advances its source.
    case event(RealtimeEvent?)
}

/// The merged, allocation-free cursor over every realtime event source of
/// one block: the legacy schedule ring (events pushed through
/// `scheduleMIDIEvent`/`scheduleParameterEvent`), this block's carried
/// leftovers, a caller-supplied node array, and the AUv3 AURenderEvent
/// list. Each source is consumed in its own order; `poll()` picks the
/// smallest offset across sources, with ties resolved by age: carried,
/// then ring, then caller array, then the AURenderEvent list.
///
/// Offsets are block-relative for the ring, carry and node array
/// (AUv2 convention); the AURenderEvent list carries absolute sample
/// times relative to the block timestamp. List and caller-array events
/// beyond the block clamp to its end; ring and carried events beyond the
/// block are returned as `FeedItem.carry`.
struct EventFeed {
    /// Tie-break priority, oldest source first.
    enum Source: Int { case carry, ring, extra, list }

    let frameCount: Int
    let timestamp: AUEventSampleTime

    // The AURenderEvent list (AUv3-style hosts and tests).
    var listHead: UnsafePointer<AURenderEvent>?

    // The caller-supplied node array (one render call's scope).
    let extra: UnsafePointer<ChimeraAudioScheduledEvent>?
    let extraCount: Int
    var extraIndex = 0

    // The internal schedule ring, snapshotted at block start.
    let ringSlots: [ChimeraAudioScheduledEvent]
    let ringCapacity: Int
    var ringHead: Int
    let ringTail: Int

    // This block's carried events.
    let carrySlots: [ChimeraAudioScheduledEvent]
    let carryCount: Int
    var carryIndex = 0

    mutating func poll() -> FeedItem {
        guard let next = bestSource() else { return .done }
        switch next.source {
        case .carry:
            let node = carrySlots[carryIndex]
            carryIndex += 1
            if next.offset >= frameCount { return .carry(node) }
            return .event(Self.realize(node, rawOffset: next.offset, optimistic: true))
        case .ring:
            let node = ringSlots[ringHead % ringCapacity]
            ringHead += 1
            if next.offset >= frameCount { return .carry(node) }
            return .event(Self.realize(node, rawOffset: next.offset, optimistic: true))
        case .extra:
            let node = extra![extraIndex]
            extraIndex += 1
            return .event(Self.realize(node, rawOffset: min(next.offset, frameCount), optimistic: false))
        case .list:
            let head = listHead!
            listHead = head.pointee.head.next.map { UnsafePointer($0) }
            return .event(Self.realize(head, timestamp: timestamp, frameCount: frameCount))
        }
    }

    /// The smallest upcoming offset across the sources, without consuming
    /// anything; nil when every source is exhausted. This is exactly the
    /// item `poll()` would select next: extra and list offsets clamp into
    /// the block, ring and carry offsets may lie beyond it (their items
    /// then carry, or apply at the block's end, exactly as `poll()`
    /// reports them). The render walk uses this to interleave scheduled
    /// events with ramp boundaries at their exact offsets.
    func peek() -> Int? {
        bestSource()?.offset
    }

    /// The source with the smallest upcoming offset, and that offset —
    /// the selection `poll()` consumes and `peek()` inspects. Ties
    /// resolve by age: carried, then ring, then caller array, then the
    /// AURenderEvent list.
    private func bestSource() -> (source: Source, offset: Int)? {
        var bestOffset = Int.max
        var bestSource: Source?
        if carryIndex < carryCount {
            bestOffset = Int(carrySlots[carryIndex].offsetSampleFrame)
            bestSource = .carry
        }
        if ringHead < ringTail {
            let raw = Int(ringSlots[ringHead % ringCapacity].offsetSampleFrame)
            if raw < bestOffset {
                bestOffset = raw
                bestSource = .ring
            }
        }
        if extraIndex < extraCount {
            // A one-shot array clamps into the block, like the list.
            let raw = min(Int(extra![extraIndex].offsetSampleFrame), frameCount)
            if raw < bestOffset {
                bestOffset = raw
                bestSource = .extra
            }
        }
        if let head = listHead {
            let raw = listOffset(head)
            if raw < bestOffset {
                bestOffset = raw
                bestSource = .list
            }
        }
        guard let source = bestSource else { return nil }
        return (source, bestOffset)
    }

    /// The block-relative offset of one list event, clamped into the
    /// block (the list's own contract: its events belong to this cycle).
    private func listOffset(_ event: UnsafePointer<AURenderEvent>) -> Int {
        let delta = event.pointee.head.eventSampleTime - timestamp
        if delta <= 0 { return 0 }
        return delta >= AUEventSampleTime(frameCount) ? frameCount : Int(delta)
    }

    /// Normalizes one scheduled node. Unknown kinds yield a nil event:
    /// consumed, never applied.
    private static func realize(_ node: ChimeraAudioScheduledEvent, rawOffset: Int,
                                optimistic: Bool) -> RealtimeEvent? {
        if node.kind == ChimeraAudioScheduledEvent.kindMIDI {
            return RealtimeEvent(rawOffset: rawOffset, isMIDI: true, isRamp: false, rampFromCurrent: false,
                                  optimistic: false,
                                  status: node.status, data1: node.data1, data2: node.data2,
                                  address: 0, value: 0, startValue: 0, durationInFrames: 0)
        }
        if node.kind == ChimeraAudioScheduledEvent.kindRamp {
            if node.durationInFrames == 0 {
                // A zero-duration ramp is an immediate set of the end
                // value at the ramp's start.
                return RealtimeEvent(rawOffset: rawOffset, isMIDI: false, isRamp: false, rampFromCurrent: false,
                                      optimistic: optimistic,
                                      status: 0, data1: 0, data2: 0,
                                      address: node.address, value: node.value,
                                      startValue: 0, durationInFrames: 0)
            }
            return RealtimeEvent(rawOffset: rawOffset, isMIDI: false, isRamp: true, rampFromCurrent: false,
                                  optimistic: optimistic,
                                  status: 0, data1: 0, data2: 0,
                                  address: node.address, value: node.value,
                                  startValue: node.startValue,
                                  durationInFrames: Int(node.durationInFrames))
        }
        guard node.kind == ChimeraAudioScheduledEvent.kindParameter else { return nil }
        return RealtimeEvent(rawOffset: rawOffset, isMIDI: false, isRamp: false, rampFromCurrent: false,
                              optimistic: optimistic,
                              status: 0, data1: 0, data2: 0,
                              address: node.address, value: node.value,
                              startValue: 0, durationInFrames: 0)
    }

    /// Normalizes one AURenderEvent: parameter, parameter ramp and legacy
    /// 3-byte MIDI are realized; SysEx, MIDIEventList (UMP), short MIDI
    /// and unknown types yield nil — MIDI stays protocol 1.0. Host list
    /// events never passed through a producer, so they mirror at render.
    ///
    /// A `.parameterRamp` ramps from the parameter's current value at the
    /// event's sample time to its value across
    /// `rampDurationSampleFrames` (the AU contract — the list carries no
    /// start value); a ramp duration of 0 is an immediate set at the
    /// event's time.
    private static func realize(_ event: UnsafePointer<AURenderEvent>,
                                timestamp: AUEventSampleTime,
                                frameCount: Int) -> RealtimeEvent? {
        let offset: Int
        let delta = event.pointee.head.eventSampleTime - timestamp
        if delta <= 0 {
            offset = 0
        } else if delta >= AUEventSampleTime(frameCount) {
            offset = frameCount
        } else {
            offset = Int(delta)
        }
        switch event.pointee.head.eventType {
        case .parameter:
            let parameter = event.pointee.parameter
            return RealtimeEvent(rawOffset: offset, isMIDI: false, isRamp: false, rampFromCurrent: false,
                                  optimistic: false,
                                  status: 0, data1: 0, data2: 0,
                                  address: parameter.parameterAddress, value: parameter.value,
                                  startValue: 0, durationInFrames: 0)
        case .parameterRamp:
            let parameter = event.pointee.parameter
            let rampFrames = Int(parameter.rampDurationSampleFrames)
            if rampFrames <= 0 {
                // A zero-length ramp is an immediate set at its time.
                return RealtimeEvent(rawOffset: offset, isMIDI: false, isRamp: false, rampFromCurrent: false,
                                      optimistic: false,
                                      status: 0, data1: 0, data2: 0,
                                      address: parameter.parameterAddress, value: parameter.value,
                                      startValue: 0, durationInFrames: 0)
            }
            return RealtimeEvent(rawOffset: offset, isMIDI: false, isRamp: true, rampFromCurrent: true,
                                  optimistic: false,
                                  status: 0, data1: 0, data2: 0,
                                  address: parameter.parameterAddress, value: parameter.value,
                                  startValue: 0, durationInFrames: rampFrames)
        case .MIDI:
            let midi = event.pointee.MIDI
            guard midi.length >= 3 else { return nil }
            return RealtimeEvent(rawOffset: offset, isMIDI: true, isRamp: false, rampFromCurrent: false,
                                  optimistic: false,
                                  status: midi.data.0, data1: midi.data.1, data2: midi.data.2,
                                  address: 0, value: 0, startValue: 0, durationInFrames: 0)
        default:
            return nil
        }
    }
}

// MARK: - queue integration

extension ChimeraRenderEngine {
    // MARK: public legacy scheduling

    /// Queues one complete MIDI channel-voice message — the AUv2
    /// `MusicDeviceMIDIEvent(status, data1, data2, inOffsetSampleFrame)`
    /// mapping — to apply `offsetSampleFrame` frames into the next render
    /// call.
    ///
    /// Realtime-safe: preallocated fixed-capacity ring, no lock, no
    /// allocation; a moment when the ring is full returns `false` so the
    /// caller can retry. Producers must be serialized with each other
    /// (see the type doc); they may run on any thread, including the
    /// render thread between render calls. The render call consumes the
    /// queue in offset order, merged with any AURenderEvent list and the
    /// other sources.
    @discardableResult
    public func scheduleMIDIEvent(status: UInt8, data1: UInt8, data2: UInt8,
                                  offsetSampleFrame: AUAudioFrameCount) -> Bool {
        pushScheduled(ChimeraAudioScheduledEvent(midiStatus: status, data1: data1, data2: data2,
                                                 offsetSampleFrame: offsetSampleFrame))
    }

    /// Queues one parameter change — the offset `AudioUnitSetParameter`
    /// mapping — to apply `offsetSampleFrame` frames into the next render
    /// call. Same threading and ordering contract as
    /// `scheduleMIDIEvent(status:data1:data2:offsetSampleFrame:)`.
    ///
    /// Optimistic mirror semantics: the value is validated and clamped
    /// here and the accepted target is mirrored immediately, so a host
    /// GetParameter or a UI poll sees it before the render applies it;
    /// the render later applies the same value without re-mirroring.
    /// Engine parameter addresses `0...28` clamp to their static ranges;
    /// the pronunciation address accepts an exact raw `Pronunciation`
    /// index `0...38` and mirrors the selection (a consistent generation
    /// bump preserving the started bit); the dictionary address accepts
    /// the exact ARPABET dictionary value only (see
    /// `ChimeraAudioAddress.pronunciationDictionary`) and mirrors it; the
    /// master gain address clamps to `0...2`. Non-finite values, a
    /// non-exact pronunciation index, a dictionary value other than the
    /// exact ARPABET one, and unknown addresses are refused without
    /// queueing.
    @discardableResult
    public func scheduleParameterEvent(address: AUParameterAddress, value: AUValue,
                                       offsetSampleFrame: AUAudioFrameCount) -> Bool {
        if address < ChimeraAudioAddress.parameterCount {
            let index = Int(address)
            guard let clamped = clampedParameterValue(index, value) else { return false }
            mirrorStore(UInt32(index), clamped)
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            value: clamped,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        if address == ChimeraAudioAddress.pronunciation {
            // The exact raw index only — the AUv2 shim's precise path.
            guard value.isFinite, value >= 0, value <= AUValue(ChimeraAudioAddress.pronunciationCount - 1),
                  value.rounded(.towardZero) == value,
                  let phoneme = Pronunciation(rawValue: UInt8(value)) else { return false }
            optimisticallySelect(phoneme)
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            value: value,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        if address == ChimeraAudioAddress.pronunciationDictionary {
            // The exact ARPABET dictionary value only: any other whole
            // number, anything fractional and anything non-finite is a
            // refusal with no state change and no queued event — a
            // dictionary is never treated as ARPABET data.
            guard value.isFinite, value.rounded(.towardZero) == value,
                  value == ChimeraAudioAddress.pronunciationDictionaryDefault else { return false }
            mirrorStore(ChimeraAudioMirrorSlot.dictionary,
                        ChimeraAudioAddress.pronunciationDictionaryDefault)
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            value: ChimeraAudioAddress.pronunciationDictionaryDefault,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        if address == ChimeraAudioAddress.masterGain {
            guard value.isFinite else { return false }
            let clamped = min(max(value, ChimeraAudioAddress.masterGainMinimum),
                              ChimeraAudioAddress.masterGainMaximum)
            mirrorStore(ChimeraAudioMirrorSlot.gain, clamped)
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                             value: clamped,
                                                             offsetSampleFrame: offsetSampleFrame))
        }
        return false // an unknown address is refused, not queued
    }

    /// Queues one parameter ramp — the ramped `AudioUnitScheduleParameters`
    /// mapping — to begin `offsetSampleFrame` frames into the next render
    /// call: the value interpolates linearly from `startValue` to
    /// `endValue` across `durationInFrames` frames, continuing exactly
    /// across render blocks while it runs (a block boundary carries the
    /// exactly interpolated value there and the remaining duration). Same
    /// threading and ordering contract as
    /// `scheduleMIDIEvent(status:data1:data2:offsetSampleFrame:)`; a ramp
    /// scheduled with an offset beyond the next block carries, unstarted,
    /// like any ring event.
    ///
    /// Mirror semantics — no early end value: a ramp is a *moving*
    /// target, so nothing is mirrored at schedule time; a host
    /// GetParameter or UI poll keeps seeing the pre-ramp value until the
    /// render starts the ramp, and then tracks the interpolated value
    /// (published at every engine-parameter grid step, at the ramp's
    /// end, and at each block boundary the ramp crosses).
    ///
    /// A `durationInFrames` of 0 behaves exactly like an immediate
    /// parameter event carrying `endValue` — including its optimistic
    /// mirror-at-schedule semantics. Values validate exactly like
    /// `scheduleParameterEvent(address:value:offsetSampleFrame:)`:
    /// engine-parameter ends (and starts) clamp to their static ranges —
    /// the whole ramp then stays inside the range — the master gain
    /// clamps to `0...2`, and the pronunciation address accepts an exact
    /// raw `Pronunciation` index `0...38` as its end value, applied at
    /// the ramp's end. The dictionary address supports no ramps (a
    /// dictionary is a selection, not a modulation target) and is
    /// refused. Non-finite values, a non-exact pronunciation end
    /// index and unknown addresses are refused without queueing.
    @discardableResult
    public func scheduleRampEvent(address: AUParameterAddress,
                                  startValue: AUValue,
                                  endValue: AUValue,
                                  durationInFrames: AUAudioFrameCount,
                                  offsetSampleFrame: AUAudioFrameCount) -> Bool {
        if durationInFrames == 0 {
            // A zero-duration ramp is an immediate set of the end value.
            return scheduleParameterEvent(address: address, value: endValue,
                                          offsetSampleFrame: offsetSampleFrame)
        }
        guard startValue.isFinite, endValue.isFinite else { return false }
        if address < ChimeraAudioAddress.parameterCount {
            let index = Int(address)
            guard let clampedStart = clampedParameterValue(index, startValue),
                  let clampedEnd = clampedParameterValue(index, endValue) else { return false }
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            startValue: clampedStart,
                                                            endValue: clampedEnd,
                                                            durationInFrames: durationInFrames,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        if address == ChimeraAudioAddress.pronunciation {
            // The exact raw end index only; the start value is never
            // applied (a pronunciation ramp selects at its end).
            guard endValue >= 0, endValue <= AUValue(ChimeraAudioAddress.pronunciationCount - 1),
                  endValue.rounded(.towardZero) == endValue,
                  Pronunciation(rawValue: UInt8(endValue)) != nil else { return false }
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            startValue: startValue,
                                                            endValue: endValue,
                                                            durationInFrames: durationInFrames,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        if address == ChimeraAudioAddress.masterGain {
            let clampedStart = min(max(startValue, ChimeraAudioAddress.masterGainMinimum),
                                   ChimeraAudioAddress.masterGainMaximum)
            let clampedEnd = min(max(endValue, ChimeraAudioAddress.masterGainMinimum),
                                 ChimeraAudioAddress.masterGainMaximum)
            return pushScheduled(ChimeraAudioScheduledEvent(parameterAddress: address,
                                                            startValue: clampedStart,
                                                            endValue: clampedEnd,
                                                            durationInFrames: durationInFrames,
                                                            offsetSampleFrame: offsetSampleFrame))
        }
        return false // an unknown address is refused, not queued
    }

    // MARK: the single-producer push

    /// The ring push. Single producer; full barriers order the slot write
    /// against the published tail; a full ring refuses.
    private func pushScheduled(_ event: ChimeraAudioScheduledEvent) -> Bool {
        // A stale head read can only make the ring look fuller than it is:
        // a spurious refusal, which the caller retries — never a lost
        // event or an overwrite.
        if scheduleTail - scheduleHead >= Self.scheduleCapacity {
            return false
        }
        scheduleSlots[scheduleTail % Int(Self.scheduleCapacity)] = event
        OSMemoryBarrier() // publish the slot, then the tail
        scheduleTail += 1
        return true
    }

    // MARK: consumer-side block bookkeeping (render thread)

    /// The block-start snapshot: everything the producer published before
    /// this render is consumable; pushes during the block belong to the
    /// next one.
    func beginScheduleBlock() -> Int {
        let snapshot = scheduleTail
        OSMemoryBarrier()
        return snapshot
    }

    /// Builds the block's feed over every source.
    func makeFeed(frameCount: Int,
                          list: UnsafePointer<AURenderEvent>?,
                          extra: UnsafePointer<ChimeraAudioScheduledEvent>?,
                          extraCount: Int,
                          timestamp: AUEventSampleTime,
                          ringTail: Int) -> EventFeed {
        EventFeed(frameCount: frameCount,
                  timestamp: timestamp,
                  listHead: list,
                  extra: extra,
                  extraCount: extraCount,
                  ringSlots: scheduleSlots,
                  ringCapacity: Int(Self.scheduleCapacity),
                  ringHead: scheduleHead,
                  ringTail: ringTail,
                  carrySlots: carrySlots,
                  carryCount: carryCount)
    }

    /// Moves one not-yet-due event into the next block's carry list with
    /// its offset reduced by this block's length. Render thread only,
    /// allocation-free (the carry lists are preallocated).
    func carryScheduledEvent(_ node: ChimeraAudioScheduledEvent, by frameCount: Int) {
        guard nextCarryCount < nextCarrySlots.count else { return } // bounded by construction
        var adjusted = node
        adjusted.offsetSampleFrame = node.offsetSampleFrame >= AUAudioFrameCount(frameCount)
            ? node.offsetSampleFrame - AUAudioFrameCount(frameCount)
            : 0
        nextCarrySlots[nextCarryCount] = adjusted
        nextCarryCount += 1
    }

    /// Block-end bookkeeping: the ring's consumed head and the carry
    /// double-buffer swap. Render thread only.
    func finishScheduleBlock(newRingHead: Int) {
        scheduleHead = newRingHead
        OSMemoryBarrier() // publish consumption before more pushes land
        swap(&carrySlots, &nextCarrySlots)
        carryCount = nextCarryCount
        nextCarryCount = 0
    }
}
