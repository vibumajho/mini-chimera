// SPDX-License-Identifier: MIT
//
// ChimeraComponent.h — public ABI contract of the Chimera AUv2 (AudioComponent) shim.
//
// Two sides meet here:
//   * ChimeraComponent.c — the C factory/dispatch shim a host loads through the
//     Info.plist factory symbol `MiniChimeraComponentFactory`; pure plumbing.
//   * The Swift implementation, which exports the mc_* callbacks below via
//     @_cdecl and owns all audio semantics.
//
// ABI / lifetime summary (details at each declaration):
//   * The factory returns a calloc'd instance whose first member is the
//     AudioComponentPlugInInterface vtable and whose second member is
//     `void *impl`, the Swift object pointer. The Component Manager passes the
//     vtable pointer as method `self`, so the first-member layout is
//     load-bearing; ChimeraComponent.c pins it with a static assert.
//   * Open  -> mc_construct(self, instance): Swift builds its object and
//     returns it *retained* (+1); the shim stores the raw pointer in `impl`.
//   * Close -> mc_destruct(impl) consumes that retain; the shim then frees the
//     instance struct. Between Open and Close every selector wrapper forwards
//     (impl, ...); a NULL impl yields kAudio_ParamError.
//   * Every mc_* callback takes the impl pointer, never the vtable self —
//     except mc_construct, which takes the vtable self because no impl exists
//     yet.
//   * ChimeraComponentGetImplementation maps a live AudioComponentInstance
//     back to its Swift object (AUCocoaUIBase view factories); the shim keeps
//     a mutex-guarded registry of open instances.
//   * ChimeraMIDIOutput* is a preallocated MIDI output event-list context
//     (six one-word UMP packets per cycle) for the host block installed
//     through kAudioUnitProperty_MIDIOutputEventListCallback; Create/Destroy
//     run outside the render thread, Begin/Append on the render thread,
//     lock-free.
//
// All prototypes mirror the dispatch proc typedefs of the installed macOS SDK
// (AudioComponent.h / AUComponent.h / MusicDevice.h) exactly. Nothing here is
// copied from third-party or AudioUnitSDK sources.

#ifndef MINICHIMERA_CHIMERA_COMPONENT_H
#define MINICHIMERA_CHIMERA_COMPONENT_H

#include <AudioToolbox/AudioComponent.h>
#include <AudioToolbox/AUComponent.h>
#include <AudioToolbox/MusicDevice.h>
#include <AudioToolbox/AudioUnitProperties.h> // AUMIDIOutputCallbackStruct

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

//===----------------------------------------------------------------------===//
// Swift callbacks — implement each with @_cdecl in Swift.
//===----------------------------------------------------------------------===//

/// Constructs the Swift implementation object for a new plugin instance.
///
/// `self` is the shim's instance struct (AudioComponentPlugInInterface first
/// member; opaque to Swift — do not dereference). Returns the object
/// *retained* (+1); a NULL return fails Open with kAudio_ParamError. The shim
/// keeps the raw pointer and hands it back as the first argument of every
/// other mc_* call until Close.
void * _Nullable mc_construct(void *self, AudioComponentInstance instance);

/// Consumes the retain returned by mc_construct. Runs during Close, before
/// the shim frees the instance struct; after this call the impl pointer is
/// invalid.
void mc_destruct(void *impl);

/// kAudioUnitInitializeSelect (0x0001).
OSStatus mc_initialize(void *impl);
/// kAudioUnitUninitializeSelect (0x0002).
OSStatus mc_uninitialize(void *impl);

/// kAudioUnitGetPropertyInfoSelect (0x0003) — AudioUnitGetPropertyInfoProc.
OSStatus mc_getPropertyInfo(void *impl, AudioUnitPropertyID prop,
                            AudioUnitScope scope, AudioUnitElement elem,
                            UInt32 * _Nullable outDataSize,
                            Boolean * _Nullable outWritable);
/// kAudioUnitGetPropertySelect (0x0004) — AudioUnitGetPropertyProc.
OSStatus mc_getProperty(void *impl, AudioUnitPropertyID inID,
                        AudioUnitScope inScope, AudioUnitElement inElement,
                        void *outData, UInt32 *ioDataSize);
/// kAudioUnitSetPropertySelect (0x0005) — AudioUnitSetPropertyProc.
OSStatus mc_setProperty(void *impl, AudioUnitPropertyID inID,
                        AudioUnitScope inScope, AudioUnitElement inElement,
                        const void *inData, UInt32 inDataSize);

