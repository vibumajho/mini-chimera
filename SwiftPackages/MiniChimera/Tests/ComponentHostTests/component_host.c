/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Host-smoke test for the standalone AUv2 component bundle (built by
 * Scripts/build_au.py into zig-out/au/MiniChimera.component). This is a
 * real host: it dlopen()s the ACTUAL built bundle binary, resolves the
 * exported factory with dlsym(), registers the component process-locally
 * with AudioComponentRegister (kAudioComponentFlag_SandboxSafe, no
 * installation, no system registry changes, no AUv3 container), and
 * drives it through the public AudioUnit host API exactly as a host
 * would:
 *
 *   1. register aumu/nrpn/vbum + AudioComponentInstanceNew, CanDo probes
 *      (event-list 0x0107 and SysEx present; StartNote and the legacy
 *      0x0101 absent — the component is event-list-only by design);
 *   2. set MaximumFramesPerSlice 512 and a stereo noninterleaved Float32
 *      stream format at 48000 (4 bytes per frame/packet); declare
 *      HostMIDIProtocol 1.0 and read the unit's 1.0 protocol back;
 *   3. install the counting MIDI output through
 *      kAudioUnitProperty_MIDIOutputEventListCallback (63) with an
 *      AUMIDIEventListBlock, before Initialize — the SDK-documented host
 *      order: HostMIDIProtocol, MIDIOutputEventListCallback, Initialize;
 *   4. send the pronunciation NRPN CCs selecting IY through the IPA
 *      dictionary (CC6 = 127, CC38 = the shifted catalog index 11),
 *      then note-on 69 velocity 100 — through legacy-byte
 *      MusicDeviceMIDIEvent calls, which modern macOS converts into a
 *      MIDIEventList and delivers to the component's 0x0107 entry,
 *      proving that conversion end to end;
 *   5. render several 512-frame blocks into two host buffers; every
 *      sample must be finite and the peak audible (> 0.001);
 *   6. pronunciation GetParameter (address 0x8000) must read 10 (IY) and
 *      the MIDI output counters (block calls, packets, words) must stay
 *      0: incoming NRPN is never echoed, and the component hands the
 *      host a list only when a render cycle actually appended packets;
 *   7. ClassInfo round-trip: the state reports pronunciation 10 and
 *      version 2, and setting it back succeeds;
 *   8. uninitialize/reinitialize: the pronunciation state remains and is
 *      restored (documented mirror-restore semantics), rendering works;
 *   9. CocoaUI property reports the MiniChimeraViewFactory class;
 *  10. note-off, uninitialize, dispose.
 *
 * MIDI contract
 * -------------
 * Input is event-list-only: kMusicDeviceMIDIEventListSelect (0x0107).
 * That is also what modern macOS (26/27) requires of hosts: the system
 * AUv2 dispatch converts legacy MusicDeviceMIDIEvent bytes to a
 * MIDIEventList and calls 0x0107 without a null check (a NULL answer
 * would SIGSEGV the host). The host asserts that up front (hard checks,
 * not gates) and uses the event-list input path exclusively.
 *
 * MIDI output is the event-list block (kAudioUnitProperty_
 * MIDIOutputEventListCallback, 63; write-only, the value is the
 * AUMIDIEventListBlock pointer) — the receiver modern hosts (Logic Pro's
 * internal MIDI In ← instrument output routing) install to record an
 * instrument's MIDI output. This test installs 63 up front (the
 * SDK-documented order); without a UI preview nothing emits here, so the
 * exact preview bytes/order/offsets through the receiver are proven by
 * the Swift component tests (the UI seam is reachable there, not from
 * plain C).
 *
 * Any failed check reports to stderr and exits 1 at the first failure.
 * Exit codes: 0 all checks passed, 1 a check failed. The whole run is a
 * few hundred milliseconds (well inside the 20s budget; the just recipe
 * enforces the timeout).
 *
 * Build (from the repo root, see just recipe test-component-host):
 *   clang -std=c11 -O2 -Wall -Wextra SwiftPackages/Tests/ComponentHostTests/component_host.c \
 *     -o zig-out/tests/component_host_test \
 *     -framework AudioToolbox -framework CoreFoundation -framework CoreMIDI -ldl
 *
 * Usage: component_host_test [path-to-MiniChimeraAU-binary]
 *   (default: zig-out/au/MiniChimera.component/Contents/MacOS/MiniChimeraAU,
 *   relative to the repo root; build it first with `just au`)
 */

