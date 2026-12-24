// SPDX-License-Identifier: MIT
//
// ChimeraComponent.c — AUv2 AudioComponent factory + selector dispatch shim.
//
// Pure plumbing; no audio semantics live here. Every supported selector is
// forwarded to a Swift @_cdecl callback declared in <ChimeraComponent.h>.
//
// Instance layout (the Component Manager hands Open/Close/Lookup the pointer
// the factory returned, i.e. &instance->interface; the first-member layout is
// what makes the upcast below sound and is pinned by the static asserts):
//
//     +--------------------------------------+ <- self (as the host passes it)
//     | AudioComponentPlugInInterface        |    Open / Close / Lookup / reserved(= NULL)
//     +--------------------------------------+
//     | void *impl                           |    Swift object from mc_construct
//     +--------------------------------------+
//
// Lifetime:
//   factory -> calloc(instance), impl == NULL
//   Open    -> impl = mc_construct(self, AudioComponentInstance)  (+1, retained)
//              and registration in a mutex-guarded registry of open instances
//              (backing ChimeraComponentGetImplementation for view factories)
//   Close   -> unregister, mc_destruct(impl), then free(instance)
//   Between Open and Close, wrappers forward (impl, ...); NULL impl returns
//   kAudio_ParamError.
//
// Lookup maps each selector to the matching Swift callback, cast to the
// Component Manager's variadic AudioComponentMethod. The host calls the
// returned pointer through the exact SDK proc typedefs; for these fixed
// argument shapes the call ABI is identical to the variadic convention on
// Apple arm64/x86_64, which is the standard AUv2 dispatch pattern.

#include <ChimeraComponent.h>

#include <CoreMIDI/MIDIMessages.h> // MIDI1UPChannelVoiceMessage (UMP output)
#include <CoreMIDI/MIDIServices.h> // MIDIEventList / MIDIEventPacket types

#include <pthread.h> // instance registry lock
#include <stddef.h>  // offsetof
#include <stdlib.h>  // calloc, free

//===----------------------------------------------------------------------===//
// Instance struct (private to the shim).
//===----------------------------------------------------------------------===//

typedef struct ChimeraPluginInstance {
    AudioComponentPlugInInterface interface; // must stay first: vtable self
    void * _Nullable impl;                   // retained Swift object or NULL
    AudioComponentInstance _Nullable hostInstance; // while registered (open)
    struct ChimeraPluginInstance * _Nullable registryNext; // g_openInstances link
} ChimeraPluginInstance;

// Registry of open instances, so ChimeraComponentGetImplementation can map a
// host AudioComponentInstance back to its shim struct. The Component Manager
// hands Open only the AudioComponentInstance, so the shim must remember the
// pairing itself. Locking: instances can be opened/closed from any thread and
// views query from the main thread — one mutex covers the whole registry.
// The Swift teardown (mc_destruct) runs OUTSIDE the lock.
static pthread_mutex_t g_registryMutex = PTHREAD_MUTEX_INITIALIZER;
static ChimeraPluginInstance * _Nullable g_registryHead = NULL;

_Static_assert(offsetof(ChimeraPluginInstance, interface) == 0,
               "AudioComponentPlugInInterface must be the first member: "
               "the Component Manager passes &instance->interface as method self");

//===----------------------------------------------------------------------===//
// Vtable handlers: Open / Close.
//===----------------------------------------------------------------------===//

static OSStatus
ChimeraOpen(void *self, AudioComponentInstance instance)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl != NULL) {
        return kAudio_ParamError;
    }
    me->impl = mc_construct(self, instance); // +1 retained on success
    if (me->impl == NULL) {
        return kAudio_ParamError;
    }

    // Register only fully-open instances: the registry doubles as the
    // "is one of ours and open" test in ChimeraComponentGetImplementation.
    me->hostInstance = instance;
    pthread_mutex_lock(&g_registryMutex);
    me->registryNext = g_registryHead;
    g_registryHead = me;
    pthread_mutex_unlock(&g_registryMutex);
    return noErr;
}

