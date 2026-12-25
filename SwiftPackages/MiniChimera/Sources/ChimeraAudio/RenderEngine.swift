/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
import ChimeraBridge
import ChimeraCore
import ChimeraEngine

/// Monotonic producer stamp for the queue's `generation` field. The lock is
/// taken only by non-realtime producers; the render thread never touches it.
private final class CommandStampBox {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        value &+= 1
        let stamp = value
        lock.unlock()
        return stamp
    }
}

/// The real-time render kernel for one C `Chimera` engine instance, and
/// the AU adapter surface for both AU flavors:
///
/// - AUv3 / AUAudioUnit hosts (and tests) schedule with
///   `AURenderEvent` lists passed to
///   `render(frameCount:timestampSampleTime:output:events:midiEmitter:)`.
/// - AUv2 component shims schedule with
///   `scheduleMIDIEvent(status:data1:data2:offsetSampleFrame:)` — the
///   `MusicDeviceMIDIEvent` mapping — and
///   `scheduleParameterEvent(address:value:offsetSampleFrame:)` — the
///   offset `AudioUnitSetParameter` mapping — before the next render
///   call, or hand a fixed `ChimeraAudioScheduledEvent` array to
///   `render(frameCount:timestampSampleTime:output:scheduledEvents:
///   scheduledEventCount:midiEmitter:)`. All sources merge in sample-offset
///   order inside every render call.
///
/// Lifecycle: the C engine instance and every realtime buffer exist only
/// between `allocateRenderResources(sampleRate:maximumFrames:)` and
/// `deallocateRenderResources()`. The AU contract guarantees no render call
/// runs concurrently with either, so those two methods create and destroy
/// the instance off the audio thread; while rendering can happen, only the
/// single realtime thread calls `chimera_*` on the instance.
///
/// Control paths:
///   - Non-realtime producers (UI, host parameter observers) push
///     `enqueue*` commands into a fixed 1024-slot MPSC bridge queue; the
///     render thread drains it without blocking at the start of every
///     block. `try_pop` may transiently report "nothing" while a producer
///     holds the queue lock; leftover commands then apply one block later.
///   - Host realtime automation arrives either as `AURenderEvent` lists
///     or through the preallocated schedule ring (single-producer,
///     barrier-ordered, no lock, no allocation — see
///     `scheduleMIDIEvent(status:data1:data2:offsetSampleFrame:)`), and
///     applies at sample offsets inside the block. Ramped automation
///     (AURenderEvent `.parameterRamp`, ramped `AudioUnitScheduleParameters`
///     through `scheduleRampEvent(address:startValue:endValue:
///     durationInFrames:offsetSampleFrame:)`, or a `kindRamp` node of a
///     caller array) interpolates linearly from its start to end value
///     across its duration: the master output gain per output sample
///     exactly, engine parameters on a ramp-anchored 32-frame grid, a
///     pronunciation ramp's end index at its end; a ramp crossing a
///     block boundary carries its exactly interpolated value and
///     remaining duration. The render thread alone owns the ramp records
///     (preallocated, one slot per parameter address) — no allocation,
///     no locks.
///   - Every accepted change is published to the lock-free bridge mirror,
///     readable from any thread through the `mirrored*` accessors.
///
/// Realtime discipline inside every `render(...)` overload: no allocation,
/// no blocking lock (the bridge queue's `try_pop` is nonblocking by
/// design; the schedule ring is lock-free), no Objective-C, no `String`,
/// no arrays built. The 99 canonical-IPA phoneme C strings are captured
/// as precomputed pointers at allocation, and the `Pronunciation` lookup
/// tables are prewarmed there as well.
///
/// Head publication: the render thread owns the engine instance, so the
/// 2D midsagittal head (`chimera_build_head`) is published through a
/// two-slot seqlock (`ChimeraBridgeSnapshot`): the render thread builds
/// into a preallocated scratch at most once per 1470 rendered engine
/// frames (30 Hz at 44100) and publishes; the UI reads it from any
/// thread with `copyHead(into:)`, which never calls the engine.
/// The render call's MIDI-output emitter, called synchronously on the
/// realtime thread for each message the engine emits with its absolute
/// sample time (the block timestamp plus the emitting transition's offset).
/// Returns `true` when the message was accepted for delivery; `false`
/// when the transport refused it. Must be realtime-safe (no allocation,
/// no blocking lock). A nil emitter means no output path: nothing is
/// delivered and nothing is claimed as emitted.
public typealias ChimeraMIDIOutputEmitter =
    (MIDIChannelVoiceMessage, AUEventSampleTime) -> Bool

public final class ChimeraRenderEngine: @unchecked Sendable {
    // MARK: constants

    /// The engine's fixed internal sample rate.
    public static let engineSampleRate: Double = 44100

    /// Command queue capacity (fixed when the bridge is created).
    public static let queueCapacity: UInt32 = 1024

    /// Schedule ring capacity: the fixed bound of simultaneously queued
    /// legacy MIDI/parameter events.
    public static let scheduleCapacity: Int = 1024

    /// Head snapshot cadence: the render thread builds and publishes at
    /// most once per this many rendered engine frames (30 Hz at 44100).
    public static let headPublishInterval: Int64 = 1470

    /// Pitch ceiling the engine accepts (`CH_PITCH_MAX`); note and preview
    /// pitches clamp to it so every MIDI note number is playable.
    static let pitchMaximum: Float = 10000

    /// Upper bound of commands drained at the start of one block: the
    /// queue capacity, so a stuck producer can never pin the render thread.
    static let drainBound: UInt32 = ChimeraRenderEngine.queueCapacity

    /// The default selection: `Pronunciation` index 0 ("AA"), which is
    /// also the mirror's zero-initialized phoneme word.
    private static let defaultPhoneme: Pronunciation = .aa

    /// The default manual preview pitch (the male body's default speaking
    /// pitch, the engine's own default for a fresh instance).
    static let defaultManualPitch: Float = 112

