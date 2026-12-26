/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * MiniChimeraComponent — the AUv2 (AudioUnit) implementation behind the
 * ChimeraComponent.c dispatch shim. The shim owns the ABI (vtable,
 * Open/Close, selector lookup); this class owns every audio semantic and
 * is reachable only through the mc_* callbacks in
 * MiniChimeraComponentCallbacks.swift and the Cocoa view factory.
 *
 * Threading (the AUv2 host contract this class relies on and documents):
 *   - Lifecycle calls (initialize/uninitialize, properties, listener
 *     registration) arrive on host control threads, serialized by the
 *     host; the render thread is one separate thread.
 *   - CA_REALTIME_API entries (render, Get/SetParameter, MusicDevice
 *     events, ScheduleParameters) never allocate and never block: they
 *     touch only the ChimeraRenderEngine (lock-free scheduling and
 *     mirror) plus preallocated fixed-capacity storage.
 *   - Property-listener and render-notify registration happens outside
 *     render cycles (the standard host discipline); the render thread
 *     only ever reads the fixed-capacity arrays.
 *   - The Cocoa view is created on the main thread; its model methods
 *     are @MainActor witnesses of MiniChimeraViewModel and funnel into
 *     the engine's non-realtime command and schedule queues.
 *
 * The engine is one stable ChimeraRenderEngine for the component's whole
 * lifetime (its bridge mirror is usable before allocation); its C engine
 * instance and realtime buffers exist only between AudioUnitInitialize
 * and AudioUnitUninitialize.
 */

import AudioToolbox
import ChimeraAudio
import ChimeraComponent
import ChimeraCore
import ChimeraEngine
import Foundation

// The AUv2 ABI allows a null refcon/userData for registered callbacks,
// which the SDK headers hide behind assume_nonnull; these bit-cast
// signatures forward the stored registration verbatim. Function pointers
// have no Equatable in Swift 6, so identity compares their raw bits.
private typealias NullableRefconPropertyListener =
    @convention(c) (UnsafeMutableRawPointer?, AudioUnit, AudioUnitPropertyID,
                    AudioUnitScope, AudioUnitElement) -> Void

private typealias NullableRefconRenderCallback =
    @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                    UnsafePointer<AudioTimeStamp>, AudioUnitElement, UInt32,
                    UnsafeMutablePointer<AudioBufferList>?) -> OSStatus

private func sameFunction(_ a: AudioUnitPropertyListenerProc?, _ b: AudioUnitPropertyListenerProc?) -> Bool {
    unsafeBitCast(a, to: Optional<UnsafeRawPointer>.self) == unsafeBitCast(b, to: Optional<UnsafeRawPointer>.self)
}

private func sameFunction(_ a: AURenderCallback?, _ b: AURenderCallback?) -> Bool {
    unsafeBitCast(a, to: Optional<UnsafeRawPointer>.self) == unsafeBitCast(b, to: Optional<UnsafeRawPointer>.self)
}

// kAudioUnitProperty_MIDIOutputEventListCallback (property 63): the host
// installs an AUMIDIEventListBlock. The SDK's block typedef lives in a plain
// C header and does not import into Swift, so the block is held as its ObjC
// object (ownership transferred per the property docs) and called through
// this matching @convention(block) signature.
private typealias EventListOutputBlock =
    @convention(block) (AUEventSampleTime, UInt8, UnsafePointer<MIDIEventList>?) -> OSStatus

public final class MiniChimeraComponent: @unchecked Sendable {
    // MARK: constants

    /// Fixed capacity for registered property listeners (host control
    /// threads; registration outside render).
    private static let propertyListenerCapacity = 16
    /// Fixed capacity for registered render-notify callbacks.
    private static let renderNotifyCapacity = 8
    /// The single supported channel configuration: any in / stereo out.
    private static let channelInfo = AUChannelInfo(inChannels: 0, outChannels: 2)
    /// The one factory preset: number 0, "Default".
    private static let presetNumberDefault: Int32 = 0
    private static let presetNameDefault = "Default"
    /// The no-current-preset marker the present preset reports whenever
    /// the patch deviates from the factory defaults: number -1, "Custom".
    /// A host writing this marker back changes nothing — the next GET
    /// recomputes from the actual state.
    private static let presetNumberCustom: Int32 = -1
    private static let presetNameCustom = "Custom"
    /// The tail of a released voice, in seconds.
    private static let tailTimeSeconds: Float64 = 3
    /// The name of the one MIDI output stream: it carries the
    /// pronunciation NRPN echo (the six-message transaction) and the
    /// preview-note exchange (the initial phoneme snapshot, pitch bends,
    /// note-on/off), so it is no longer named for the pronunciation
    /// alone.
    private static let midiOutputName = "Chimera MIDI Output"
    /// The Cocoa view factory's ObjC class name.
    private static let viewFactoryClassName = "MiniChimeraViewFactory"
    /// MIDI 1.0 (kMIDIProtocol_1_0; the CoreMIDI enum case name does not
    /// import into Swift, so the ABI value is spelled out).
    private static let midiProtocol1: UInt32 = 1
    /// MIDI 2.0 (kMIDIProtocol_2_0): accepted as a host protocol — the
    /// framework converts the unit's MIDI 1.0 output to the host's
    /// protocol — but never reported or emitted by this unit.
    private static let midiProtocol2: UInt32 = 2
    /// Parameter events: 1 is kParameterEvent_Immediate, 2 is
    /// kParameterEvent_Ramped (their SDK constant names do not import
    /// into Swift; the values are the ABI).
    private static let parameterEventImmediate: UInt32 = 1
    private static let parameterEventRamped: UInt32 = 2
    /// AU event-listener event types: 0 is
    /// kAudioUnitEvent_ParameterValueChange, 1 is
    /// kAudioUnitEvent_BeginParameterChangeGesture, 2 is
    /// kAudioUnitEvent_EndParameterChangeGesture (their SDK constant names
    /// do not import into Swift; the values are the ABI).
    private static let eventParameterValueChange = AudioUnitEventType(rawValue: 0)!
    private static let eventBeginParameterChangeGesture = AudioUnitEventType(rawValue: 1)!
    private static let eventEndParameterChangeGesture = AudioUnitEventType(rawValue: 2)!

    // MARK: owned objects

    /// The render kernel; one instance for the component's whole
    /// lifetime, so the realtime path holds a stable object.
    public let engine = ChimeraRenderEngine()

    /// The preallocated MIDI output transport — the event-list view
    /// delivered through the host's property-63 block (created here,
    /// destroyed in `teardown()`).
    private var midiOutput: OpaquePointer?
    /// The host's event-list output block (property 63). Installed
    /// outside render (the host contract: MIDI-output properties change
    /// only between render cycles); cleared on teardown.
    private var eventListOutput: AnyObject?

    /// The host instance handle, set once in the constructor and handed
    /// back to property listeners.
    private let hostInstance: AudioComponentInstance

    /// Gates main-thread head reads against resource teardown. Reads are
    /// permitted only while resources are allocated, and teardown
    /// quiesces in-flight readers before destroying the engine's
    /// snapshot. The lock lives on main + lifecycle threads only; the
    /// render thread never touches it.
    private let headGate = HeadGate()

    // MARK: host configuration state (control threads, host-serialized)

    private var initialized = false
    private var outputFormat = MiniChimeraComponent.defaultStreamFormat(sampleRate: 44100)
    private var maximumFrames: AUAudioFrameCount = 4096
    private var shouldAllocateBuffer = true
    private var hostMIDIProtocol: UInt32 = MiniChimeraComponent.midiProtocol1

    // MARK: fixed-capacity registrations (control threads only)

    private struct PropertyListenerEntry {
        var id: AudioUnitPropertyID = 0
        var proc: AudioUnitPropertyListenerProc?
        var userData: UnsafeMutableRawPointer?
    }

    private struct RenderNotifyEntry {
        var proc: AURenderCallback?
        var userData: UnsafeMutableRawPointer?
    }