static OSStatus
ChimeraClose(void *self)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL) {
        return kAudio_ParamError;
    }

    // Unregister first: after this, lookups can no longer hand out `impl`.
    pthread_mutex_lock(&g_registryMutex);
    ChimeraPluginInstance **link = &g_registryHead;
    while (*link != NULL && *link != me) {
        link = &(*link)->registryNext;
    }
    if (*link == me) {
        *link = me->registryNext;
    }
    pthread_mutex_unlock(&g_registryMutex);
    me->hostInstance = NULL;
    me->registryNext = NULL;

    if (me->impl != NULL) {
        mc_destruct(me->impl); // consumes mc_construct's retain
        me->impl = NULL;
    }
    free(me);
    return noErr;
}

//===----------------------------------------------------------------------===//
// Selector wrappers: vtable self -> me->impl -> Swift callback.
//===----------------------------------------------------------------------===//

static OSStatus
ChimeraInitialize(void *self)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_initialize(me->impl);
}

static OSStatus
ChimeraUninitialize(void *self)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_uninitialize(me->impl);
}

static OSStatus
ChimeraGetPropertyInfo(void *self, AudioUnitPropertyID prop, AudioUnitScope scope,
                       AudioUnitElement elem, UInt32 * _Nullable outDataSize,
                       Boolean * _Nullable outWritable)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_getPropertyInfo(me->impl, prop, scope, elem, outDataSize, outWritable);
}

static OSStatus
ChimeraGetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
                   AudioUnitElement inElement, void *outData, UInt32 *ioDataSize)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_getProperty(me->impl, inID, inScope, inElement, outData, ioDataSize);
}

static OSStatus
ChimeraSetProperty(void *self, AudioUnitPropertyID inID, AudioUnitScope inScope,
                   AudioUnitElement inElement, const void *inData, UInt32 inDataSize)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_setProperty(me->impl, inID, inScope, inElement, inData, inDataSize);
}

static OSStatus
ChimeraGetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
                    AudioUnitElement inElement, AudioUnitParameterValue *outValue)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_getParameter(me->impl, inID, inScope, inElement, outValue);
}

static OSStatus
ChimeraSetParameter(void *self, AudioUnitParameterID inID, AudioUnitScope inScope,
                    AudioUnitElement inElement, AudioUnitParameterValue inValue,
                    UInt32 inBufferOffsetInFrames)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_setParameter(me->impl, inID, inScope, inElement, inValue,
                           inBufferOffsetInFrames);
}

static OSStatus
ChimeraReset(void *self, AudioUnitScope inScope, AudioUnitElement inElement)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_reset(me->impl, inScope, inElement);
}

static OSStatus
ChimeraAddPropertyListener(void *self, AudioUnitPropertyID prop,
                           AudioUnitPropertyListenerProc proc, void *userData)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_addPropertyListener(me->impl, prop, proc, userData);
}

static OSStatus
ChimeraRemovePropertyListener(void *self, AudioUnitPropertyID prop,
                              AudioUnitPropertyListenerProc proc)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_removePropertyListener(me->impl, prop, proc);
}

static OSStatus
ChimeraRemovePropertyListenerWithUserData(void *self, AudioUnitPropertyID prop,
                                          AudioUnitPropertyListenerProc proc,
                                          void * _Nullable userData)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_removePropertyListenerWithUserData(me->impl, prop, proc, userData);
}

static OSStatus
ChimeraRender(void *self, AudioUnitRenderActionFlags * _Nullable ioActionFlags,
              const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
              UInt32 inNumberFrames, AudioBufferList *ioData)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_render(me->impl, ioActionFlags, inTimeStamp, inOutputBusNumber,
                     inNumberFrames, ioData);
}

static OSStatus
ChimeraAddRenderNotify(void *self, AURenderCallback proc, void * _Nullable userData)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_addRenderNotify(me->impl, proc, userData);
}

static OSStatus
ChimeraRemoveRenderNotify(void *self, AURenderCallback proc, void * _Nullable userData)
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_removeRenderNotify(me->impl, proc, userData);
}