    /// The engine-parameter ramp grid: while a ramp on an engine
    /// parameter (address `0...28`) runs, the kernel re-applies the
    /// interpolated value at every this-many frames *from the ramp's
    /// start* — the grid is anchored to the ramp, never to block
    /// boundaries, so the rendered stream never depends on how the host
    /// slices blocks. Finer steps cannot be audible (the engine's own
    /// control loop advances every 64 samples), and a per-frame grid
    /// would re-morph the body mix on every frame of a gender/age ramp.
    /// The master gain needs no grid — it is adapter-applied and
    /// interpolates per output sample exactly — and a pronunciation ramp
    /// applies its end index at the ramp's end.
    static let rampStepFrames = 32

    /// One record slot per AU parameter address: engine parameters by
    /// index (`0...28`), then pronunciation, then master gain. At most
    /// one ramp is active per address at any time — a new ramp on the
    /// same address replaces it, and an immediate change of the address
    /// cancels it.
    static let rampRecordCount = Int(ChimeraAudioAddress.parameterCount) + 2
    static let rampRecordPronunciation = Int(ChimeraAudioAddress.parameterCount)
    static let rampRecordMasterGain = ChimeraRenderEngine.rampRecordPronunciation + 1

    // MARK: bridge (created in init, destroyed in deinit)

    let queue: OpaquePointer
    let mirror: OpaquePointer
    private let stampBox = CommandStampBox()

    // MARK: allocation state (allocate/deallocate thread only)

    /// The C engine instance handle (`chimera.h`'s incomplete struct type
    /// imports as an opaque pointer). Non-nil exactly between
    /// allocate/deallocate.
    var engine: OpaquePointer?
    var scratch: UnsafeMutablePointer<Float>?
    var scratchCapacity = 0
    var outMono: UnsafeMutablePointer<Float>?
    var ownedL: UnsafeMutablePointer<Float>?
    var ownedR: UnsafeMutablePointer<Float>?
    var symbols: [UnsafePointer<CChar>] = []
    var sampleRate: Double = 0
    var maximumFrames: AUAudioFrameCount = 0
    var isDirectRate = false
    private var hasAllocatedOnce = false

    // MARK: render-thread state

    var voice = VoiceState()
    /// The engine's actual selection (render thread + lifecycle). The
    /// mirror's phoneme word holds the optimistic target instead; the two
    /// converge as the render thread applies queued selections.
    var selected: Pronunciation = ChimeraRenderEngine.defaultPhoneme
    var masterGain: Float = ChimeraAudioAddress.masterGainDefault
    /// The manual preview pitch target (validated at its producer). This
    /// is the preview-only target the `.manualPitch` command stores; it
    /// is deliberately NOT what the pitch mirror (slot 30) holds — the
    /// mirror publishes the actual current pitch of the sounding voice
    /// (see `publishCurrentPitch(sounding:)`), and this target only
    /// reaches the engine while a preview sounds
    /// (`applyManualPitch(_:blockTimestamp:midiEmitter:)`).
    var manualPitch: Float = ChimeraRenderEngine.defaultManualPitch
    var amplitude: Float = 1

    // MARK: preview MIDI output state (render thread)

    /// The accepted (engine-clamped) pitch in Hz the ACTIVE preview wants
    /// to present on the MIDI output — the last accepted preview start, or
    /// the last live manual-pitch change while the preview sounds. Nil
    /// whenever no preview is active. Render thread only.
    var previewOutputHz: Double?

    /// The MIDI note the receiver currently holds for the preview (its
    /// note-on was delivered). Non-nil means exactly one note-off +
    /// center-bend pair is owed, exactly once, before any new note-on.
    /// Render thread only.
    var previewEmittedNote: UInt8?

    /// The phoneme the ACTIVE preview started with — the subject of the
    /// initial pronunciation snapshot on the MIDI output. Set at every
    /// accepted preview start, cleared with the preview (stop, takeover,
    /// panic, reset, teardown, resource deallocation). Render thread only.
    var previewOutputPhoneme: Pronunciation?

    /// True when the last cleanup attempt (note-off + center bend) was
    /// not fully delivered: the receiver still holds `previewEmittedNote`
    /// and the cycle start must re-attempt the cleanup before anything
    /// else may emit a note-on. Render thread only.
    var previewCleanupDebt = false

    /// True when a preview output transaction (establish, or a bend
    /// refresh for the held note) was refused by the transport and the
    /// cycle start must re-attempt it, with the shape it must take.
    enum PreviewOutputRetry: Equatable {
        /// Nothing pending.
        case none
        /// The full preview-start transaction: the preview phoneme's
        /// six-message NRPN snapshot, then the bend and note-on,
        /// re-attempted in that exact shape at the retry's sample time
        /// (the wire behavior mandates the snapshot on every accepted
        /// start).
        case establish
        /// The continuation of a live retune whose note-on was refused
        /// after its cleanup: bend, note-on (the setup is already on the
        /// receiver — it is emitted on starts, not retunes).
        case retune
        /// A same-note bend refresh that was refused.
        case bendOnly
    }

    /// The pending re-attempt, if any. Render thread only.
    var previewOutputRetry: PreviewOutputRetry = .none

    /// Cumulative count of preview outputs withheld at the representable
    /// boundary: accepted preview starts or live pitch changes whose
    /// frequency has no standards-correct note+bend representation — the
    /// output is withheld (or the emitted note cleaned up) rather than
    /// recording a wrong pitch; local audio always continues.
    /// Monotonic, like `droppedCommandCount`.
    var previewUnrepresentableCount = 0

    /// Backing storage of the public `previewMIDIRefusedCount` observer
    /// (a stored property cannot share the computed property's name).
    /// Cumulative count of messages the transport refused, since `init`.
    /// A refusal of a note-off/cleanup is never final — the owed note is
    /// re-attempted at later cycle starts — but the counter reports the
    /// transport pressure.
    var previewMIDIRefusals = 0