    private var propertyListeners: [PropertyListenerEntry] =
        Array(repeating: PropertyListenerEntry(), count: MiniChimeraComponent.propertyListenerCapacity)
    private var propertyListenerCount = 0
    private var renderNotifiers: [RenderNotifyEntry] =
        Array(repeating: RenderNotifyEntry(), count: MiniChimeraComponent.renderNotifyCapacity)
    private var renderNotifierCount = 0

    // MARK: lifecycle

    /// Called by `mc_construct` with the host's instance handle.
    public init(hostInstance: AudioComponentInstance) {
        self.hostInstance = hostInstance
        // Prewarm static parameter metadata off the realtime thread.
        _ = MiniChimeraParameterCatalog.definitions.count
        midiOutput = ChimeraMIDIOutputCreate()
    }

    deinit {
        teardown()
    }

    /// The `mc_destruct` half: quiesce UI head readers, deliver any preview
    /// note still owed to the receiver (a Close with a preview's note
    /// emitted must not strand it), then release the MIDI transport (the
    /// host cannot render once Close began; the engine object itself
    /// follows in the class's deinit, after which its snapshot teardown is
    /// also gated).
    func teardown() {
        headGate.quiesce()
        deliverFinalPreviewCleanup()
        engine.deallocateRenderResources()
        initialized = false
        if let midiOutput {
            ChimeraMIDIOutputDestroy(midiOutput)
            self.midiOutput = nil
        }
    }

    /// The teardown seam's final preview cleanup: when the engine still
    /// owes the receiver a preview note-off (its note-on was delivered and
    /// the owning preview ended, or the preview is being destroyed with
    /// the unit), the note-off + center bend pair is delivered through the
    /// host's installed event-list block (property 63) once, outside any
    /// render cycle.
    ///
    /// Safety: the AU lifecycle contract guarantees uninitialize/initialize/
    /// close never race the render thread (the same discipline
    /// `releaseResourcesInternal` relies on), so reading and clearing the
    /// render-thread-owned owed-note state here is sound, and the
    /// component-owned transport context has no concurrent user. The host
    /// receiver itself was installed for render use — this best-effort
    /// delivery is the only way a Close/Uninitialize can avoid stranding
    /// a recorded note, and it runs exactly once (the owed state clears).
    /// With no receiver installed nothing was ever delivered, so nothing
    /// can be owed.
    private func deliverFinalPreviewCleanup() {
        let context = midiOutput
        guard let context, eventListOutput != nil else {
            engine.finalizePreviewMIDIOutput(midiEmitter: nil)
            return
        }
        ChimeraMIDIOutputBegin(context, nil, 0, 0)
        let emitter: ChimeraMIDIOutputEmitter = { message, _ in
            ChimeraMIDIOutputAppend(context, message.status, message.controller,
                                    message.value, 0) == 0
        }
        engine.finalizePreviewMIDIOutput(midiEmitter: emitter)
        if let block = eventListOutput, let list = ChimeraMIDIOutputEventList(context) {
            _ = unsafeBitCast(block, to: EventListOutputBlock.self)(0, 0, list)
        }
    }

    // MARK: AudioUnitInitialize / Uninitialize / Reset

    /// kAudioUnitInitializeSelect: allocate the engine's realtime
    /// resources for the current sample rate and maximum block size.
    func initializeUnit() -> OSStatus {
        // A fresh allocation destroys any previous snapshot, so the UI
        // head readers are quiesced first, and a preview note owed to the
        // receiver from a previous allocation's output (a reallocation can
        // land while a preview's note is still emitted) is cleaned up
        // before the realtime state is destroyed.
        headGate.quiesce()
        deliverFinalPreviewCleanup()
        guard engine.allocateRenderResources(sampleRate: outputFormat.mSampleRate,
                                             maximumFrames: maximumFrames) else {
            return kAudioUnitErr_FailedInitialization
        }
        initialized = true
        headGate.permit()
        return noErr
    }

    /// kAudioUnitUninitializeSelect.
    func uninitializeUnit() -> OSStatus {
        headGate.quiesce()
        deliverFinalPreviewCleanup()
        engine.deallocateRenderResources()
        initialized = false
        return noErr
    }

    /// kAudioUnitResetSelect: global element 0 resets the voice (notes,
    /// preview, bends, pedals); parameters, selection, gain and the
    /// manual pitch survive per the engine's reset semantics.
    func resetUnit(scope: AudioUnitScope, element: AudioUnitElement) -> OSStatus {
        guard scope == kAudioUnitScope_Global else { return kAudioUnitErr_InvalidScope }
        guard element == 0 else { return kAudioUnitErr_InvalidElement }
        engine.enqueueReset()
        return noErr
    }

    // MARK: - properties