static OSStatus
ChimeraScheduleParameters(void *self, const AudioUnitParameterEvent *events,
                          UInt32 numEvents)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_scheduleParameters(me->impl, events, numEvents);
}

static OSStatus
ChimeraSysEx(void *self, const UInt8 *inData, UInt32 inLength)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_sysEx(me->impl, inData, inLength);
}

static OSStatus
ChimeraMIDIEventList(void *self, UInt32 inOffsetSampleFrame,
                     const MIDIEventList *inEventList)
    CA_REALTIME_API
{
    ChimeraPluginInstance *me = (ChimeraPluginInstance *)self;
    if (me == NULL || me->impl == NULL) {
        return kAudio_ParamError;
    }
    return mc_midiEventList(me->impl, inOffsetSampleFrame, inEventList);
}

//===----------------------------------------------------------------------===//
// Lookup: selector -> Swift callback (as AudioComponentMethod).
//===----------------------------------------------------------------------===//

// The shim wrappers are returned, not the Swift callbacks: the host calls each
// method with the vtable self, and only the wrapper can translate that to the
// impl pointer Swift expects (and police the NULL-impl case).
static AudioComponentMethod
ChimeraLookup(SInt16 selector)
{
    switch (selector) {
    case kAudioUnitInitializeSelect:    return (AudioComponentMethod)ChimeraInitialize;
    case kAudioUnitUninitializeSelect:  return (AudioComponentMethod)ChimeraUninitialize;
    case kAudioUnitGetPropertyInfoSelect:
        return (AudioComponentMethod)ChimeraGetPropertyInfo;
    case kAudioUnitGetPropertySelect:   return (AudioComponentMethod)ChimeraGetProperty;
    case kAudioUnitSetPropertySelect:   return (AudioComponentMethod)ChimeraSetProperty;
    case kAudioUnitGetParameterSelect:  return (AudioComponentMethod)ChimeraGetParameter;
    case kAudioUnitSetParameterSelect:  return (AudioComponentMethod)ChimeraSetParameter;
    case kAudioUnitResetSelect:         return (AudioComponentMethod)ChimeraReset;
    case kAudioUnitAddPropertyListenerSelect:
        return (AudioComponentMethod)ChimeraAddPropertyListener;
    case kAudioUnitRemovePropertyListenerSelect:
        return (AudioComponentMethod)ChimeraRemovePropertyListener;
    case kAudioUnitRemovePropertyListenerWithUserDataSelect:
        return (AudioComponentMethod)ChimeraRemovePropertyListenerWithUserData;
    case kAudioUnitRenderSelect:        return (AudioComponentMethod)ChimeraRender;
    case kAudioUnitAddRenderNotifySelect:
        return (AudioComponentMethod)ChimeraAddRenderNotify;
    case kAudioUnitRemoveRenderNotifySelect:
        return (AudioComponentMethod)ChimeraRemoveRenderNotify;
    case kAudioUnitScheduleParametersSelect:
        return (AudioComponentMethod)ChimeraScheduleParameters;
    case kMusicDeviceSysExSelect:       return (AudioComponentMethod)ChimeraSysEx;
    // kMusicDeviceMIDIEventListSelect (0x0107): the only MIDI input entry.
    // Modern macOS delivers ALL host MIDI here — MusicDeviceMIDIEvent is
    // converted by the system's AU dispatch into a MIDIProtocolID_1_0
    // MIDIEventList and routed to this selector (a NULL answer crashes the
    // host), so the legacy kMusicDeviceMIDIEventSelect (0x0101) is not
    // implemented by design.
    case kMusicDeviceMIDIEventListSelect:
        return (AudioComponentMethod)ChimeraMIDIEventList;

    // Unsupported — Lookup returning NULL tells the host the selector is not
    // implemented (AudioComponent.h Lookup contract):
    //   kMusicDeviceMIDIEventSelect (0x0101): removed; modern macOS routes
    //   MusicDeviceMIDIEvent through 0x0107 above,
    //   kMusicDeviceStartNoteSelect (0x0105), kMusicDeviceStopNoteSelect
    //   (0x0106): no note/instrument model (notes arrive as MIDI events
    //   through 0x0107); kAudioUnitComplexRenderSelect (0x0013),
    //   kAudioUnitProcessSelect (0x0014), kAudioUnitProcessMultipleSelect
    //   (0x0015): unused variants.
    default:
        return NULL;
    }
}