    /// Streaming resampler state. The retained pair (`resamplePrev`,
    /// `resampleCur`) holds the engine samples at absolute indices
    /// `resamplePairIndex` and `resamplePairIndex + 1`; `resamplePhase` in
    /// [0, 1) is the next host output's fractional position between them
    /// (position = pairIndex + phase); `renderedTotal` is the absolute
    /// count of engine frames rendered since allocation, always
    /// `pairIndex + 2` at block boundaries, so the pair is fully
    /// materialized. The pair carries the block-boundary history.
    var resamplePairIndex: Int64 = 0
    var resamplePhase: Double = 0
    var resamplePrev: Float = 0
    var resampleCur: Float = 0
    var renderedTotal: Int64 = 0

    // MARK: legacy schedule ring (created in init; see ScheduledEvent.swift)

    /// Preallocated ring slots; capacity `scheduleCapacity`.
    var scheduleSlots: [ChimeraAudioScheduledEvent] =
        Array(repeating: ChimeraAudioScheduledEvent(), count: ChimeraRenderEngine.scheduleCapacity)
    /// Producer index (monotonic; slot is `tail % capacity`). Single
    /// producer, barrier-ordered against the render consumer.
    var scheduleTail = 0
    /// Consumer index (monotonic; render thread only).
    var scheduleHead = 0
    /// This block's carried (not-yet-due) events and the next block's
    /// collector, double-buffered; render thread only. Sized for a full
    /// ring plus a full carry.
    var carrySlots: [ChimeraAudioScheduledEvent] =
        Array(repeating: ChimeraAudioScheduledEvent(), count: 2 * ChimeraRenderEngine.scheduleCapacity)
    var carryCount = 0
    var nextCarrySlots: [ChimeraAudioScheduledEvent] =
        Array(repeating: ChimeraAudioScheduledEvent(), count: 2 * ChimeraRenderEngine.scheduleCapacity)
    var nextCarryCount = 0

    // MARK: active parameter ramps (render thread)

    /// One active (or block-carried) parameter ramp. The record holds the
    /// ramp's ORIGINAL linear span — start value, end value, total
    /// duration — plus how far that span has progressed at this block's
    /// anchor; a block carry advances only the elapsed frame count and
    /// re-bases the block-relative positions, never re-quantizing the
    /// endpoints, so every evaluation anywhere along the ramp (any block
    /// slicing) is the same Double-arithmetic point on the same line.
    struct ActiveRamp {
        var active = false
        /// The AU parameter address: an engine parameter index `0...28`,
        /// `ChimeraAudioAddress.pronunciation` or
        /// `ChimeraAudioAddress.masterGain`.
        var address: AUParameterAddress = 0
        /// The ramp's value at its original start.
        var startValue: Float = 0
        /// The end value, clamped into the parameter's static range at
        /// registration (the whole ramp then stays inside the range).
        var endValue: Float = 0
        /// The ramp's total length in frames (>= 1; a zero-duration ramp
        /// is realized as an immediate event and never registers).
        var duration: Int = 0
        /// Frames from the original start to this block's anchor
        /// (`anchorPosition`).
        var elapsedAtAnchor: Int = 0
        /// The anchor's block-relative position: the ramp's start offset
        /// in its first block, 0 in every carried block.
        var anchorPosition: Int = 0
        /// The next boundary this ramp is due at: an engine-parameter grid
        /// step or the ramp's end (block-relative). Gain and pronunciation
        /// ramps are due only at their end.
        var nextPosition: Int = 0
    }

    /// One preallocated slot per AU parameter address (see
    /// `rampRecordCount`); render thread only — registration, stepping,
    /// completion, cancellation and block carry all happen on the single
    /// realtime thread, so no synchronization is ever needed.
    var rampRecords: [ChimeraRenderEngine.ActiveRamp] =
        Array(repeating: ActiveRamp(), count: ChimeraRenderEngine.rampRecordCount)

    // MARK: head snapshot (allocated in allocate, published on render)

    /// The two-slot seqlock the render thread publishes whole
    /// `ChimeraHead` frames to. Created at allocation, destroyed with
    /// the resources.
    var headSnapshot: OpaquePointer?
    /// The engine-instance-sized head build target: preallocated so
    /// `chimera_build_head` never touches the render thread's stack or
    /// the allocator.
    var headScratch: UnsafeMutablePointer<ChimeraHead>?
    /// Rendered engine frames since the last head publish; render thread.
    var headFramesSincePublish: Int64 = 0

    // MARK: - lifecycle

    public init() {
        // Both bridge contexts are small fixed-size allocations made once,
        // here, off the realtime thread. Only process-wide OOM can fail
        // them, and the capacities are compile-time constants far inside
        // the bridge's bounds.
        guard let q = chimera_bridge_queue_create(Self.queueCapacity),
              let m = chimera_bridge_mirror_create(ChimeraAudioMirrorSlot.count) else {
            fatalError("ChimeraBridge context allocation failed")
        }
        queue = q
        mirror = m
        seedOptimisticDefaults()
    }

    /// Seeds the mirror with the accepted defaults so a host GetParameter
    /// or a UI poll reads sensible values before the first allocation.
    /// Instance-free engine metadata only — no engine exists yet.
    ///
    /// From here on the mirror is the optimistic target state: producers
    /// (enqueue/schedule) update it the moment they accept a value, the
    /// render thread applies the same value to the engine and only
    /// re-mirrors host-sourced changes, and the lifecycle never
    /// overwrites it with engine-actual state.
    private func seedOptimisticDefaults() {
        for slot in 0..<ChimeraAudioMirrorSlot.parameterCount {
            mirrorStore(slot, chimera_parameter_default(parameter(Int(slot))))
        }
        mirrorStore(ChimeraAudioMirrorSlot.gain, ChimeraAudioAddress.masterGainDefault)
        // The fresh engine's own default pitch — also the initial manual
        // preview target, so the seeded display, the preview target and a
        // not-yet-started engine all agree before the first render.
        mirrorStore(ChimeraAudioMirrorSlot.pitch, Self.defaultManualPitch)
        chimera_bridge_mirror_set_phoneme(mirror, UInt32(Self.defaultPhoneme.rawValue))
        chimera_bridge_mirror_set_generation(mirror, 0)
    }