    /// kAudioUnitGetPropertyInfoSelect.
    func propertyInfo(id: AudioUnitPropertyID, scope: AudioUnitScope, element: AudioUnitElement,
                      outDataSize: UnsafeMutablePointer<UInt32>?,
                      outWritable: UnsafeMutablePointer<DarwinBoolean>?) -> OSStatus {
        let global = scope == kAudioUnitScope_Global && element == 0
        switch id {
        case kAudioUnitProperty_ClassInfo, kAudioUnitProperty_SampleRate,
             kAudioUnitProperty_ParameterList, kAudioUnitProperty_Latency,
             kAudioUnitProperty_TailTime, kAudioUnitProperty_SupportedNumChannels,
             kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitProperty_CocoaUI,
             kAudioUnitProperty_FactoryPresets, kAudioUnitProperty_PresentPreset,
             kAudioUnitProperty_MIDIOutputCallbackInfo,
             kAudioUnitProperty_MIDIOutputEventListCallback,
             kAudioUnitProperty_AudioUnitMIDIProtocol, kAudioUnitProperty_HostMIDIProtocol,
             kAudioUnitProperty_SupportsMPE:
            // SupportsMPE is answered explicitly (read-only, 0) so hosts
            // never treat this unit's MPE capability as ambiguous: Logic
            // Pro enables its MIDI Mono Mode UI for instrument AUs that
            // leave the property unanswered, and that menu displaced the
            // pronunciation parameter's value labels. 0 states the truth
            // — this monophonic unit does not support MPE; MIDI behavior
            // itself is unchanged.
            guard global else { return kAudioUnitErr_InvalidScope }
        case kAudioUnitProperty_StreamFormat, kAudioUnitProperty_ShouldAllocateBuffer:
            guard scope == kAudioUnitScope_Output, element == 0 else { return kAudioUnitErr_InvalidScope }
        case kAudioUnitProperty_ParameterInfo:
            // The element carries the parameter ID for this property.
            guard scope == kAudioUnitScope_Global else { return kAudioUnitErr_InvalidScope }
            guard MiniChimeraParameterCatalog.definition(id: element) != nil else {
                return kAudioUnitErr_InvalidParameter
            }
        case kAudioUnitProperty_ParameterValueStrings:
            guard scope == kAudioUnitScope_Global else { return kAudioUnitErr_InvalidScope }
            guard element == MiniChimeraParameterCatalog.pronunciationAddress else {
                return kAudioUnitErr_InvalidParameter
            }
        case kAudioUnitProperty_ElementCount:
            guard scope == kAudioUnitScope_Global || scope == kAudioUnitScope_Input
                    || scope == kAudioUnitScope_Output else { return kAudioUnitErr_InvalidScope }
        default:
            return kAudioUnitErr_InvalidProperty
        }

        switch id {
        case kAudioUnitProperty_ClassInfo, kAudioUnitProperty_MIDIOutputCallbackInfo:
            outDataSize?.pointee = UInt32(MemoryLayout<UnsafeRawPointer>.size)
            outWritable?.pointee = DarwinBoolean(id == kAudioUnitProperty_ClassInfo)
        case kAudioUnitProperty_SampleRate:
            outDataSize?.pointee = UInt32(MemoryLayout<Float64>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_ParameterList:
            outDataSize?.pointee = UInt32(MiniChimeraParameterCatalog.definitions.count
                                          * MemoryLayout<AudioUnitParameterID>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_ParameterInfo:
            outDataSize?.pointee = UInt32(MemoryLayout<AudioUnitParameterInfo>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_StreamFormat:
            outDataSize?.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_ElementCount:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_Latency, kAudioUnitProperty_TailTime:
            outDataSize?.pointee = UInt32(MemoryLayout<Float64>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_SupportedNumChannels:
            outDataSize?.pointee = UInt32(MemoryLayout<AUChannelInfo>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_MaximumFramesPerSlice:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_ParameterValueStrings:
            outDataSize?.pointee = UInt32(MemoryLayout<UnsafeRawPointer>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_CocoaUI:
            outDataSize?.pointee = UInt32(MemoryLayout<AudioUnitCocoaViewInfo>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_FactoryPresets:
            outDataSize?.pointee = UInt32(MemoryLayout<AUPreset>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_PresentPreset:
            outDataSize?.pointee = UInt32(MemoryLayout<AUPreset>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_MIDIOutputEventListCallback:
            outDataSize?.pointee = UInt32(MemoryLayout<UnsafeRawPointer>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_ShouldAllocateBuffer:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_AudioUnitMIDIProtocol:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(false)
        case kAudioUnitProperty_HostMIDIProtocol:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(true)
        case kAudioUnitProperty_SupportsMPE:
            outDataSize?.pointee = UInt32(MemoryLayout<UInt32>.size)
            outWritable?.pointee = DarwinBoolean(false)
        default:
            return kAudioUnitErr_InvalidProperty
        }
        return noErr
    }

    /// kAudioUnitGetPropertySelect: writes into `outData` and reports the
    /// written byte count through `*ioDataSize`.
    func getProperty(id: AudioUnitPropertyID, scope: AudioUnitScope, element: AudioUnitElement,
                    outData: UnsafeMutableRawPointer, ioDataSize: UnsafeMutablePointer<UInt32>) -> OSStatus {
        var size = Int(ioDataSize.pointee)
        func require(_ needed: Int) -> OSStatus? {
            guard size >= needed else { return kAudioUnitErr_InvalidPropertyValue }
            size = needed
            return nil
        }
        defer { ioDataSize.pointee = UInt32(size) }

        switch id {
        case kAudioUnitProperty_ClassInfo:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UnsafeRawPointer>.size) { return failure }
            // A fresh +1 dictionary; the host releases it.
            let dictionary = currentSavedState().dictionaryRepresentation()
            outData.storeBytes(of: Unmanaged.passRetained(dictionary).toOpaque(),
                               as: UnsafeMutableRawPointer.self)
        case kAudioUnitProperty_SampleRate:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<Float64>.size) { return failure }
            outData.assumingMemoryBound(to: Float64.self).pointee = outputFormat.mSampleRate
        case kAudioUnitProperty_ParameterList:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MiniChimeraParameterCatalog.definitions.count
                                     * MemoryLayout<AudioUnitParameterID>.size) { return failure }
            outData.assumingMemoryBound(to: AudioUnitParameterID.self)
                .update(from: MiniChimeraParameterCatalog.definitions.map(\.id),
                        count: MiniChimeraParameterCatalog.definitions.count)
        case kAudioUnitProperty_ParameterInfo:
            guard scope == kAudioUnitScope_Global,
                  let definition = MiniChimeraParameterCatalog.definition(id: element) else {
                return scope == kAudioUnitScope_Global ? kAudioUnitErr_InvalidParameter : kAudioUnitErr_InvalidScope
            }
            if let failure = require(MemoryLayout<AudioUnitParameterInfo>.size) { return failure }
            outData.assumingMemoryBound(to: AudioUnitParameterInfo.self).pointee = parameterInfo(definition)
        case kAudioUnitProperty_StreamFormat:
            guard scope == kAudioUnitScope_Output, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<AudioStreamBasicDescription>.size) { return failure }
            outData.assumingMemoryBound(to: AudioStreamBasicDescription.self).pointee = outputFormat
        case kAudioUnitProperty_ElementCount:
            let count: UInt32
            switch scope {
            case kAudioUnitScope_Global, kAudioUnitScope_Output: count = 1
            case kAudioUnitScope_Input: count = 0
            default: return kAudioUnitErr_InvalidScope
            }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            outData.assumingMemoryBound(to: UInt32.self).pointee = count
        case kAudioUnitProperty_Latency:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<Float64>.size) { return failure }
            // The direct 44100 path adds no latency; the resampled path
            // holds one engine sample of interpolation lookahead.
            outData.assumingMemoryBound(to: Float64.self).pointee =
                outputFormat.mSampleRate == ChimeraRenderEngine.engineSampleRate ? 0 : 1 / 44100
        case kAudioUnitProperty_TailTime:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<Float64>.size) { return failure }
            outData.assumingMemoryBound(to: Float64.self).pointee = Self.tailTimeSeconds
        case kAudioUnitProperty_SupportedNumChannels:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<AUChannelInfo>.size) { return failure }
            outData.assumingMemoryBound(to: AUChannelInfo.self).pointee = Self.channelInfo
        case kAudioUnitProperty_MaximumFramesPerSlice:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            outData.assumingMemoryBound(to: UInt32.self).pointee = maximumFrames
        case kAudioUnitProperty_ParameterValueStrings:
            guard scope == kAudioUnitScope_Global,
                  element == MiniChimeraParameterCatalog.pronunciationAddress,
                  let labels = MiniChimeraParameterCatalog.pronunciation.valueStrings else {
                return kAudioUnitErr_InvalidParameter
            }
            if let failure = require(MemoryLayout<UnsafeRawPointer>.size) { return failure }
            // A fresh +1 array; the host releases it with its elements.
            let array = labels as NSArray
            outData.storeBytes(of: Unmanaged.passRetained(array as CFArray).toOpaque(),
                               as: UnsafeMutableRawPointer.self)
        case kAudioUnitProperty_CocoaUI:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<AudioUnitCocoaViewInfo>.size) { return failure }
            let bundleURL = Bundle(for: MiniChimeraViewFactory.self).bundleURL
            let info = AudioUnitCocoaViewInfo(
                mCocoaAUViewBundleLocation: Unmanaged.passRetained(bundleURL as CFURL),
                mCocoaAUViewClass: Unmanaged.passRetained(Self.viewFactoryClassName as CFString))
            outData.assumingMemoryBound(to: AudioUnitCocoaViewInfo.self).pointee = info
        case kAudioUnitProperty_FactoryPresets:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<AUPreset>.size) { return failure }
            outData.assumingMemoryBound(to: AUPreset.self).pointee = defaultPreset()
        case kAudioUnitProperty_PresentPreset:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<AUPreset>.size) { return failure }
            outData.assumingMemoryBound(to: AUPreset.self).pointee = presentPreset()
        case kAudioUnitProperty_MIDIOutputCallbackInfo:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UnsafeRawPointer>.size) { return failure }
            // A fresh +1 array; the host releases it with its elements.
            let array = [Self.midiOutputName] as NSArray
            outData.storeBytes(of: Unmanaged.passRetained(array as CFArray).toOpaque(),
                               as: UnsafeMutableRawPointer.self)
        case kAudioUnitProperty_MIDIOutputEventListCallback:
            return kAudioUnitErr_InvalidProperty // write-only
        case kAudioUnitProperty_ShouldAllocateBuffer:
            guard scope == kAudioUnitScope_Output, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            outData.assumingMemoryBound(to: UInt32.self).pointee = shouldAllocateBuffer ? 1 : 0
        case kAudioUnitProperty_AudioUnitMIDIProtocol:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            outData.assumingMemoryBound(to: UInt32.self).pointee = Self.midiProtocol1
        case kAudioUnitProperty_HostMIDIProtocol:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            outData.assumingMemoryBound(to: UInt32.self).pointee = hostMIDIProtocol
        case kAudioUnitProperty_SupportsMPE:
            guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
            if let failure = require(MemoryLayout<UInt32>.size) { return failure }
            // Read-only 0: this monophonic unit does not support MPE.
            // The explicit answer keeps hosts (Logic Pro) from enabling
            // MPE/MIDI Mono Mode UI on an unanswered property; nothing
            // about the MIDI input handling changes.
            outData.assumingMemoryBound(to: UInt32.self).pointee = 0
        default:
            return kAudioUnitErr_InvalidProperty
        }
        return noErr
    }

    /// kAudioUnitSetPropertySelect.
    func setProperty(id: AudioUnitPropertyID, scope: AudioUnitScope, element: AudioUnitElement,
                     inData: UnsafeRawPointer, dataSize: UInt32) -> OSStatus {
        let global = scope == kAudioUnitScope_Global && element == 0
        switch id {
        case kAudioUnitProperty_ClassInfo:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<UnsafeRawPointer>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            let dictionary = Unmanaged<NSDictionary>
                .fromOpaque(inData.assumingMemoryBound(to: UnsafeMutableRawPointer.self).pointee)
                .takeUnretainedValue()
            guard let state = MiniChimeraSavedState(dictionary: dictionary) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            let status = applySavedState(state)
            guard status == noErr else { return status }
            notifyParametersChanged()
            notifyPropertyChanged(kAudioUnitProperty_ClassInfo)
            return noErr

        case kAudioUnitProperty_SampleRate:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<Float64>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            guard !initialized else { return kAudioUnitErr_Initialized }
            let rate = inData.assumingMemoryBound(to: Float64.self).pointee
            guard rate.isFinite, rate > 0 else { return kAudioUnitErr_InvalidPropertyValue }
            outputFormat.mSampleRate = rate
            notifyPropertyChanged(kAudioUnitProperty_SampleRate)
            notifyPropertyChanged(kAudioUnitProperty_StreamFormat)
            return noErr

        case kAudioUnitProperty_StreamFormat:
            guard scope == kAudioUnitScope_Output, element == 0 else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<AudioStreamBasicDescription>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            guard !initialized else { return kAudioUnitErr_Initialized }
            let format = inData.assumingMemoryBound(to: AudioStreamBasicDescription.self).pointee
            guard isValidOutputStreamFormat(format) else { return kAudioUnitErr_FormatNotSupported }
            outputFormat = format
            notifyPropertyChanged(kAudioUnitProperty_StreamFormat)
            notifyPropertyChanged(kAudioUnitProperty_SampleRate)
            return noErr

        case kAudioUnitProperty_MaximumFramesPerSlice:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<UInt32>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            guard !initialized else { return kAudioUnitErr_Initialized }
            let frames = inData.assumingMemoryBound(to: UInt32.self).pointee
            guard frames > 0 else { return kAudioUnitErr_InvalidPropertyValue }
            maximumFrames = frames
            notifyPropertyChanged(kAudioUnitProperty_MaximumFramesPerSlice)
            return noErr

        case kAudioUnitProperty_PresentPreset:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<AUPreset>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            let preset = inData.assumingMemoryBound(to: AUPreset.self).pointee
            if preset.presetNumber == Self.presetNumberCustom {
                // The host writing back the no-current-preset marker:
                // there is nothing to restore (the patch is whatever it
                // is), no parameter restates and nothing is notified —
                // the next GET recomputes from the actual state.
                return noErr
            }
            guard preset.presetNumber == Self.presetNumberDefault else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            let status = applySavedState(MiniChimeraSavedState())
            guard status == noErr else { return status }
            notifyParametersChanged()
            notifyPropertyChanged(kAudioUnitProperty_PresentPreset)
            return noErr

        case kAudioUnitProperty_MIDIOutputEventListCallback:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<UnsafeRawPointer>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            // The macOS dispatch (AudioToolboxCore's APMIDIRouter) never
            // hands the plugin a block it may own: a host's direct 63 set
            // is Block_copy'd into the router's own record first, and the
            // plugin receives the router's wrapper, which the router keeps
            // alive and releases itself when a later set replaces it (the
            // same-thread sequencing keeps the borrowed pointer valid
            // until this handler runs). The block is therefore BORROWED:
            // stored, never consumed; a NULL clears.
            let raw = inData.assumingMemoryBound(to: UnsafeRawPointer?.self).pointee
            eventListOutput = raw.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
            return noErr

        case kAudioUnitProperty_HostMIDIProtocol:
            guard global else { return kAudioUnitErr_InvalidScope }
            guard !initialized else { return kAudioUnitErr_Initialized }
            guard dataSize >= UInt32(MemoryLayout<UInt32>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            let value = inData.assumingMemoryBound(to: UInt32.self).pointee
            // Every valid MIDIProtocolID is accepted: 1_0 or 2_0. The unit
            // keeps reporting (and emitting) MIDI 1.0 — the framework
            // converts its output to the host protocol
            // (AudioUnitProperties.h, HostMIDIProtocol). 0 (unspecified)
            // and unknown values are refused.
            guard value == Self.midiProtocol1 || value == Self.midiProtocol2 else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            hostMIDIProtocol = value
            return noErr

        case kAudioUnitProperty_ShouldAllocateBuffer:
            guard scope == kAudioUnitScope_Output, element == 0 else { return kAudioUnitErr_InvalidScope }
            guard dataSize >= UInt32(MemoryLayout<UInt32>.size) else {
                return kAudioUnitErr_InvalidPropertyValue
            }
            guard !initialized else { return kAudioUnitErr_Initialized }
            shouldAllocateBuffer = inData.assumingMemoryBound(to: UInt32.self).pointee != 0
            return noErr

        case kAudioUnitProperty_ParameterList, kAudioUnitProperty_ParameterInfo,
             kAudioUnitProperty_Latency, kAudioUnitProperty_TailTime,
             kAudioUnitProperty_SupportedNumChannels, kAudioUnitProperty_ElementCount,
             kAudioUnitProperty_ParameterValueStrings, kAudioUnitProperty_CocoaUI,
             kAudioUnitProperty_FactoryPresets, kAudioUnitProperty_MIDIOutputCallbackInfo,
             kAudioUnitProperty_AudioUnitMIDIProtocol, kAudioUnitProperty_SupportsMPE:
            // SupportsMPE is read-only metadata (the unit does not
            // support MPE) — a set is a plain not-writable refusal.
            return kAudioUnitErr_PropertyNotWritable

        default:
            return kAudioUnitErr_InvalidProperty
        }
    }


    // MARK: - parameters

    /// kAudioUnitGetParameterSelect: global scope element 0, reads the
    /// engine's optimistic mirror (valid before the first render, and
    /// seeded with defaults before the first allocation).
    func getParameter(id: AudioUnitParameterID, scope: AudioUnitScope, element: AudioUnitElement,
                      outValue: UnsafeMutablePointer<AudioUnitParameterValue>) -> OSStatus {
        guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
        switch id {
        case 0..<AudioUnitParameterID(MiniChimeraParameterCatalog.engineParameterCount):
            outValue.pointee = engine.mirroredSlot(UInt32(id))
        case MiniChimeraParameterCatalog.pronunciationAddress:
            outValue.pointee = AudioUnitParameterValue(engine.mirroredSelection().phonemeIndex)
        case MiniChimeraParameterCatalog.masterGainAddress:
            outValue.pointee = engine.mirroredSlot(ChimeraAudioMirrorSlot.gain)
        default:
            return kAudioUnitErr_InvalidParameter
        }
        return noErr
    }

    /// kAudioUnitSetParameterSelect: schedules the change through the
    /// engine's realtime ring, applying `inBufferOffsetInFrames` into the
    /// next render call. Unknown addresses are refused before any value
    /// validation (the removed dictionary address 0x8002 included —
    /// consistent with scheduleParameters); a non-finite value for a
    /// valid address is a value error. Finite out-of-range values clamp
    /// to the definition's range (the accepted target is what the mirror
    /// shows). The pronunciation address runs the canonical automation
    /// quantization (`Pronunciation.quantizedAutomationValue`: clamp
    /// `0...98`, round half away from zero — exact integers pass
    /// through, values immediately below or above an index select that
    /// index): the quantized index queues and is what GetParameter and
    /// the mirror show, so a host's automation value, the plugin UI and
    /// the sounding phoneme always agree; only a non-finite
    /// pronunciation value is refused.
    func setParameter(id: AudioUnitParameterID, scope: AudioUnitScope, element: AudioUnitElement,
                      value: AudioUnitParameterValue, bufferOffset: UInt32) -> OSStatus {
        guard scope == kAudioUnitScope_Global, element == 0 else { return kAudioUnitErr_InvalidScope }
        guard MiniChimeraParameterCatalog.definition(id: id) != nil else {
            return kAudioUnitErr_InvalidParameter
        }
        guard value.isFinite else { return kAudioUnitErr_InvalidParameterValue }
        // The pronunciation address quantizes to the nearest catalog row
        // (nil only for the non-finite values already refused above).
        var accepted = value
        if id == MiniChimeraParameterCatalog.pronunciationAddress {
            guard let quantized = Pronunciation.quantizedAutomationValue(value) else {
                return kAudioUnitErr_InvalidParameterValue
            }
            accepted = quantized
        }
        guard engine.scheduleParameterEvent(address: AUParameterAddress(id), value: accepted,
                                            offsetSampleFrame: bufferOffset) else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        return noErr
    }

    /// kAudioUnitScheduleParametersSelect: immediate events schedule at
    /// their buffer offset through the engine's immediate path (clamped,
    /// optimistically mirrored); ramped events schedule as real ramps
    /// beginning at `startBufferOffset` — the value interpolates linearly
    /// from `startValue` to `endValue` across `durationInFrames` frames
    /// (the master gain per output sample, engine parameters on the
    /// kernel's ramp-anchored grid, a pronunciation ramp stepped — its
    /// quantized end index selects exactly at its end and no
    /// intermediate row ever applies while it runs), continuing exactly
    /// across render blocks, with nothing
    /// mirrored before the ramp actually runs. A ramped event with a
    /// zero duration is an immediate set of `endValue` at
    /// `startBufferOffset`. The pronunciation address runs the canonical
    /// automation quantization on both paths
    /// (`Pronunciation.quantizedAutomationValue`: clamp `0...98`, round
    /// half away from zero — exact integers pass through, values
    /// immediately below or above an index select that index): the
    /// quantized immediate value or quantized ramp end is what queues
    /// and what GetParameter and the mirror show, so a host's automation
    /// value, the plugin UI and the sounding phoneme always agree; only
    /// a non-finite pronunciation value or ramp end is refused (a
    /// ramp's start value is never applied, so only its finiteness is
    /// required there).
    func scheduleParameters(events: UnsafePointer<AudioUnitParameterEvent>, count: UInt32) -> OSStatus {
        guard count > 0 else { return noErr }
        for index in 0..<Int(count) {
            let event = events[index]
            guard event.scope == kAudioUnitScope_Global, event.element == 0 else {
                return kAudioUnitErr_InvalidParameter
            }
            guard MiniChimeraParameterCatalog.definition(id: event.parameter) != nil else {
                return kAudioUnitErr_InvalidParameter
            }
            if event.eventType.rawValue == Self.parameterEventImmediate {
                let value = event.eventValues.immediate.value
                let offset = event.eventValues.immediate.bufferOffset
                guard value.isFinite else { return kAudioUnitErr_InvalidParameterValue }
                // The pronunciation address quantizes to the nearest
                // catalog row (nil only for the non-finite values
                // already refused above).
                var accepted = value
                if event.parameter == MiniChimeraParameterCatalog.pronunciationAddress {
                    guard let quantized = Pronunciation.quantizedAutomationValue(value) else {
                        return kAudioUnitErr_InvalidParameterValue
                    }
                    accepted = quantized
                }
                guard engine.scheduleParameterEvent(address: AUParameterAddress(event.parameter), value: accepted,
                                                    offsetSampleFrame: offset) else {
                    return kAudioUnitErr_CannotDoInCurrentContext
                }
            } else if event.eventType.rawValue == Self.parameterEventRamped {
                let ramp = event.eventValues.ramp
                guard ramp.startValue.isFinite, ramp.endValue.isFinite else {
                    return kAudioUnitErr_InvalidParameterValue
                }
                // The pronunciation end value quantizes to the nearest
                // catalog row before queueing (the ramp selects it at
                // its end); its start value is never applied, so only
                // its finiteness is required there.
                var acceptedEnd = ramp.endValue
                if event.parameter == MiniChimeraParameterCatalog.pronunciationAddress {
                    guard let quantized = Pronunciation.quantizedAutomationValue(ramp.endValue) else {
                        return kAudioUnitErr_InvalidParameterValue
                    }
                    acceptedEnd = quantized
                }
                guard engine.scheduleRampEvent(address: AUParameterAddress(event.parameter),
                                               startValue: ramp.startValue,
                                               endValue: acceptedEnd,
                                               durationInFrames: AUAudioFrameCount(max(0, Int(ramp.durationInFrames))),
                                               offsetSampleFrame: AUAudioFrameCount(max(0, Int(ramp.startBufferOffset)))) else {
                    return kAudioUnitErr_CannotDoInCurrentContext
                }
            } else {
                return kAudioUnitErr_InvalidParameter
            }
        }
        return noErr
    }

    // MARK: - MusicDevice

    /// Schedules one complete 3-byte channel message; the offset is frames
    /// into the next render call. The UMP event-list entry decodes its
    /// words into this — no legacy kMusicDeviceMIDIEventSelect exists any
    /// more. A full schedule ring refuses the event.
    func midiEvent(status: UInt32, data1: UInt32, data2: UInt32, offset: UInt32) -> OSStatus {
        guard status <= 255, data1 <= 255, data2 <= 255 else { return kAudio_ParamError }
        guard engine.scheduleMIDIEvent(status: UInt8(status), data1: UInt8(data1), data2: UInt8(data2),
                                       offsetSampleFrame: offset) else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        return noErr
    }

    /// kMusicDeviceSysExSelect: ignored; this AU speaks MIDI 1.0 channel
    /// voice messages only.
    func sysEx() -> OSStatus {
        noErr
    }

    /// kMusicDeviceMIDIEventListSelect: parses a MIDIProtocolID 1_0
    /// Universal MIDI Packet list. Every packet's timestamp is added to
    /// `offset` (each event schedules that many frames into the next
    /// render); each MIDI-1.0 channel-voice word (message type 0x2)
    /// decodes to status/data1/data2 and routes through the same
    /// scheduling as `midiEvent(status:data1:data2:offset:)` — including
    /// the exact bytes the legacy path would have delivered, so the
    /// system's legacy-bytes conversion reaches the engine identically.
    /// Any other message type is ignored; MIDI 2.0 is refused (the AU
    /// reports MIDI 1.0 through kAudioUnitProperty_AudioUnitMIDIProtocol
    /// and does not claim it). The walk is bounded (packet and word
    /// counts) and allocates nothing.
    func midiEventList(offset: UInt32, events: UnsafePointer<MIDIEventList>) -> OSStatus {
        let list = events.pointee
        guard list.protocol == MIDIProtocolID(rawValue: Int32(Self.midiProtocol1)) else {
            return kAudioUnitErr_InvalidPropertyValue // MIDI 2.0 is not claimed
        }
        // Sane counts only: the variable-length list is untrusted host
        // data, and the walk below follows packet-to-packet offsets.
        guard list.numPackets <= 1024 else { return kAudioUnitErr_InvalidParameterValue }
        let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \MIDIEventList.packet) ?? 8
        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \MIDIEventPacket.words) ?? 12
        // The MIDIEventPacketNext rule leaves non-first packets 4-byte
        // aligned only, so every field is read through aligned raw words —
        // never a struct load of the UInt64 timeStamp.
        var cursor = UnsafeMutableRawPointer(mutating: events).advanced(by: packetOffset)
        for _ in 0..<Int(list.numPackets) {
            let wordCount = cursor.load(fromByteOffset: 8, as: UInt32.self)
            // The UMP struct's own bound (words[64]): a larger claim would
            // walk past the host's allocation.
            guard wordCount <= 64 else { return kAudioUnitErr_InvalidParameterValue }
            // Each packet's timestamp is added to the supplied base offset.
            let low = cursor.load(as: UInt32.self)
            let high = cursor.load(fromByteOffset: 4, as: UInt32.self)
            let packetTimeStamp = UInt64(low) | UInt64(high) << 32
            let eventOffset = UInt32(clamping: max(0, Int64(offset) &+ Int64(clamping: packetTimeStamp)))
            if wordCount > 0 {
                for wordIndex in 0..<Int(wordCount) {
                    let word = cursor.load(fromByteOffset: wordsOffset + wordIndex * 4, as: UInt32.self)
                    // MIDI 1.0 Channel Voice: message type 0x2 in the high
                    // nibble; everything else is ignored, never claimed.
                    if word >> 28 == 2 {
                        let status = midiEvent(status: (word >> 16) & 0xff,
                                               data1: (word >> 8) & 0x7f,
                                               data2: word & 0x7f,
                                               offset: eventOffset)
                        guard status == noErr else { return status }
                    }
                }
            }
            // MIDIEventPacketNext rule: the next packet follows the last word.
            cursor = cursor.advanced(by: wordsOffset + Int(wordCount) * 4)
        }
        return noErr
    }

    // MARK: - render

    /// kAudioUnitRenderSelect: output bus 0 only. The whole MIDI output
    /// transaction (Begin, the engine's emission, Flush — one host
    /// callback) wraps the engine render; pre/post render-notify
    /// callbacks are honored around it.
    func render(ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>?,
                timeStamp: UnsafePointer<AudioTimeStamp>?, bus: AudioUnitElement,
                frames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard bus == 0 else { return kAudioUnitErr_InvalidElement }
        guard frames > 0 else { return noErr }
        guard let timeStamp, let ioData else { return kAudio_ParamError }

        // With ShouldAllocateBuffer false the host owns every buffer, so a
        // null plane anywhere is an error rather than a request for ours.
        if !shouldAllocateBuffer {
            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            for index in 0..<buffers.count where buffers[index].mData == nil {
                return kAudioUnitErr_InvalidPropertyValue
            }
            guard buffers.count > 0 else { return kAudioUnitErr_InvalidPropertyValue }
        }

        var status = noErr
        var localFlags = AudioUnitRenderActionFlags()
        withUnsafeMutablePointer(to: &localFlags) { local in
            let flags = ioActionFlags ?? local
            invokeRenderNotifiers(flags, adding: AudioUnitRenderActionFlags.unitRenderAction_PreRender,
                                  timeStamp: timeStamp, bus: bus, frames: frames, ioData: ioData)
            status = renderOnce(timeStamp: timeStamp, frames: frames, ioData: ioData)
            var post = AudioUnitRenderActionFlags.unitRenderAction_PostRender
            if status != noErr {
                post.insert(.unitRenderAction_PostRenderError)
            }
            invokeRenderNotifiers(flags, adding: post,
                                  timeStamp: timeStamp, bus: bus, frames: frames, ioData: ioData)
        }
        return status
    }

    /// One engine render with the MIDI output transaction around it.
    private func renderOnce(timeStamp: UnsafePointer<AudioTimeStamp>, frames: UInt32,
                            ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let context = midiOutput
        let baseTime = AUEventSampleTime(timeStamp.pointee.mSampleTime)
        if let context {
            ChimeraMIDIOutputBegin(context, timeStamp, 0, 0)
        }
        // The emitter exists only when the transport context AND the
        // host's event-list output receiver — the property-63 block — are
        // present: a render with no receiver must never buffer messages
        // that this cycle will not deliver, and the kernel must never be
        // told a message was accepted when no receiver can carry it (a
        // claimed preview note-on with no delivery would leave the
        // establishment stale once a host installs its callback). With the
        // emitter nil the kernel keeps the establishment pending instead,
        // and a receiver installed later settles it at the next cycle
        // start.
        let emitter: ChimeraMIDIOutputEmitter?
        if let context, eventListOutput != nil {
            // Captures the context pointer and the block's base time only
            // — no self, no allocation. Each message's sample offset is
            // its emitting time relative to the block's first sample (the
            // packets carry that offset; the host adds its own timeline).
            emitter = { message, time in
                let offset = time > baseTime ? UInt64(time - baseTime) : 0
                return ChimeraMIDIOutputAppend(context, message.status, message.controller,
                                               message.value, offset) == 0
            }
        } else {
            emitter = nil
        }
        var status = engine.render(frameCount: AUAudioFrameCount(frames),
                                    timestampSampleTime: baseTime,
                                    output: ioData,
                                    scheduledEvents: nil,
                                    scheduledEventCount: 0,
                                    midiEmitter: emitter)
        // The one MIDI-output transaction: the host's installed receiver —
        // the event-list block (property 63) — receives everything
        // appended, at the render call's sample time with output number 0;
        // its status propagates. With no receiver installed, nothing is
        // delivered — the engine's state changes (a queued selection,
        // parameters) still applied above.
        if let context {
            if let block = eventListOutput,
               let list = ChimeraMIDIOutputEventList(context) {
                status = unsafeBitCast(block, to: EventListOutputBlock.self)(
                    baseTime, 0, list)
            }
        }
        return status
    }

    // MARK: - property listeners (control threads)

    /// kAudioUnitAddPropertyListenerSelect.
    func addPropertyListener(id: AudioUnitPropertyID,
                             proc: AudioUnitPropertyListenerProc?,
                             userData: UnsafeMutableRawPointer?) -> OSStatus {
        guard let proc else { return kAudio_ParamError }
        // An identical registration replaces the previous one.
        for index in 0..<propertyListenerCount
        where propertyListeners[index].id == id && sameFunction(propertyListeners[index].proc, proc) {
            propertyListeners[index].userData = userData
            return noErr
        }
        guard propertyListenerCount < propertyListeners.count else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        propertyListeners[propertyListenerCount] = PropertyListenerEntry(id: id, proc: proc, userData: userData)
        propertyListenerCount += 1
        return noErr
    }

    /// kAudioUnitRemovePropertyListenerSelect.
    func removePropertyListener(id: AudioUnitPropertyID,
                                proc: AudioUnitPropertyListenerProc?) -> OSStatus {
        removePropertyListener(id: id, proc: proc, userData: nil, matchUserData: false)
    }

    /// kAudioUnitRemovePropertyListenerWithUserDataSelect.
    func removePropertyListener(id: AudioUnitPropertyID,
                                proc: AudioUnitPropertyListenerProc?,
                                userData: UnsafeMutableRawPointer?) -> OSStatus {
        removePropertyListener(id: id, proc: proc, userData: userData, matchUserData: true)
    }

    private func removePropertyListener(id: AudioUnitPropertyID,
                                        proc: AudioUnitPropertyListenerProc?,
                                        userData: UnsafeMutableRawPointer?,
                                        matchUserData: Bool) -> OSStatus {
        guard let proc else { return kAudio_ParamError }
        for index in 0..<propertyListenerCount {
            let entry = propertyListeners[index]
            let matches = entry.id == id && sameFunction(entry.proc, proc)
                && (!matchUserData || entry.userData == userData)
            if matches {
                for shift in index..<(propertyListenerCount - 1) {
                    propertyListeners[shift] = propertyListeners[shift + 1]
                }
                propertyListenerCount -= 1
                propertyListeners[propertyListenerCount] = PropertyListenerEntry()
                return noErr
            }
        }
        return kAudioUnitErr_InvalidParameter
    }

    /// Calls every listener registered for `id`, on the caller's (control)
    /// thread.
    private func notifyPropertyChanged(_ id: AudioUnitPropertyID,
                                       scope: AudioUnitScope = kAudioUnitScope_Global,
                                       element: AudioUnitElement = 0) {
        for index in 0..<propertyListenerCount where propertyListeners[index].id == id {
            let entry = propertyListeners[index]
            let proc = unsafeBitCast(entry.proc, to: Optional<NullableRefconPropertyListener>.self)
            proc?(entry.userData, hostInstance, id, scope, element)
        }
    }

    /// Notifies registered AUParameterListeners that any parameter of
    /// this unit may have changed (the AnyParameter broadcast). Used only
    /// by the saved-state / preset-restoration paths, which restate every
    /// parameter at once; the UI change paths below emit exact
    /// parameter-specific events instead.
    private func notifyParametersChanged() {
        var parameter = AudioUnitParameter(mAudioUnit: hostInstance,
                                           mParameterID: kAUParameterListener_AnyParameter,
                                           mScope: kAudioUnitScope_Global,
                                           mElement: 0)
        AUParameterListenerNotify(nil, nil, &parameter)
    }

    /// Delivers one parameter automation event to the host's registered
    /// AUEvent listeners: an exact `AudioUnitParameter` — never the
    /// AnyParameter broadcast — through AUEventListenerNotify, with the
    /// event type carrying the semantics (value change or a begin/end
    /// gesture edge). The host's Touch/Latch automation binds on exactly
    /// these events; the value a listener receives is the dispatcher's
    /// own GetParameter read of the optimistic mirror, which the caller
    /// has already updated before notifying. Main-thread UI paths only:
    /// host-originated automation (SetParameter, ScheduleParameters)
    /// never notifies, so host automation can never echo back into
    /// itself.
    private func notifyParameterEvent(type: AudioUnitEventType, id: AudioUnitParameterID) {
        var event = AudioUnitEvent()
        event.mEventType = type
        event.mArgument.mParameter = AudioUnitParameter(mAudioUnit: hostInstance,
                                                        mParameterID: id,
                                                        mScope: kAudioUnitScope_Global,
                                                        mElement: 0)
        AUEventListenerNotify(nil, nil, &event)
    }

    // MARK: - render notify (registration on control threads, calls on render)

    /// kAudioUnitAddRenderNotifySelect.
    func addRenderNotify(proc: AURenderCallback?, userData: UnsafeMutableRawPointer?) -> OSStatus {
        guard let proc else { return kAudio_ParamError }
        for index in 0..<renderNotifierCount
        where sameFunction(renderNotifiers[index].proc, proc) && renderNotifiers[index].userData == userData {
            return noErr
        }
        guard renderNotifierCount < renderNotifiers.count else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        renderNotifiers[renderNotifierCount] = RenderNotifyEntry(proc: proc, userData: userData)
        renderNotifierCount += 1
        return noErr
    }

    /// kAudioUnitRemoveRenderNotifySelect.
    func removeRenderNotify(proc: AURenderCallback?, userData: UnsafeMutableRawPointer?) -> OSStatus {
        guard let proc else { return kAudio_ParamError }
        for index in 0..<renderNotifierCount
        where sameFunction(renderNotifiers[index].proc, proc) && renderNotifiers[index].userData == userData {
            for shift in index..<(renderNotifierCount - 1) {
                renderNotifiers[shift] = renderNotifiers[shift + 1]
            }
            renderNotifierCount -= 1
            renderNotifiers[renderNotifierCount] = RenderNotifyEntry()
            return noErr
        }
        return kAudioUnitErr_InvalidParameter
    }

    /// The render-thread side: calls every registered notifier once per
    /// phase with the phase bit set in the action flags.
    private func invokeRenderNotifiers(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                       adding phase: AudioUnitRenderActionFlags,
                                       timeStamp: UnsafePointer<AudioTimeStamp>, bus: AudioUnitElement,
                                       frames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>) {
        guard renderNotifierCount > 0 else { return }
        flags.pointee.insert(phase)
        for index in 0..<renderNotifierCount {
            let entry = renderNotifiers[index]
            let proc = unsafeBitCast(entry.proc, to: Optional<NullableRefconRenderCallback>.self)
            _ = proc?(entry.userData, flags, timeStamp, bus, frames, ioData)
        }
        flags.pointee.remove(phase)
    }

    // MARK: - the MiniChimeraViewModel surface (main thread)

    /// Builds one `AudioUnitParameterInfo` for a definition: the name as
    /// a +1 CFString (with the release flag) plus a +1 custom-unit name
    /// where the definition carries one. The host releases both.
    private func parameterInfo(_ definition: MiniChimeraParameterCatalog.Definition) -> AudioUnitParameterInfo {
        var info = AudioUnitParameterInfo()
        let name = definition.name
        let nameCapacity = MemoryLayout.size(ofValue: info.name)
        name.withCString { cString in
            // The fixed legacy name field (hosts read cfNameString).
            withUnsafeMutableBytes(of: &info.name) { raw in
                let bytes = min(strlen(cString), nameCapacity - 1)
                memcpy(raw.baseAddress!, cString, bytes)
                memset(raw.baseAddress! + bytes, 0, nameCapacity - bytes)
            }
        }
        var flags = AudioUnitParameterOptions.flag_IsReadable
        flags.insert(.flag_IsWritable)
        flags.insert(.flag_HasCFNameString)
        flags.insert(.flag_CFNameRelease)
        // The ramp flag is for continuous parameters only: the
        // pronunciation parameter is a discrete 99-entry indexed menu,
        // and a CanRamp advertisement invites hosts to interpolate
        // through (or deliver fractional values for) a selection that
        // has no intermediate rows. The 29 engine parameters and the
        // master gain keep it.
        if definition.unit != .indexed {
            flags.insert(.flag_CanRamp)
        }
        if definition.unit == .customUnit, let unitName = definition.unitName {
            info.unitName = Unmanaged.passRetained(unitName as CFString)
        }
        if definition.valueStrings != nil {
            flags.insert(.flag_ValuesHaveStrings)
        }
        info.cfNameString = Unmanaged.passRetained(name as CFString)
        info.unit = definition.unit
        info.minValue = definition.minValue
        info.maxValue = definition.maxValue
        info.defaultValue = definition.defaultValue
        info.flags = flags
        return info
    }

    /// One fresh +1 "Default" preset for the factory-preset get and the
    /// present-preset's exact-default case; the host releases the name.
    private func defaultPreset() -> AUPreset {
        AUPreset(presetNumber: Self.presetNumberDefault,
                 presetName: Unmanaged.passRetained(Self.presetNameDefault as CFString))
    }

    /// The truthful present preset, computed from the actual state (the
    /// engine's optimistic mirror): "Default"/0 only while the whole
    /// patch — every parameter value and the pronunciation — exactly
    /// equals the `MiniChimeraSavedState` factory defaults; any deviation
    /// (a host SetParameter, UI edit, incoming NRPN, a restored non-
    /// default state) reports the no-current-preset marker (-1,
    /// "Custom"). A full-state restore needs no special bookkeeping: the
    /// mirror holds the restored values, so the comparison answers for
    /// it. One fresh +1 name either way; the host releases it.
    private func presentPreset() -> AUPreset {
        if currentSavedState() == MiniChimeraSavedState() {
            return defaultPreset()
        }
        return AUPreset(presetNumber: Self.presetNumberCustom,
                        presetName: Unmanaged.passRetained(Self.presetNameCustom as CFString))
    }

    /// The current full state as seen by the engine's optimistic mirror.
    private func currentSavedState() -> MiniChimeraSavedState {
        var values: [UInt32: Float] = [:]
        values.reserveCapacity(MiniChimeraParameterCatalog.definitions.count - 1)
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress {
            let slot: UInt32 = definition.id == MiniChimeraParameterCatalog.masterGainAddress
                ? ChimeraAudioMirrorSlot.gain
                : definition.id
            values[definition.id] = engine.mirroredSlot(slot)
        }
        let pronunciation = Pronunciation(
            rawValue: UInt8(truncatingIfNeeded: engine.mirroredSelection().phonemeIndex)) ?? .aa
        return MiniChimeraSavedState(values: values, pronunciation: pronunciation)
    }

    /// Applies a validated state through the optimistic schedule path:
    /// every value and the pronunciation enqueue at block offset 0
    /// without any MIDI output; the mirror shows the accepted targets
    /// immediately.
    private func applySavedState(_ state: MiniChimeraSavedState) -> OSStatus {
        for (address, value) in state.values {
            guard engine.scheduleParameterEvent(address: AUParameterAddress(address), value: value, offsetSampleFrame: 0) else {
                return kAudioUnitErr_CannotDoInCurrentContext
            }
        }
        guard engine.scheduleParameterEvent(address: AUParameterAddress(MiniChimeraParameterCatalog.pronunciationAddress),
                                           value: AudioUnitParameterValue(state.pronunciation.rawValue),
                                           offsetSampleFrame: 0) else {
            return kAudioUnitErr_CannotDoInCurrentContext
        }
        return noErr
    }

    /// The canonical stereo Float32 noninterleaved output format.
    private static func defaultStreamFormat(sampleRate: Float64) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: sampleRate,
                                    mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked
                                        | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1,
                                    mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                    mBitsPerChannel: 32, mReserved: 0)
    }

    /// StreamFormat validation: two noninterleaved Float32 channels at
    /// any positive finite rate.
    private func isValidOutputStreamFormat(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && format.mChannelsPerFrame == 2
            && format.mBitsPerChannel == 32
            && format.mBytesPerFrame == 4
            && format.mBytesPerPacket == 4
            && format.mFramesPerPacket == 1
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            && format.mSampleRate.isFinite
            && format.mSampleRate >= 8_000 && format.mSampleRate <= 192_000
    }
}