/// kAudioUnitGetParameterSelect (0x0006) — AudioUnitGetParameterProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
OSStatus mc_getParameter(void *impl, AudioUnitParameterID inID,
                         AudioUnitScope inScope, AudioUnitElement inElement,
                         AudioUnitParameterValue *outValue) CA_REALTIME_API;
/// kAudioUnitSetParameterSelect (0x0007) — AudioUnitSetParameterProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
OSStatus mc_setParameter(void *impl, AudioUnitParameterID inID,
                         AudioUnitScope inScope, AudioUnitElement inElement,
                         AudioUnitParameterValue inValue,
                         UInt32 inBufferOffsetInFrames) CA_REALTIME_API;

/// kAudioUnitResetSelect (0x0009) — AudioUnitResetProc.
OSStatus mc_reset(void *impl, AudioUnitScope inScope, AudioUnitElement inElement);

/// kAudioUnitAddPropertyListenerSelect (0x000A) — AudioUnitAddPropertyListenerProc.
OSStatus mc_addPropertyListener(void *impl, AudioUnitPropertyID prop,
                                AudioUnitPropertyListenerProc proc,
                                void *userData);
/// kAudioUnitRemovePropertyListenerSelect (0x000B) — AudioUnitRemovePropertyListenerProc.
OSStatus mc_removePropertyListener(void *impl, AudioUnitPropertyID prop,
                                   AudioUnitPropertyListenerProc proc);
/// kAudioUnitRemovePropertyListenerWithUserDataSelect (0x0012)
/// — AudioUnitRemovePropertyListenerWithUserDataProc.
OSStatus mc_removePropertyListenerWithUserData(void *impl,
                                               AudioUnitPropertyID prop,
                                               AudioUnitPropertyListenerProc proc,
                                               void * _Nullable userData);

/// kAudioUnitRenderSelect (0x000E) — AudioUnitRenderProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
OSStatus mc_render(void *impl, AudioUnitRenderActionFlags * _Nullable ioActionFlags,
                   const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
                   UInt32 inNumberFrames, AudioBufferList *ioData) CA_REALTIME_API;

/// kAudioUnitAddRenderNotifySelect (0x000F) — AudioUnitAddRenderNotifyProc.
OSStatus mc_addRenderNotify(void *impl, AURenderCallback proc,
                            void * _Nullable userData);
/// kAudioUnitRemoveRenderNotifySelect (0x0010) — AudioUnitRemoveRenderNotifyProc.
OSStatus mc_removeRenderNotify(void *impl, AURenderCallback proc,
                               void * _Nullable userData);

/// kAudioUnitScheduleParametersSelect (0x0011) — AudioUnitScheduleParametersProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
OSStatus mc_scheduleParameters(void *impl, const AudioUnitParameterEvent *events,
                               UInt32 numEvents) CA_REALTIME_API;

/// kMusicDeviceSysExSelect (0x0102) — MusicDeviceSysExProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
OSStatus mc_sysEx(void *impl, const UInt8 *inData, UInt32 inLength) CA_REALTIME_API;

/// kMusicDeviceMIDIEventListSelect (0x0107) — MusicDeviceMIDIEventListProc.
/// Render-thread safe (CA_REALTIME_API, as in the SDK prototype).
///
/// The ONLY MIDI input entry, and required on modern macOS: the system's AU
/// dispatch delivers all host MIDI here — a host's MusicDeviceMIDIEvent call
/// is converted by the OS into a MIDIProtocolID 1_0 MIDIEventList and routed
/// to this selector (a component answering NULL for it crashes the host
/// process), which is why the legacy 0x0101 entry is not implemented. The
/// list must carry MIDIProtocolID 1_0: every packet timestamp is added to
/// `inOffsetSampleFrame`, and each MIDI-1.0 channel-voice word (message
/// type 0x2) decodes to status/data1/data2 and is scheduled at that frame
/// offset; other message types are ignored. MIDI 2.0 is not claimed and is
/// refused.
OSStatus mc_midiEventList(void *impl, UInt32 inOffsetSampleFrame,
                          const MIDIEventList *inEventList) CA_REALTIME_API;

//===----------------------------------------------------------------------===//
// AudioComponent entry point.
//===----------------------------------------------------------------------===//