    deinit {
        // The AU contract releases the engine only after
        // deallocateRenderResources(); destroy defensively if a caller
        // forgot (render must already have stopped for this object to be
        // deinitable).
        if let engine { chimera_destroy(engine) }
        scratch?.deallocate()
        outMono?.deallocate()
        ownedL?.deallocate()
        ownedR?.deallocate()
        headScratch?.deallocate()
        if let headSnapshot { chimera_bridge_snapshot_destroy(headSnapshot) }
        chimera_bridge_queue_destroy(queue)
        chimera_bridge_mirror_destroy(mirror)
    }

    /// Whether `allocateRenderResources` currently holds resources. Read
    /// from the lifecycle thread only.
    public var isAllocated: Bool { engine != nil }

    /// Allocates the C engine instance and every realtime buffer for one
    /// (sample rate, maximum block size) configuration. Any positive finite
    /// host rate and any positive maximum block size are accepted; the
    /// engine's own rate is fixed at 44100.
    ///
    /// The first allocation seeds the mirror from the engine's defaults.
    /// A reallocation (host rate or block size change) restores the
    /// previously accepted parameter values, gain, selection and the
    /// manual preview pitch from the mirror, so a host reconfiguration
    /// never resets the patch — the mirrored actual pitch carries over
    /// as the next manual preview pitch. The note stack, preview, bends,
    /// pedals and the resampler position always start fresh.
    ///
    /// Call from a non-realtime thread, with no concurrent `render(...)`.
    @discardableResult
    public func allocateRenderResources(sampleRate: Double, maximumFrames: AUAudioFrameCount) -> Bool {
        guard sampleRate.isFinite, sampleRate > 0, maximumFrames > 0 else { return false }
        releaseResourcesInternal()

        guard let instance = chimera_create() else { return false }
        engine = instance

        // Precomputed canonical-IPA C strings for all 99 catalog rows,
        // captured from the engine's own stable catalog
        // (`chimera_phoneme_ipa`) and cross-checked row by row against
        // the ChimeraCore `Pronunciation` mirror — count, IPA, X-SAMPA,
        // base ARPAbet, the canonical `id` ↔ AU `rawValue` mapping in
        // both directions, the NRPN dictionary constants and both
        // dictionary-local wire values, both index lookups and the
        // resolver's own `chimera_phoneme_valid` — so a row can never
        // name the wrong phoneme and the two catalogs can never drift
        // apart. A violated contract fails the allocation loudly. This
        // also prewarms Pronunciation's lookup tables off the realtime
        // thread.
        let rowCount = Pronunciation.allCases.count
        guard chimera_phoneme_count() == UInt32(rowCount),
              PronunciationDictionary.allCases.count == 2,
              // The wire dictionary IDs are the protocol's own: IPA 127
              // (CC38 = the shifted raw index 1...99) and ARPABET 76 —
              // the latter also the engine's exported
              // CHIMERA_NRPN_DICTIONARY_ARPABET constant.
              PronunciationDictionary.ipa.rawValue == 127,
              PronunciationDictionary.arpabet.rawValue == UInt8(CHIMERA_NRPN_DICTIONARY_ARPABET)
        else {
            releaseResourcesInternal()
            return false
        }
        var catalog: [UnsafePointer<CChar>] = []
        catalog.reserveCapacity(rowCount)
        for phoneme in Pronunciation.allCases {
            let index = UInt32(phoneme.rawValue)
            guard let ipa = chimera_phoneme_ipa(index),
                  strcmp(ipa, phoneme.ipa) == 0,
                  let xSampa = chimera_phoneme_xsampa(index),
                  strcmp(xSampa, phoneme.xSampa) == 0,
                  phoneme.ipa.withCString({ chimera_phoneme_valid($0) == 1 }),
                  phoneme.ipa.withCString({ chimera_phoneme_index($0) == Int32(phoneme.rawValue) }),
                  // The canonical IPA-number ID and the AU raw index map
                  // one-to-one in both directions, exactly as in C.
                  chimera_phoneme_id(index) == phoneme.id,
                  chimera_phoneme_index_for_id(phoneme.id) == Int32(phoneme.rawValue),
                  // The original one-letter ARPAbet values must agree
                  // row by row (-1 where the ARPAbet dictionary has no
                  // value), and each byte must resolve back to its row.
                  chimera_phoneme_arpabet_value(index)
                      == (phoneme.arpabetValue.map { Int32($0) } ?? -1)
            else {
                releaseResourcesInternal()
                return false
            }
            if let arpabetValue = phoneme.arpabetValue {
                guard chimera_phoneme_index_for_arpabet_value(UInt32(arpabetValue))
                          == Int32(phoneme.rawValue)
                else {
                    releaseResourcesInternal()
                    return false
                }
            }
            if let arpabet = phoneme.arpabet {
                guard let arpabetC = chimera_phoneme_arpabet(index),
                      strcmp(arpabetC, arpabet) == 0,
                      arpabet.withCString({ chimera_phoneme_index($0) == Int32(phoneme.rawValue) })
                else {
                    releaseResourcesInternal()
                    return false
                }
            } else {
                guard chimera_phoneme_arpabet(index) == nil else {
                    releaseResourcesInternal()
                    return false
                }
            }
            catalog.append(ipa)
        }
        guard chimera_phoneme_id(UInt32(rowCount)) == 0,
              chimera_phoneme_index_for_id(0) == -1 else {
            releaseResourcesInternal()
            return false
        }
        symbols = catalog
        for phoneme in Pronunciation.allCases {
            _ = Pronunciation(id: phoneme.id)
            _ = Pronunciation(ipa: phoneme.ipa)
            if let arpabet = phoneme.arpabet {
                _ = Pronunciation(arpabet: arpabet)
            }
            if let arpabetValue = phoneme.arpabetValue {
                _ = Pronunciation(arpabetValue: arpabetValue)
            }
            // The IPA dictionary's value is the raw index shifted one
            // octet upward: prewarm and validate the shifted mapping the
            // emission and the decoder both use (CC38 = 0 is unused and
            // resolves to nothing).
            guard PronunciationDictionary.ipa.phoneme(for: phoneme.ipaValue) == phoneme else {
                releaseResourcesInternal()
                return false
            }
        }

        self.sampleRate = sampleRate
        self.maximumFrames = maximumFrames
        isDirectRate = sampleRate == Self.engineSampleRate

        // Scratch sizing: at 44100 a block renders exactly frameCount
        // frames; at any other rate it renders ceil(frameCount * engine
        // rate / host rate) plus the one-sample interpolation lookahead and
        // event-rounding margin, bounded by maximumFrames.
        let capacity: Int
        if isDirectRate {
            capacity = Int(maximumFrames)
        } else {
            let scaled = (Double(maximumFrames) * Self.engineSampleRate / sampleRate).rounded(.up)
            capacity = max(Int(scaled) + 8, 16)
        }
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        scratchCapacity = capacity
        outMono = UnsafeMutablePointer<Float>.allocate(capacity: Int(maximumFrames))
        ownedL = UnsafeMutablePointer<Float>.allocate(capacity: Int(maximumFrames))
        ownedR = UnsafeMutablePointer<Float>.allocate(capacity: Int(maximumFrames))

        // Head publication: the two-slot seqlock and the preallocated
        // build target. A failed snapshot context fails the allocation.
        guard let snapshot = chimera_bridge_snapshot_create(UInt32(MemoryLayout<ChimeraHead>.size)) else {
            releaseResourcesInternal()
            return false
        }
        headSnapshot = snapshot
        headScratch = UnsafeMutablePointer<ChimeraHead>.allocate(capacity: 1)
        headFramesSincePublish = 0

        // The mirror always holds the accepted target state — the
        // defaults seeded in init() plus everything producers scheduled
        // since, whether or not a render applied it yet — so restoring
        // from it is correct for the first allocation as well.
        restorePatchFromMirror()
        hasAllocatedOnce = true

        // The initial head, built and published here from the owning
        // initialization thread (rendering cannot run during allocation,
        // so this instance call follows the same lifecycle discipline as
        // the parameter restore above). A failed build leaves the
        // snapshot's zeroed frame, which still reads as published.
        if chimera_build_head(engine, headScratch) == CHIMERA_OK {
            chimera_bridge_snapshot_publish(headSnapshot, headScratch)
        }

        publishSelectionAndStarted(started: false)
        return true
    }