// MARK: - MiniChimeraViewModel (the Cocoa view's model, main thread)

extension MiniChimeraComponent: MiniChimeraViewModel {
    /// The engine parameter mirror; out-of-range indices read as 0.
    @MainActor
    public func uiGetParameter(_ parameter: Int32) -> Float {
        guard parameter >= 0, parameter < Int32(MiniChimeraParameterCatalog.engineParameterCount) else {
            return 0
        }
        return engine.mirroredSlot(UInt32(parameter))
    }

    /// A UI parameter change: queued through the engine's command queue
    /// (validated, clamped, mirrored optimistically on enqueue) and
    /// announced to the host as one exact parameter value-change event
    /// (kAudioUnitEvent_ParameterValueChange via AUEventListenerNotify);
    /// the delivered value is the accepted (clamped) mirror value.
    @MainActor
    public func uiSetParameter(_ parameter: Int32, _ value: Float) {
        guard parameter >= 0, parameter < Int32(MiniChimeraParameterCatalog.engineParameterCount) else {
            return
        }
        if engine.enqueueParameter(ChimeraParameter(rawValue: UInt32(parameter)), value: value) {
            notifyParameterEvent(type: Self.eventParameterValueChange,
                                 id: AudioUnitParameterID(parameter))
        }
    }