/// Info.plist factory function (AudioComponents entry names
/// `MiniChimeraComponentFactory`; hosts resolve the symbol by name, hence
/// default visibility).
///
/// Allocates one instance with calloc (impl starts NULL, reserved is NULL as
/// required by AudioComponent.h) and returns the vtable. `inDesc` is accepted
/// per the AudioComponentFactoryFunction prototype but not consulted: this
/// component serves exactly the description it was registered with. The
/// returned instance stays alive until the host calls Close on it.
__attribute__((visibility("default")))
AudioComponentPlugInInterface * _Nullable
MiniChimeraComponentFactory(const AudioComponentDescription *inDesc);

//===----------------------------------------------------------------------===//
// Instance implementation lookup (for AUCocoaUIBase view factories).
//===----------------------------------------------------------------------===//

/// Resolves an AudioComponentInstance (as handed to `AUCocoaUIBase`
/// `uiViewForAudioUnit:withSize:`) back to the Swift implementation object.
///
/// `instance` may be NULL or any foreign/closed AudioUnit — those return
/// NULL — but a live instance of THIS component is required for a hit: one
/// this shim's factory created and whose Open succeeded, not yet Closed. The
/// returned pointer is the object `mc_construct` returned, owned by the Swift
/// implementation; it stays valid only while the instance is open, so views
/// must not use it past the audio unit's lifetime. Thread-safe: registry
/// access is mutex-guarded on the C side.
void * _Nullable ChimeraComponentGetImplementation(
    AudioComponentInstance _Nullable instance);

//===----------------------------------------------------------------------===//
// MIDI output event-list context
// (host contract: kAudioUnitProperty_MIDIOutputEventListCallback, ID 63).
//
// A preallocated transport for exactly six 3-byte channel messages per
// render cycle, carried as a bounded MIDIProtocolID_1_0 MIDIEventList of
// one-word Universal MIDI Packets. Opaque to Swift: created/destroyed
// outside the render thread; Begin/Append run on the single render-thread
// owner of the current cycle with no allocation and no internal locking.
// All message bytes come from Swift — no NRPN or other MIDI semantics
// exist in C, and nothing is ever converted back to legacy packets.
//===----------------------------------------------------------------------===//

/// Messages per cycle; a further Append fails instead of truncating.
#define CHIMERA_MIDI_MAX_MESSAGES 6
/// Bytes per appended message (complete 3-byte channel messages only).
#define CHIMERA_MIDI_MESSAGE_BYTES 3

typedef struct ChimeraMIDIOutputContext ChimeraMIDIOutputContext;

/// Allocates an empty context (calloc'd: nothing begun, list empty). Call
/// only outside the render thread.
ChimeraMIDIOutputContext * _Nullable ChimeraMIDIOutputCreate(void);

/// Frees a context from ChimeraMIDIOutputCreate. Call only outside the render
/// thread, and never while a render cycle can still touch the context (Swift:
/// drop the render-side reference first). NULL is ignored.
void ChimeraMIDIOutputDestroy(ChimeraMIDIOutputContext * _Nullable context);

/// Starts one cycle: resets the event list and stores `packetSampleOffset`
/// for it. `timeStamp` and `cable` are kept in the signature for call
/// stability and ignored — the event list carries only per-packet sample
/// offsets, and the host block's cable argument comes from Swift. Render
/// thread only, one owner per cycle. Returns 0, or -1 on a NULL context.
int ChimeraMIDIOutputBegin(ChimeraMIDIOutputContext * _Nullable context,
                           const AudioTimeStamp * _Nullable timeStamp,
                           Byte cable, UInt64 packetSampleOffset) CA_REALTIME_API;

/// Appends one 3-byte channel message (bytes supplied by Swift) as one
/// MIDI-1.0 channel-voice UMP word in a fresh packet carrying the cycle's
/// packetSampleOffset. Allocation-free. Requires Begin first; the shim
/// enforces the six-message cap itself (capacity is exactly six packets).
/// Returns 0, or -1 on NULL context, a context with no Begin in progress, or
/// six messages already appended this cycle.
int ChimeraMIDIOutputAppend(ChimeraMIDIOutputContext * _Nullable context,
                            Byte status, Byte data1, Byte data2) CA_REALTIME_API;

/// The cycle's MIDIEventList, or NULL when nothing was appended since Begin
/// (or the context is NULL). The list is MIDIProtocolID_1_0, its packets
/// carry packetSampleOffset timestamps, and it stays valid until the next
/// Begin. Non-blocking, allocation-free.
const MIDIEventList * _Nullable ChimeraMIDIOutputEventList(
    ChimeraMIDIOutputContext * _Nullable context) CA_REALTIME_API;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif /* MINICHIMERA_CHIMERA_COMPONENT_H */