    /// Releases the C engine instance and all realtime buffers. Idempotent;
    /// call from a non-realtime thread, with no concurrent `render(...)`.
    public func deallocateRenderResources() {
        releaseResourcesInternal()
    }

    /// The teardown half shared by deallocation and reallocation.
    private func releaseResourcesInternal() {
        if let instance = engine {
            chimera_destroy(instance)
            engine = nil
        }
        scratch?.deallocate()
        scratch = nil
        scratchCapacity = 0
        outMono?.deallocate()
        outMono = nil
        ownedL?.deallocate()
        ownedL = nil
        ownedR?.deallocate()
        ownedR = nil
        headScratch?.deallocate()
        headScratch = nil
        if let snapshot = headSnapshot {
            chimera_bridge_snapshot_destroy(snapshot)
            headSnapshot = nil
        }
        headFramesSincePublish = 0
        symbols = []

        voice = VoiceState()
        amplitude = 1
        // The preview MIDI output state dies with the realtime resources:
        // the AU lifecycle delivers any owed cleanup through
        // `finalizePreviewMIDIOutput(midiEmitter:)` BEFORE this runs (the
        // same no-concurrent-render contract), so nothing is left owed here.
        previewOutputHz = nil
        previewEmittedNote = nil
        previewOutputPhoneme = nil
        previewCleanupDebt = false
        previewOutputRetry = .none
        rampRecords = Array(repeating: ActiveRamp(), count: Self.rampRecordCount)
        resamplePairIndex = 0
        resamplePhase = 0
        resamplePrev = 0
        resampleCur = 0
        renderedTotal = 0
        publishSelectionAndStarted(started: false)
    }