    /// An automation gesture edge on one engine parameter, as observed by
    /// the shared UI: `phase` `.begin`/`.end` emits the host's
    /// begin/end parameter-change gesture event (via AUEventListenerNotify)
    /// for exactly `parameter` (engine IDs 0...28; other indices are
    /// ignored). The pronunciation parameter gestures one-shot around its
    /// own value event in uiSelectPhoneme instead. A gesture writes no
    /// state and no mirror — the value itself always travels through
    /// uiSetParameter/uiSetBodyMix alone.
    @MainActor
    public func uiParameterGesture(_ parameter: Int32, _ phase: MiniChimeraParameterGesturePhase) {
        guard parameter >= 0, parameter < Int32(MiniChimeraParameterCatalog.engineParameterCount) else {
            return
        }
        notifyParameterEvent(type: phase == .begin ? Self.eventBeginParameterChangeGesture
                                                   : Self.eventEndParameterChangeGesture,
                             id: AudioUnitParameterID(parameter))
    }

    /// Both blend controls atomically. Value events go only to the sides
    /// whose accepted (engine-clamped) value actually changed: the mirror
    /// before and after the enqueue tells exactly which sides moved.
    @MainActor
    public func uiSetBodyMix(_ gender: Float, _ age: Float) {
        let genderSlot = UInt32(CHIMERA_PARAM_GENDER.rawValue)
        let ageSlot = UInt32(CHIMERA_PARAM_AGE.rawValue)
        let previousGender = engine.mirroredSlot(genderSlot)
        let previousAge = engine.mirroredSlot(ageSlot)
        guard engine.enqueueBodyMix(gender: gender, age: age) else { return }
        if engine.mirroredSlot(genderSlot) != previousGender {
            notifyParameterEvent(type: Self.eventParameterValueChange, id: AudioUnitParameterID(genderSlot))
        }
        if engine.mirroredSlot(ageSlot) != previousAge {
            notifyParameterEvent(type: Self.eventParameterValueChange, id: AudioUnitParameterID(ageSlot))
        }
    }