//===----------------------------------------------------------------------===//
// Factory (Info.plist symbol: MiniChimeraComponentFactory).
//===----------------------------------------------------------------------===//

AudioComponentPlugInInterface * _Nullable
MiniChimeraComponentFactory(const AudioComponentDescription *inDesc)
{
    (void)inDesc; // one component, one vtable: the registered description only
    ChimeraPluginInstance *me = calloc(1, sizeof(*me));
    if (me == NULL) {
        return NULL;
    }
    me->impl = NULL; // calloc zeroes; explicit for auditability
    me->interface.Open = ChimeraOpen;
    me->interface.Close = ChimeraClose;
    me->interface.Lookup = ChimeraLookup;
    me->interface.reserved = NULL; // must stay NULL (AudioComponent.h)
    return &me->interface;
}

//===----------------------------------------------------------------------===//
// Instance implementation lookup (AUCocoaUIBase view factories).
//===----------------------------------------------------------------------===//

void * _Nullable
ChimeraComponentGetImplementation(AudioComponentInstance instance)
{
    if (instance == NULL) {
        return NULL;
    }
    void * _Nullable result = NULL;
    pthread_mutex_lock(&g_registryMutex);
    for (ChimeraPluginInstance *it = g_registryHead; it != NULL;
         it = it->registryNext) {
        if (it->hostInstance == instance) {
            result = it->impl;
            break;
        }
    }
    pthread_mutex_unlock(&g_registryMutex);
    return result;
    // Contract note: a pointer returned here stays valid until Close
    // unregisters the instance (see header). GetImplementation is atomic with
    // respect to registration, but the caller must not use the object after
    // closing the audio unit.
}

//===----------------------------------------------------------------------===//
// MIDI output transport context.
//
// The component's whole MIDI output is one bounded set of channel messages
// per render cycle (CHIMERA_MIDI_MAX_MESSAGES of them), laid out by Append
// as a MIDIProtocolID_1_0 MIDIEventList of one-word UMP packets
// (MIDI1UPChannelVoiceMessage, MIDIMessages.h) for the host block
// (kAudioUnitProperty_MIDIOutputEventListCallback). Every packet carries
// the cycle's packetSampleOffset base plus the message's own
// offsetSampleFrame as its time stamp; the Swift render path delivers the
// list through that block only when a host installed one.
//
// Layout: one-word packets span 16 bytes (offsetof(MIDIEventPacket,
// words) == 12 plus one word), contiguous and 8-byte aligned under the
// MIDIEventPacketNext rule. The per-cycle bound and its worst-case
// accounting are documented in the header.
//===----------------------------------------------------------------------===//

// One Universal MIDI Packet of one MIDI-1.0 channel-voice word: the packet
// header (timeStamp + wordCount) plus the word, contiguously
// (MIDIEventPacketNext rule: no trailing padding between packets).
#define CHIMERA_MIDI_UMP_PACKET_SPAN \
    ((size_t)offsetof(MIDIEventPacket, words) + sizeof(UInt32))
// Total usable bytes of the event-list storage: CHIMERA_MIDI_MAX_MESSAGES
// one-word packets.
#define CHIMERA_MIDI_UMP_LIST_CAPACITY \
    ((size_t)offsetof(MIDIEventList, packet) \
      + (size_t)CHIMERA_MIDI_MAX_MESSAGES * CHIMERA_MIDI_UMP_PACKET_SPAN)