    /// Allocation: apply the mirror's optimistic target state to the fresh
    /// engine instance — on the first allocation this is exactly the
    /// defaults seeded in `init()` plus anything producers scheduled
    /// before allocating; on a reallocation it also carries any
    /// not-yet-rendered pending patch. Every mirrored value was validated
    /// and clamped at its producer, so the engine's clamping setters
    /// accept them unchanged. Values that already match are skipped, so a
    /// default-state restore leaves the fresh instance's pristine rest
    /// state untouched (a body-mix write, even with the same value, would
    /// re-seat the mix on an engine that still morphs). The gender/age
    /// slots restore normalized to 0 — the fixed-male gate against a
    /// stale nonzero body-mix mirror reaching a fresh engine. The pitch
    /// mirror's value — the last actual pitch before the reconfiguration,
    /// or the pending preview target — becomes the fresh instance's
    /// manual preview pitch, so the next preview continues where the
    /// voice left off; no phoneme is restarted here (a fresh instance has
    /// no active engine phoneme). The mirror itself is never overwritten
    /// here, and the generation word is never reset, so the UI's liveness
    /// stamp and any pending selection survive reconfigurations.
    private func restorePatchFromMirror() {
        for slot in 0..<ChimeraAudioMirrorSlot.parameterCount {
            let param = parameter(Int(slot))
            var target = mirrorLoad(slot)
            // Fixed male: a finite stale body-mix mirror normalizes to 0
            // exactly as every producer path does; a non-finite slot
            // passes through unchanged and fails in the engine setter as
            // before.
            if (slot == UInt32(CHIMERA_PARAM_GENDER.rawValue) || slot == UInt32(CHIMERA_PARAM_AGE.rawValue)),
               target.isFinite {
                target = 0
            }
            if chimera_get_parameter(engine, param) != target {
                _ = chimera_set_parameter(engine, param, target)
            }
        }
        let gain = mirrorLoad(ChimeraAudioMirrorSlot.gain)
        masterGain = min(max(gain, ChimeraAudioAddress.masterGainMinimum), ChimeraAudioAddress.masterGainMaximum)
        let pitch = mirrorLoad(ChimeraAudioMirrorSlot.pitch)
        manualPitch = (pitch.isFinite && pitch > 0 && pitch <= Self.pitchMaximum)
            ? pitch
            : Self.defaultManualPitch
        let phonemeIndex = chimera_bridge_mirror_phoneme(mirror)
        selected = Pronunciation(rawValue: UInt8(truncatingIfNeeded: phonemeIndex)) ?? Self.defaultPhoneme
    }

    // MARK: - non-realtime enqueue API

    /// Pushes one command; returns false (and counts a drop in
    /// `droppedCommandCount`) only when the queue is momentarily full.
    /// Callable from any non-realtime thread, concurrently.
    @discardableResult
    public func enqueue(_ kind: ChimeraAudioCommandKind,
                        address: UInt32 = 0,
                        auxiliary: UInt32 = 0,
                        value: Float = 0) -> Bool {
        var command = ChimeraBridgeCommand()
        command.kind = kind.rawValue
        command.address = address
        command.auxiliary = auxiliary
        command.value = value
        command.generation = stampBox.next()
        return chimera_bridge_queue_push(queue, &command) == CHIMERA_BRIDGE_OK
    }

    /// Sets one engine parameter by `ChimeraParameter` index (address
    /// `0...28`). The value is validated and clamped to the parameter's
    /// static engine range here, the accepted target is mirrored
    /// immediately (a host GetParameter or UI poll sees it before any
    /// render), and the render thread later applies the same value to
    /// the engine. Non-finite values are refused without queueing.
    @discardableResult
    public func enqueueParameter(_ parameter: ChimeraParameter, value: Float) -> Bool {
        let index = Int(parameter.rawValue)
        guard parameter.rawValue >= 0, index < Int(ChimeraAudioAddress.parameterCount) else { return false }
        guard let clamped = clampedParameterValue(index, value) else { return false }
        mirrorStore(UInt32(index), clamped)
        return enqueue(.parameter, address: UInt32(index), value: clamped)
    }

    /// Sets the gender/age body mix atomically: `value` = gender `0...1`,
    /// `auxiliary` = `Float(age).bitPattern` (age `0...1`). Both validate
    /// like any parameter and — the body mix being fixed male — every
    /// finite value normalizes to 0 before it is mirrored or queued, so
    /// the command is always an inert same-value write; non-finite values
    /// are refused without queueing. The plumbing is kept unchanged for a
    /// future morphing engine.
    @discardableResult
    public func enqueueBodyMix(gender: Float, age: Float) -> Bool {
        guard let clampedGender = clampedParameterValue(0, gender),
              let clampedAge = clampedParameterValue(1, age) else { return false }
        mirrorStore(0, clampedGender)
        mirrorStore(1, clampedAge)
        return enqueue(.bodyMix, auxiliary: clampedAge.bitPattern, value: clampedGender)
    }

    /// Idempotently selects a phoneme: the mirror's selection (phoneme
    /// word plus a generation bump that preserves the started bit) moves
    /// immediately, so the UI sees the accepted target before any render;
    /// the render thread later applies it to the engine without touching
    /// the mirror again. A changed selection while a voice sounds
    /// transitions the sounding phoneme in place (`chimera_transition`:
    /// pitch, amplitude, note identity, preview state and the audio's
    /// continuity are preserved; the voice then sounds the new phoneme,
    /// which a subsequent body morph retargets); while silent the change
    /// only arms the next voice start. With `emitMIDI`, the six-message
    /// pronunciation NRPN transaction is emitted exactly once through the
    /// render call's MIDI emitter at the current block timestamp,
    /// carrying the phoneme's value in the IPA dictionary (CC6 = 127,
    /// CC38 = the shifted raw index / `ipaValue` = `rawValue + 1`, not
    /// the canonical `id`); without it the selection only changes
    /// silently (incoming NRPN and host parameter automation never
    /// emit).
    @discardableResult
    public func enqueueSelectedPhoneme(_ phoneme: Pronunciation,
                                       emitMIDI: Bool = false,
                                       channel: UInt8 = 0) -> Bool {
        guard channel <= 15 else { return false }
        optimisticallySelect(phoneme)
        let auxiliary = (emitMIDI ? UInt32(1) : 0) | UInt32(channel) << 8
        return enqueue(.selectPhoneme, address: UInt32(phoneme.rawValue), auxiliary: auxiliary)
    }

    /// Starts a preview of one phoneme at a manual pitch in Hz: it
    /// temporarily cancels the audible host voice while keeping the note
    /// stack, and stops on `enqueuePreviewStop()` or the next host
    /// note-on. The render kernel also presents the accepted (clamped)
    /// pitch on the MIDI output (snapshot, bend, note-on at the
    /// command's sample offset; see `ChimeraAudioCommandKind.previewStart`).
    @discardableResult
    public func enqueuePreviewStart(_ phoneme: Pronunciation, hz: Float) -> Bool {
        guard hz.isFinite, hz > 0, hz <= Self.pitchMaximum else { return false }
        return enqueue(.previewStart, address: UInt32(phoneme.rawValue), value: hz)
    }