    /// The manual preview pitch mirror.
    @MainActor
    public func uiGetPitch() -> Float {
        engine.mirroredSlot(ChimeraAudioMirrorSlot.pitch)
    }

    /// The manual preview pitch (previews only; notes own the pitch).
    @MainActor
    public func uiSetPitch(_ hz: Float) {
        _ = engine.enqueueManualPitch(hz: hz)
    }

    /// The selected phoneme's raw catalog index.
    @MainActor
    public func uiGetPhoneme() -> Int32 {
        Int32(engine.mirroredSelection().phonemeIndex)
    }

    /// A UI selection: the shared UI delivers the phoneme's canonical IPA
    /// (NUL-terminated UTF-8 from the C host callback), resolved against
    /// the catalog. The selection is mirrored immediately and emitted as
    /// the six-message pronunciation NRPN at the next render's block
    /// timestamp (channel 0). Incoming NRPN and host parameter changes
    /// never emit. The selection is one editing gesture, so the host
    /// automation sees it as a one-shot begin / value / end triple for
    /// the pronunciation parameter — the exact value event the host's
    /// Touch/Latch automation records, never an AnyParameter broadcast.
    @MainActor
    public func uiSelectPhoneme(_ symbol: String) {
        guard let phoneme = Pronunciation(ipa: symbol) else { return }
        if engine.enqueueSelectedPhoneme(phoneme, emitMIDI: true, channel: 0) {
            let id = MiniChimeraParameterCatalog.pronunciationAddress
            notifyParameterEvent(type: Self.eventBeginParameterChangeGesture, id: id)
            notifyParameterEvent(type: Self.eventParameterValueChange, id: id)
            notifyParameterEvent(type: Self.eventEndParameterChangeGesture, id: id)
        }
    }