#include <AudioToolbox/AudioToolbox.h>
#include <CoreMIDI/MIDIServices.h>
#include <CoreFoundation/CoreFoundation.h>

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* ------------------------------------------------------------------ harness --- */

static int g_checks = 0;

#define CHECK(cond)                                                                       \
    do {                                                                                  \
        g_checks++;                                                                       \
        if (!(cond)) {                                                                    \
            fprintf(stderr, "FAIL (%s:%d): %s\n", __FILE__, __LINE__, #cond);             \
            exit(1);                                                                      \
        }                                                                                 \
    } while (0)

/* A CHECK variant that formats a message: used where a plain expression
 * string would not name the observed values. */
#define CHECK_MSG(cond, ...)                                                              \
    do {                                                                                  \
        g_checks++;                                                                       \
        if (!(cond)) {                                                                    \
            fprintf(stderr, "FAIL (%s:%d): ", __FILE__, __LINE__);                        \
            fprintf(stderr, __VA_ARGS__);                                                 \
            fprintf(stderr, "\n");                                                        \
            exit(1);                                                                      \
        }                                                                                 \
    } while (0)

/* CHECK for an OSStatus-producing call: names the call and its status code. */
static void check_os(OSStatus status, const char *what, const char *file, int line)
{
    g_checks++;
    if (status != noErr) {
        fprintf(stderr, "FAIL (%s:%d): %s -> OSStatus %d (0x%08X)\n",
                file, line, what, (int)status, (unsigned)status);
        exit(1);
    }
}

#define CHECK_OS(status, what) check_os((status), (what), __FILE__, __LINE__)

/* Big-endian FourCC without relying on multi-character constants. */
#define FOURCC(a, b, c, d)                                                                \
    ((UInt32)((UInt32)(unsigned char)(a) << 24 | (UInt32)(unsigned char)(b) << 16 |       \
              (UInt32)(unsigned char)(c) << 8 | (UInt32)(unsigned char)(d)))

static double now_s(void)
{
    struct timespec ts;
    /* RAW: CLOCK_MONOTONIC on macOS follows system clock adjustments (observed
     * backward jumps mid-run), which would corrupt the elapsed-time report. */
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/* ------------------------------------------------- counting MIDI output --- */

struct midi_out_stats {
    volatile unsigned long calls;
    volatile unsigned long packets;
    volatile unsigned long words;
};

/* The counted state, written by the render thread through the block and
 * read by the main thread after AudioUnitRender returns. Every counter
 * must stay 0 in this scenario: the incoming NRPN is never echoed and
 * nothing here uses the UI phoneme-emit path, and the component hands
 * the host a list only when a render cycle actually appended packets. */
static struct midi_out_stats g_midiOut = {0, 0, 0};

/* AUMIDIEventListBlock body: count one call, every packet in the list and
 * every universal MIDI packet word, walking packets with the
 * MIDIEventPacketNext rule (one-word MIDI-1.0 packets are contiguous, 16
 * bytes each). The component invokes this from its render flush with the
 * render call's sample time and cable 0; the returned status propagates
 * as the render status, so the body is realtime-safe by construction: no
 * allocation, no locks, plain counter increments. */
static OSStatus count_midi_event_list(AUEventSampleTime eventSampleTime,
                                      uint8_t cable,
                                      const MIDIEventList *eventList)
{
    const MIDIEventPacket *packet;
    UInt32 i;

    (void)eventSampleTime;
    (void)cable;
    g_midiOut.calls++;
    if (eventList != NULL) {
        packet = eventList->packet;
        for (i = 0; i < eventList->numPackets; i++) {
            g_midiOut.packets++;
            g_midiOut.words += packet->wordCount;
            packet = MIDIEventPacketNext(packet);
        }
    }
    return noErr;
}

/* The block installed as kAudioUnitProperty_MIDIOutputEventListCallback
 * (the property value is the block pointer itself; this block captures
 * nothing — it only calls into plain C code). */
static AUMIDIEventListBlock make_midi_out_block(void)
{
    return ^(AUEventSampleTime eventSampleTime, uint8_t cable,
             const MIDIEventList *eventList) {
        return count_midi_event_list(eventSampleTime, cable, eventList);
    };
}

/* --------------------------------------------------------------- helpers --- */

/* The one supported render configuration (see the component's stream-format
 * validation): stereo, noninterleaved, native-endian Float32, 4 bytes per
 * frame and per packet. */
static void make_output_asbd(Float64 sampleRate, AudioStreamBasicDescription *fmt)
{
    memset(fmt, 0, sizeof *fmt);
    fmt->mSampleRate = sampleRate;
    fmt->mFormatID = kAudioFormatLinearPCM;
    fmt->mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    fmt->mBytesPerPacket = 4;
    fmt->mFramesPerPacket = 1;
    fmt->mBytesPerFrame = 4;
    fmt->mChannelsPerFrame = 2;
    fmt->mBitsPerChannel = 32;
    fmt->mReserved = 0;
}

/* Renders `blocks` blocks of `frames` frames into the two host planes and
 * validates: every render noErr and every sample finite. With `minPeak`
 * > 0 also checks an audible peak; otherwise only reports the peak.
 * Returns the observed peak through *outPeak. */
static void render_and_validate(AudioUnit unit, Float32 *planeL, Float32 *planeR,
                                UInt32 frames, int blocks, float minPeak,
                                const char *phase, int64_t *ioSampleTime,
                                float *outPeak)
{
    /* AudioBufferList only reserves one mBuffers entry: the second plane
     * needs one extra AudioBuffer, so the list lives on the heap. */
    AudioBufferList *abl = (AudioBufferList *)malloc(
        sizeof(AudioBufferList) + sizeof(AudioBuffer));
    AudioTimeStamp timeStamp;
    AudioUnitRenderActionFlags flags = 0;
    float peak = 0.0f;
    int allFinite = 1;
    int block;

    CHECK(abl != NULL);
    abl->mNumberBuffers = 2;
    abl->mBuffers[0].mNumberChannels = 1;
    abl->mBuffers[0].mDataByteSize = frames * (UInt32)sizeof(Float32);
    abl->mBuffers[0].mData = planeL;
    abl->mBuffers[1].mNumberChannels = 1;
    abl->mBuffers[1].mDataByteSize = frames * (UInt32)sizeof(Float32);
    abl->mBuffers[1].mData = planeR;

    memset(&timeStamp, 0, sizeof timeStamp);
    timeStamp.mFlags = kAudioTimeStampSampleTimeValid;

    for (block = 0; block < blocks; block++) {
        OSStatus status;
        int plane, sample;

        memset(planeL, 0, frames * sizeof(Float32));
        memset(planeR, 0, frames * sizeof(Float32));
        timeStamp.mSampleTime = (Float64)*ioSampleTime;

        status = AudioUnitRender(unit, &flags, &timeStamp, 0, frames, abl);
        g_checks++;
        if (status != noErr) {
            fprintf(stderr, "FAIL (%s:%d): %s render block %d -> OSStatus %d (0x%08X)\n",
                    __FILE__, __LINE__, phase, block, (int)status, (unsigned)status);
            exit(1);
        }
        *ioSampleTime += (int64_t)frames;

        for (plane = 0; plane < 2; plane++) {
            const Float32 *data = plane == 0 ? planeL : planeR;
            for (sample = 0; sample < (int)frames; sample++) {
                const float value = data[sample];
                if (!isfinite(value)) {
                    allFinite = 0;
                }
                if (fabsf(value) > peak) {
                    peak = fabsf(value);
                }
            }
        }
    }

    free(abl);
    CHECK(allFinite);
    CHECK_MSG(peak >= minPeak, "peak %g below required %g in phase %s",
              (double)peak, (double)minPeak, phase);
    *outPeak = peak;
}

/* Reads the pronunciation parameter (address 0x8000, global scope) and checks
 * the float value against `expected` (tolerance 1e-4). */
static void check_pronunciation(AudioUnit unit, float expected, const char *phase)
{
    const AudioUnitParameterID PRONUNCIATION_ADDRESS = 0x8000;
    AudioUnitParameterValue value = -1.0f;

    CHECK_OS(AudioUnitGetParameter(unit, PRONUNCIATION_ADDRESS,
                                   kAudioUnitScope_Global, 0, &value),
             "AudioUnitGetParameter (pronunciation)");
    CHECK_MSG(fabsf(value - expected) < 1.0e-4f,
              "pronunciation %g != expected %g (%s)", (double)value,
              (double)expected, phase);
}

/* The speech-synth-nrpn-poc pronunciation messages (ChimeraCore
 * PronunciationNRPN protocol order) selecting IY through the IPA
 * dictionary: CC6 carries the dictionary ID (127), CC38 the shifted
 * catalog index of IY (11 = raw index 10 + 1; CC38 = 0 is unused and
 * selects nothing) — followed by note-on 69 velocity 100 on MIDI
 * channel 1. Every event is scheduled at offset 0, so all seven apply
 * in order at the next render. The bytes are legacy MIDI on purpose:
 * modern macOS converts each MusicDeviceMIDIEvent call into a
 * MIDIProtocolID_1_0 MIDIEventList and routes it to the component's
 * kMusicDeviceMIDIEventListSelect (0x0107) entry, which is exactly the
 * path this test must prove. */
static void send_pronunciation_and_note(MusicDeviceComponent unit)
{
    static const struct {
        UInt32 controller;
        UInt32 value;
    } NRPN_IY[] = {
        {99, 0},    /* NRPN MSB: parameter 0/... */
        {98, 0},    /* NRPN LSB: ...0 — the pronunciation selection */
        {6, 127},   /* data entry MSB: the IPA dictionary */
        {38, 11},   /* data entry LSB: IY's shifted catalog index (10 + 1) */
        {101, 127}, /* RPN MSB null */
        {100, 127}, /* RPN LSB null: transaction end */
    };
    const UInt32 NOTE_ON_STATUS = 0x90; /* channel 1 */
    const UInt32 NOTE_NUMBER = 69;
    const UInt32 NOTE_VELOCITY = 100;
    size_t i;

    for (i = 0; i < sizeof NRPN_IY / sizeof NRPN_IY[0]; i++) {
        CHECK_OS(MusicDeviceMIDIEvent(unit, 0xB0, NRPN_IY[i].controller,
                                      NRPN_IY[i].value, 0),
                 "MusicDeviceMIDIEvent (pronunciation NRPN CC)");
    }
    CHECK_OS(MusicDeviceMIDIEvent(unit, NOTE_ON_STATUS, NOTE_NUMBER,
                                  NOTE_VELOCITY, 0),
             "MusicDeviceMIDIEvent (note-on 69 velocity 100)");
}

/* ------------------------------------------------------------------ main --- */

#define DEFAULT_BINARY                                                                    \
    "zig-out/au/MiniChimera.component/Contents/MacOS/MiniChimeraAU"
#define BLOCK_FRAMES 512u
#define RENDER_BLOCKS 8
#define PRONUNCIATION_ADDRESS 0x8000

int main(int argc, char **argv)
{
    const char *binaryPath = DEFAULT_BINARY;
    int i;
    for (i = 1; i < argc; i++) {
        binaryPath = argv[i];
    }
    const double started = now_s();

    void *image;
    AudioComponentFactoryFunction factory;
    AudioComponentDescription desc;
    AudioComponent component = NULL;
    AudioComponentInstance unit = NULL;
    AudioStreamBasicDescription format;
    AUMIDIEventListBlock midiOutBlock = NULL;
    AudioUnitCocoaViewInfo cocoaInfo;
    UInt32 size;
    void *classInfoPtr = NULL;
    CFDictionaryRef classInfo;
    CFNumberRef stateNumber;
    CFDictionaryRef setBack;
    CFStringRef cocoaPath;
    SInt32 hostProtocol = 1;    /* kMIDIProtocol_1_0 */
    SInt32 unitProtocol = -1;
    int value;
    Float32 *planeL;
    Float32 *planeR;
    float peak = 0.0f;
    int64_t sampleTime = 0;
    AudioUnitParameterValue pronunciation = -1.0f;
    UInt32 maxFrames = 0;

    /* ---- phase 1: load the ACTUAL built bundle binary ---- */
    image = dlopen(binaryPath, RTLD_NOW | RTLD_LOCAL);
    g_checks++;
    if (image == NULL) {
        fprintf(stderr, "FAIL: dlopen(%s) failed: %s\n"
                        "  build the component first: just au\n",
                binaryPath, dlerror());
        return 1;
    }
    factory = (AudioComponentFactoryFunction)dlsym(image, "MiniChimeraComponentFactory");
    CHECK(factory != NULL);

    /* ---- phase 2: process-local registration and instantiation ---- */
    desc.componentType = FOURCC('a', 'u', 'm', 'u');
    desc.componentSubType = FOURCC('n', 'r', 'p', 'n');
    desc.componentManufacturer = FOURCC('v', 'b', 'u', 'm');
    desc.componentFlags = (UInt32)kAudioComponentFlag_SandboxSafe;
    desc.componentFlagsMask = 0;
    /* Registration name and version mirror the canonical structural data
     * owned by Scripts/build_au.py (COMPONENT_DISPLAY_NAME as UTF-8,
     * COMPONENT_VERSION = 1.0.0 packed). */
    component = AudioComponentRegister(&desc, CFSTR("Vibumaĵo: Mini Chimera"),
                                       /* 1.0.0 packed, = build_au COMPONENT_VERSION */
                                       (1u << 16) | (0u << 8) | 0u, factory);
    CHECK(component != NULL);
    CHECK_OS(AudioComponentInstanceNew(component, &unit), "AudioComponentInstanceNew");

    /* CanDo probes: the event-list MIDI surface is a hard requirement —
     * of this host and of modern macOS (see the header comment) — and the
     * legacy 0x0101 entry is deliberately absent. */
    CHECK(AudioComponentInstanceCanDo(unit, kMusicDeviceMIDIEventListSelect));
    CHECK(!AudioComponentInstanceCanDo(unit, kMusicDeviceMIDIEventSelect));
    CHECK(AudioComponentInstanceCanDo(unit, kMusicDeviceSysExSelect));
    CHECK(!AudioComponentInstanceCanDo(unit, kMusicDeviceStartNoteSelect));
    {
        /* MIDI output: property 63 exists, is one block-pointer wide and
         * write-only (the component reports exactly that). */
        UInt32 capSize = 0;
        Boolean writable = FALSE;
        CHECK_OS(AudioUnitGetPropertyInfo(unit,
                                          kAudioUnitProperty_MIDIOutputEventListCallback,
                                          kAudioUnitScope_Global, 0, &capSize, &writable),
                 "AudioUnitGetPropertyInfo (MIDIOutputEventListCallback)");
        CHECK(capSize == sizeof midiOutBlock);
        CHECK(writable);
    }

    /* The optimistic mirror is seeded with defaults before any allocation. */
    CHECK_OS(AudioUnitGetParameter(unit, PRONUNCIATION_ADDRESS,
                                   kAudioUnitScope_Global, 0, &pronunciation),
             "AudioUnitGetParameter (default pronunciation)");
    CHECK(pronunciation == 0.0f);

    /* ---- phase 3: host configuration (format + block size, then readback) ---- */
    make_output_asbd(48000.0, &format);
    CHECK_OS(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Output, 0, &format, sizeof format),
             "AudioUnitSetProperty (StreamFormat)");
    maxFrames = BLOCK_FRAMES;
    CHECK_OS(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                                  kAudioUnitScope_Global, 0, &maxFrames,
                                  sizeof maxFrames),
             "AudioUnitSetProperty (MaximumFramesPerSlice)");

    size = sizeof format;
    memset(&format, 0, sizeof format);
    CHECK_OS(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Output, 0, &format, &size),
             "AudioUnitGetProperty (StreamFormat readback)");
    CHECK(format.mSampleRate == 48000.0);
    CHECK(format.mChannelsPerFrame == 2 && format.mBitsPerChannel == 32
          && format.mBytesPerFrame == 4 && format.mBytesPerPacket == 4
          && format.mFramesPerPacket == 1
          && (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
          && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0);
    size = sizeof maxFrames;
    maxFrames = 0;
    CHECK_OS(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                                  kAudioUnitScope_Global, 0, &maxFrames, &size),
             "AudioUnitGetProperty (MaximumFramesPerSlice readback)");
    CHECK(maxFrames == BLOCK_FRAMES);

    /* Host MIDI protocol declaration before the output callback and
     * Initialize (SDK-documented host setup order); the unit reports its
     * own protocol back. */
    CHECK_OS(AudioUnitSetProperty(unit, kAudioUnitProperty_HostMIDIProtocol,
                                  kAudioUnitScope_Global, 0, &hostProtocol,
                                  sizeof hostProtocol),
             "AudioUnitSetProperty (HostMIDIProtocol)");
    size = sizeof unitProtocol;
    CHECK_OS(AudioUnitGetProperty(unit, kAudioUnitProperty_AudioUnitMIDIProtocol,
                                  kAudioUnitScope_Global, 0, &unitProtocol, &size),
             "AudioUnitGetProperty (AudioUnitMIDIProtocol)");
    CHECK(unitProtocol == 1 /* kMIDIProtocol_1_0 */);

    /* ---- phase 4: install the counting MIDI output, then initialize ---- */
    midiOutBlock = make_midi_out_block();
    CHECK(midiOutBlock != NULL);
    CHECK_OS(AudioUnitSetProperty(unit, kAudioUnitProperty_MIDIOutputEventListCallback,
                                  kAudioUnitScope_Global, 0, &midiOutBlock,
                                  sizeof midiOutBlock),
             "AudioUnitSetProperty (MIDIOutputEventListCallback)");
    CHECK_OS(AudioUnitInitialize(unit), "AudioUnitInitialize");

    /* ---- phase 5: MIDI in, render, pronunciation, echo policy ---- */
    planeL = (Float32 *)malloc(BLOCK_FRAMES * sizeof(Float32));
    planeR = (Float32 *)malloc(BLOCK_FRAMES * sizeof(Float32));
    CHECK(planeL != NULL && planeR != NULL);

    send_pronunciation_and_note(unit);
    render_and_validate(unit, planeL, planeR, BLOCK_FRAMES, RENDER_BLOCKS,
                        1.0e-3f, "voiced", &sampleTime, &peak);
    printf("  voiced render: %d x %u frames, peak %g\n", RENDER_BLOCKS,
           (unsigned)BLOCK_FRAMES, (double)peak);

    check_pronunciation(unit, 10.0f, "IY selected by NRPN");
    /* Incoming NRPN and notes are never echoed; the component hands the
     * host a list only when a render cycle appended packets, so a fully
     * silent transport is the observable no-echo proof. */
    CHECK(g_midiOut.calls == 0);
    CHECK(g_midiOut.packets == 0);
    CHECK(g_midiOut.words == 0);

    /* Unused-payload replay safety: a fresh IPA selection whose data is
     * the unused zero (CC38 = 0) is a no-op — it never selects row 0 and
     * never moves the mirror — and the selection survives it. */
    {
        static const struct {
            UInt32 controller;
            UInt32 value;
        } NRPN_IY_ZERO[] = {
            {99, 0},
            {98, 0},
            {6, 127},
            {38, 0}, /* the IPA dictionary's unused zero: no selection, never AA */
        };
        size_t i;
        for (i = 0; i < sizeof NRPN_IY_ZERO / sizeof NRPN_IY_ZERO[0]; i++) {
            CHECK_OS(MusicDeviceMIDIEvent(unit, 0xB0, NRPN_IY_ZERO[i].controller,
                                          NRPN_IY_ZERO[i].value, 0),
                     "MusicDeviceMIDIEvent (pronunciation unused-zero replay)");
        }
    }
    check_pronunciation(unit, 10.0f, "the replayed unused zero left IY selected");
    CHECK(g_midiOut.calls == 0);

    /* ARPABET-dictionary interoperability: the original dictionary (76)
     * carries IY's original case-sensitive one-letter byte 'i' (105).
     * A fresh selection under it selects the same phoneme — the
     * decoder supports both dictionaries on one parameter. */
    {
        static const struct {
            UInt32 controller;
            UInt32 value;
        } NRPN_IY_ARPABET[] = {
            {99, 0},
            {98, 0},
            {6, 76},
            {38, 105},
        };
        size_t i;
        for (i = 0; i < sizeof NRPN_IY_ARPABET / sizeof NRPN_IY_ARPABET[0]; i++) {
            CHECK_OS(MusicDeviceMIDIEvent(unit, 0xB0, NRPN_IY_ARPABET[i].controller,
                                          NRPN_IY_ARPABET[i].value, 0),
                     "MusicDeviceMIDIEvent (ARPABET dictionary NRPN CC)");
        }
    }
    check_pronunciation(unit, 10.0f, "IY selected through the ARPABET dictionary");
    CHECK(g_midiOut.calls == 0);

    /* ---- phase 6: ClassInfo round-trip ---- */
    size = (UInt32)sizeof classInfoPtr;
    CHECK_OS(AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo,
                                  kAudioUnitScope_Global, 0, &classInfoPtr, &size),
             "AudioUnitGetProperty (ClassInfo)");
    classInfo = (CFDictionaryRef)classInfoPtr;
    CHECK(classInfo != NULL && CFGetTypeID(classInfo) == CFDictionaryGetTypeID());
    stateNumber = (CFNumberRef)CFDictionaryGetValue(classInfo, CFSTR("version"));
    CHECK(stateNumber != NULL && CFGetTypeID(stateNumber) == CFNumberGetTypeID());
    value = -1;
    CHECK(CFNumberGetValue(stateNumber, kCFNumberIntType, &value) && value == 2);
    stateNumber = (CFNumberRef)CFDictionaryGetValue(classInfo, CFSTR("pronunciation"));
    CHECK(stateNumber != NULL && CFGetTypeID(stateNumber) == CFNumberGetTypeID());
    value = -1;
    CHECK(CFNumberGetValue(stateNumber, kCFNumberIntType, &value) && value == 10);
    setBack = classInfo;
    CHECK_OS(AudioUnitSetProperty(unit, kAudioUnitProperty_ClassInfo,
                                  kAudioUnitScope_Global, 0, &setBack,
                                  sizeof setBack),
             "AudioUnitSetProperty (ClassInfo set back)");
    CFRelease(classInfo);

    /* ---- phase 7: uninitialize / reinitialize, state remains and restores ---- */
    CHECK_OS(AudioUnitUninitialize(unit), "AudioUnitUninitialize");
    check_pronunciation(unit, 10.0f, "remains after uninitialize");
    CHECK_OS(AudioUnitInitialize(unit), "AudioUnitInitialize (re)");
    check_pronunciation(unit, 10.0f, "restored after reinitialize");
    render_and_validate(unit, planeL, planeR, BLOCK_FRAMES, 1, 0.0f,
                        "reinitialized", &sampleTime, &peak);

    /* ---- phase 8: CocoaUI view factory ---- */
    memset(&cocoaInfo, 0, sizeof cocoaInfo);
    size = (UInt32)sizeof cocoaInfo;
    CHECK_OS(AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI,
                                  kAudioUnitScope_Global, 0, &cocoaInfo, &size),
             "AudioUnitGetProperty (CocoaUI)");
    CHECK(cocoaInfo.mCocoaAUViewClass[0] != NULL);
    CHECK(CFStringCompare(cocoaInfo.mCocoaAUViewClass[0],
                          CFSTR("MiniChimeraViewFactory"), 0) == kCFCompareEqualTo);
    CHECK(cocoaInfo.mCocoaAUViewBundleLocation != NULL);
    cocoaPath = CFURLCopyFileSystemPath(cocoaInfo.mCocoaAUViewBundleLocation,
                                        kCFURLPOSIXPathStyle);
    CHECK(cocoaPath != NULL);
    CHECK(CFStringHasSuffix(cocoaPath, CFSTR("MiniChimera.component")));
    CFRelease(cocoaPath);
    CFRelease(cocoaInfo.mCocoaAUViewBundleLocation);
    CFRelease(cocoaInfo.mCocoaAUViewClass[0]);

    /* ---- phase 9: note-off and full teardown ---- */
    CHECK_OS(MusicDeviceMIDIEvent(unit, 0x80, 69, 0, 0),
             "MusicDeviceMIDIEvent (note-off 69)");
    render_and_validate(unit, planeL, planeR, BLOCK_FRAMES, 1, 0.0f,
                        "released", &sampleTime, &peak);
    CHECK_OS(AudioUnitUninitialize(unit), "AudioUnitUninitialize (final)");
    CHECK_OS(AudioComponentInstanceDispose(unit), "AudioComponentInstanceDispose");

    free(planeL);
    free(planeR);
    /* The component image is deliberately left loaded: Swift/ObjC runtime
     * images do not reliably support dlclose, and the process exits here. */

    printf("CHECKS %d\n", g_checks);
    printf("PASS component_host: all host checks succeeded (%.2fs)\n",
           now_s() - started);
    return 0;
}