    /// Releases the preview, then resumes the most recent held/sustained
    /// host note if any, else stops the voice. The preview's emitted MIDI
    /// note — if any — is released exactly once at the command's sample
    /// offset; a stale release after a takeover emits nothing.
    @discardableResult
    public func enqueuePreviewStop() -> Bool {
        enqueue(.previewStop)
    }

    /// Sets the manual preview pitch in Hz. It affects previews only —
    /// MIDI notes own the active pitch — and is stored as the render
    /// side's private preview target, never directly as the pitch mirror.
    ///
    /// The pitch mirror (slot 30) is the actual current pitch, and the
    /// engine is never called here (this runs on a producer thread).
    /// While a voice is started (the mirror's started bit — at worst one
    /// block stale — is set) the mirror is left alone, so the actual
    /// note/bend pitch stays visible and the next render re-publishes
    /// it; the edit still takes effect as the stored preview target
    /// through the queued command. While no voice is started the
    /// accepted target is mirrored immediately, optimistically, so the
    /// UI sees its own edit at once; the render thread never overwrites
    /// the mirror while silent (`publishCurrentPitch(sounding:)` skips
    /// the store), so the pending preview target stays displayed until
    /// a preview or note publishes an actual pitch.
    @discardableResult
    public func enqueueManualPitch(hz: Float) -> Bool {
        guard hz.isFinite, hz > 0, hz <= Self.pitchMaximum else { return false }
        if chimera_bridge_mirror_generation(mirror) & ChimeraAudioSelectionSnapshot.isStartedBit == 0 {
            mirrorStore(ChimeraAudioMirrorSlot.pitch, hz)
        }
        return enqueue(.manualPitch, value: hz)
    }

    /// Unit reset: clears every note, the preview, all pitch bends and
    /// sustain pedals, and calls `chimera_reset`. Parameters, the
    /// selection, gain and the manual pitch are kept.
    @discardableResult
    public func enqueueReset() -> Bool {
        enqueue(.reset)
    }

    // MARK: - mirror accessors (any thread)

    /// Reads one mirror float slot: `0...28` engine parameters by index,
    /// `ChimeraAudioMirrorSlot.gain`, `ChimeraAudioMirrorSlot.pitch`.
    /// Untouched slots read 0.
    public func mirroredSlot(_ slot: UInt32) -> Float {
        mirrorLoad(slot)
    }

    /// The mirrored selection, read consistently: the phoneme word and the
    /// generation word are re-read until they agree, so `phonemeIndex` and
    /// `generationWord` belong to one point in the render timeline.
    public func mirroredSelection() -> ChimeraAudioSelectionSnapshot {
        for _ in 0..<16 {
            let word1 = chimera_bridge_mirror_generation(mirror)
            let phoneme = chimera_bridge_mirror_phoneme(mirror)
            let word2 = chimera_bridge_mirror_generation(mirror)
            if word1 == word2 {
                return ChimeraAudioSelectionSnapshot(phonemeIndex: phoneme, generationWord: word1)
            }
        }
        // A producer race this persistent cannot happen from one render
        // thread; fall back to the last observed pair.
        let phoneme = chimera_bridge_mirror_phoneme(mirror)
        return ChimeraAudioSelectionSnapshot(phonemeIndex: phoneme,
                                             generationWord: chimera_bridge_mirror_generation(mirror))
    }

    /// The mirrored selection as a `Pronunciation`, when valid.
    public var mirroredSelectedPhoneme: Pronunciation? {
        Pronunciation(rawValue: UInt8(truncatingIfNeeded: chimera_bridge_mirror_phoneme(mirror)))
    }

    /// Total commands refused because the queue was full, since `init`.
    public var droppedCommandCount: UInt32 {
        chimera_bridge_queue_dropped(queue)
    }

    // MARK: - preview MIDI output observability (readable from any thread)

    /// The MIDI note currently delivered to the MIDI-output receiver for
    /// the preview (its note-on was emitted), or nil when nothing is
    /// emitted: no preview, a frequency without a standards-correct
    /// note+bend representation (withheld), or after cleanup. Written by
    /// the render thread; read after a render call (tests) or as an
    /// informational UI read.
    public var previewMIDIEmittedNote: UInt8? { previewEmittedNote }

    /// Cumulative count of preview outputs withheld at the representable
    /// boundary (no note 0...127 ± 2 semitones represents the frequency;
    /// local audio continues, output is withheld rather than recording a
    /// wrong pitch).
    public var previewMIDIUnrepresentableCount: Int { previewUnrepresentableCount }

    /// Cumulative count of MIDI-output messages the transport refused,
    /// since `init`.
    public var previewMIDIRefusedCount: Int { previewMIDIRefusals }

    /// The teardown seam's final cleanup: delivers the owed preview
    /// note-off + center bend through `midiEmitter` (when a note is still
    /// held by the receiver) and clears the whole preview MIDI-output
    /// state, so teardown can never leave an owed note behind.
    ///
    /// MUST be called only when no render can run concurrently — the AU
    /// lifecycle contract guarantees initialize/uninitialize/close do not
    /// race the render thread, and this reads and clears render-thread-
    /// owned state on the calling lifecycle thread, exactly like
    /// `releaseResourcesInternal`. Delivered messages carry sample time 0
    /// (there is no render block context at teardown); refusals still
    /// count through the shared cleanup helper. Returns true when a
    /// cleanup was owed (a note-off + center bend delivery was
    /// attempted); with a nil emitter nothing can be delivered and the
    /// state simply clears (a note could only be owed if something was
    /// once delivered, which requires an emitter).
    @discardableResult
    public func finalizePreviewMIDIOutput(midiEmitter: ChimeraMIDIOutputEmitter?) -> Bool {
        let owed = previewEmittedNote
        if let note = owed {
            emitPreviewCleanup(note: note, at: 0, via: midiEmitter)
        }
        previewOutputHz = nil
        previewEmittedNote = nil
        previewOutputPhoneme = nil
        previewCleanupDebt = false
        previewOutputRetry = .none
        return owed != nil && midiEmitter != nil
    }