    /// Hold-to-sound: 0 when the preview command was accepted. The
    /// symbol is the phoneme's canonical IPA, as delivered by the shared
    /// UI.
    @MainActor
    public func uiStartPreview(_ symbol: String, _ hz: Float) -> Int32 {
        guard let phoneme = Pronunciation(ipa: symbol),
              engine.enqueuePreviewStart(phoneme, hz: hz) else { return -1 }
        return 0
    }

    /// Preview release.
    @MainActor
    public func uiStopPreview() {
        _ = engine.enqueuePreviewStop()
    }

    /// The mirror's started bit.
    @MainActor
    public func uiIsStarted() -> Bool {
        engine.mirroredSelection().isStarted
    }

    /// The bounded-rate head copy, gated against resource teardown:
    /// -1 while resources are not allocated or a teardown quiesced the
    /// readers, 0 on a consistent copy, -1 on a failed one.
    @MainActor
    public func uiBuildHead(_ out: UnsafeMutablePointer<ChimeraHead>) -> Int32 {
        guard headGate.beginRead() else { return -1 }
        defer { headGate.endRead() }
        return engine.copyHead(into: out) ? 0 : -1
    }
}

// MARK: - the head gate

/// Serializes main-thread head reads against lifecycle teardown. `permit`
/// and `quiesce` run on lifecycle threads; `beginRead`/`endRead` run on
/// the main thread inside `uiBuildHead`. The NSLock never touches the
/// render thread. A quiesce on the main thread cannot deadlock: a read
/// on the same thread has already returned.
private final class HeadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var permitted = false
    private var readers = 0

    /// Main thread: true when a head read may proceed (paired with
    /// `endRead`).
    func beginRead() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard permitted else { return false }
        readers += 1
        return true
    }

    /// Main thread.
    func endRead() {
        lock.lock()
        readers -= 1
        lock.unlock()
    }

    /// Lifecycle thread: block new readers and wait for in-flight ones.
    func quiesce() {
        lock.lock()
        permitted = false
        lock.unlock()
        while true {
            lock.lock()
            let active = readers
            lock.unlock()
            if active == 0 { return }
            Thread.sleep(forTimeInterval: 0.0005)
        }
    }

    /// Lifecycle thread: open for reads again.
    func permit() {
        lock.lock()
        permitted = true
        lock.unlock()
    }
}