struct ChimeraMIDIOutputContext {
    // -- per-cycle state: owned by the single render-thread user --
    union {
        MIDIEventList list;                 // protocol + numPackets + packet[0]
        Byte bytes[CHIMERA_MIDI_UMP_LIST_CAPACITY];
    } umpStorage;
    MIDIEventPacket * _Nullable umpCursor; // next free packet; NULL until Begin
    UInt64 packetSampleOffset;              // Begin's base offset, added to
                                            // every message's own offset
    UInt32 appendedMessages;                // hard per-cycle cap (see Append)
};

_Static_assert(offsetof(MIDIEventPacket, words)
               == sizeof(MIDITimeStamp) + sizeof(UInt32),
               "MIDIEventPacket layout assumption (no padding before words)");
_Static_assert(CHIMERA_MIDI_UMP_PACKET_SPAN % 8 == 0,
               "one-word UMP packets keep every following packet 8-byte "
               "aligned under the MIDIEventPacketNext rule");
_Static_assert(sizeof(((struct ChimeraMIDIOutputContext *)NULL)->umpStorage)
               >= CHIMERA_MIDI_UMP_LIST_CAPACITY,
               "UMP storage covers every bounded one-word packet");
_Static_assert(offsetof(struct ChimeraMIDIOutputContext, umpStorage) % 8 == 0,
               "the union keeps UMP packet[0] 8-byte aligned");

ChimeraMIDIOutputContext * _Nullable
ChimeraMIDIOutputCreate(void)
{
    // calloc: the cursor == NULL (Append refused until Begin), the view
    // empty. Outside RT by contract; no synchronization needed.
    return calloc(1, sizeof(struct ChimeraMIDIOutputContext));
}

void
ChimeraMIDIOutputDestroy(ChimeraMIDIOutputContext * _Nullable context)
{
    free(context);
}

int
ChimeraMIDIOutputBegin(ChimeraMIDIOutputContext * _Nullable context,
                       const AudioTimeStamp * _Nullable timeStamp,
                       Byte cable, UInt64 packetSampleOffset)
    CA_REALTIME_API
{
    (void)timeStamp; // kept for call-signature stability; the view
    (void)cable;     // carries only per-packet sample offsets
    if (context == NULL) {
        return -1;
    }
    context->packetSampleOffset = packetSampleOffset;
    context->appendedMessages = 0;
    context->umpStorage.list.protocol = kMIDIProtocol_1_0;
    context->umpStorage.list.numPackets = 0;
    context->umpCursor = &context->umpStorage.list.packet[0];
    return 0;
}

int
ChimeraMIDIOutputAppend(ChimeraMIDIOutputContext * _Nullable context,
                        Byte status, Byte data1, Byte data2,
                        UInt64 offsetSampleFrame)
    CA_REALTIME_API
{
    if (context == NULL || context->umpCursor == NULL) {
        return -1;
    }
    // Exactly CHIMERA_MIDI_MAX_MESSAGES 3-byte messages per cycle: the
    // storage bound. A further Append fails instead of truncating; the
    // Swift kernel tracks what was delivered and re-attempts a refused
    // note-off/cleanup at the next cycle start, so a refusal can never
    // strand a note on the receiver.
    if (context->appendedMessages >= CHIMERA_MIDI_MAX_MESSAGES) {
        return -1;
    }
    context->umpCursor->timeStamp = (MIDITimeStamp)
        (context->packetSampleOffset + offsetSampleFrame);
    context->umpCursor->wordCount = 1;
    context->umpCursor->words[0] =
        MIDI1UPChannelVoiceMessage(0, (UInt8)(status >> 4),
                                   (UInt8)(status & 0xF), data1, data2);
    context->umpCursor =
        (MIDIEventPacket *)&context->umpCursor->words[1];
    context->umpStorage.list.numPackets++;
    context->appendedMessages++;
    return 0;
}

const MIDIEventList * _Nullable
ChimeraMIDIOutputEventList(ChimeraMIDIOutputContext * _Nullable context)
    CA_REALTIME_API
{
    if (context == NULL || context->umpStorage.list.numPackets == 0) {
        // Nothing appended this cycle: refuse rather than hand the host an
        // empty-but-"published" list it would still iterate.
        return NULL;
    }
    return &context->umpStorage.list;
}