    // MARK: - head snapshot (UI side)

    /// Copies the latest consistently published head into `out`. Callable
    /// from any thread — the UI reader; it never calls the engine.
    ///
    /// The copy goes through a heap temporary: `out` is assigned only when
    /// the seqlock read was consistent, and a failed bounded copy leaves
    /// it completely untouched (try again on the next UI frame). Returns
    /// false when no snapshot is allocated.
    ///
    /// Lifetime: the snapshot is destroyed in `deallocateRenderResources`,
    /// so the AU must quiesce its UI reader before deallocating — the
    /// bridge's destroy contract ("once the writer and the reader have
    /// both stopped"), the same discipline the mirror and queue already
    /// follow.
    @discardableResult
    public func copyHead(into out: UnsafeMutablePointer<ChimeraHead>) -> Bool {
        guard let headSnapshot else { return false }
        let temporary = UnsafeMutablePointer<ChimeraHead>.allocate(capacity: 1)
        defer { temporary.deallocate() }
        if chimera_bridge_snapshot_copy_latest(headSnapshot, temporary) == 1 {
            out.pointee = temporary.pointee
            return true
        }
        return false
    }

    // MARK: - internal helpers

    /// `ChimeraParameter` for a parameter address/slot index.
    func parameter(_ index: Int) -> ChimeraParameter {
        // Index validated by every caller (0..<29) before this call; the
        // imported C enum's raw-value initializer is non-failable.
        ChimeraParameter(rawValue: UInt32(index))
    }

    /// Clamps one value into a parameter's static engine range
    /// (instance-free metadata; safe on any producer thread).
    ///
    /// The body mix is FIXED MALE: a finite GENDER/AGE value normalizes
    /// to 0 here — the one central gate every producer passes through —
    /// so immediate writes, body-mix commands, scheduled immediate
    /// events, scheduled ramps and their optimistic mirrors can never
    /// carry a nonzero body target. The parameters' public 0...1
    /// metadata is untouched; non-finite values are refused as before.
    func clampedParameterValue(_ index: Int, _ value: Float) -> Float? {
        guard value.isFinite else { return nil }
        if index == Int(CHIMERA_PARAM_GENDER.rawValue) || index == Int(CHIMERA_PARAM_AGE.rawValue) {
            return 0
        }
        var low: Float = 0
        var high: Float = 0
        chimera_parameter_range(parameter(index), &low, &high)
        return min(max(value, low), high)
    }

    /// Optimistic selection publication for producers (and the render
    /// thread's host-sourced changes): stores the phoneme word, then bumps
    /// the generation word's low bits while preserving the isStarted bit.
    /// Idempotent when the mirrored phoneme is unchanged. Every write is a
    /// single atomic word store, so readers stay consistent; two truly
    /// concurrent bumps can coalesce one increment — a benign liveness
    /// hiccup, never a torn pair.
    func optimisticallySelect(_ phoneme: Pronunciation) {
        if chimera_bridge_mirror_phoneme(mirror) == UInt32(phoneme.rawValue) {
            return
        }
        chimera_bridge_mirror_set_phoneme(mirror, UInt32(phoneme.rawValue))
        let word = chimera_bridge_mirror_generation(mirror)
        let generation = ((word & ~ChimeraAudioSelectionSnapshot.isStartedBit) &+ 1)
            & ~ChimeraAudioSelectionSnapshot.isStartedBit
        chimera_bridge_mirror_set_generation(mirror, generation | (word & ChimeraAudioSelectionSnapshot.isStartedBit))
    }

    func mirrorStore(_ slot: UInt32, _ value: Float) {
        chimera_bridge_mirror_set(mirror, slot, value)
    }

    func mirrorLoad(_ slot: UInt32) -> Float {
        chimera_bridge_mirror_get(mirror, slot)
    }

    /// Publishes the engine's started state into the generation word's
    /// bit 31, preserving the optimistic generation in the low bits (a
    /// pending producer bump is never overwritten with a stale counter).
    /// Skips the write when the bit already matches, keeping the window
    /// in which this read-modify-write could race a concurrent producer
    /// bump as small as it can be without a compare-and-swap.
    func publishSelectionAndStarted(started: Bool) {
        let word = chimera_bridge_mirror_generation(mirror)
        let bit = word & ChimeraAudioSelectionSnapshot.isStartedBit
        if (bit != 0) == started { return }
        chimera_bridge_mirror_set_generation(mirror,
                                             word & ~ChimeraAudioSelectionSnapshot.isStartedBit
                                             | (started ? ChimeraAudioSelectionSnapshot.isStartedBit : 0))
    }

    /// Publishes the actual current pitch (`chimera_get_pitch`) into the
    /// pitch mirror slot — called at the end of every allocated render,
    /// with the block's started state. While a voice sounds this makes
    /// the render thread the authority on slot 30: the mirror tracks the
    /// sounding note's bent pitch, a resumed note, or the preview's live
    /// pitch, never the manual preview target. While silent the store is
    /// skipped on purpose: the mirror then keeps the last actual pitch
    /// (after a note-off or preview stop) or the producer's optimistic
    /// pending preview target (`enqueueManualPitch(hz:)` writes it only
    /// while silent), so a UI pitch edit never snaps back and the
    /// engine's stored pitch — a value nothing sounds at — never
    /// displaces a meaningful display. One relaxed atomic store; the
    /// engine getter is a plain field read. Both realtime-safe.
    func publishCurrentPitch(sounding: Bool) {
        guard sounding else { return }
        mirrorStore(ChimeraAudioMirrorSlot.pitch, chimera_get_pitch(engine))
    }
}
