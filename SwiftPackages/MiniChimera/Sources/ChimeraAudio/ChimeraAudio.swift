/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * ChimeraAudio: the AUv3 real-time render kernel adapter.
 *
 * `ChimeraRenderEngine` owns one C `Chimera` engine instance and bridges it to
 * an AUv3 host: a ChimeraBridge MPSC command queue for non-realtime control
 * (UI/host), a ChimeraBridge mirror for lock-free state publication, the
 * AURenderEvent walk, monophonic MIDI note handling with 16 independent
 * pronunciation NRPN decoders, UI preview, and streaming linear resampling
 * between the engine's fixed 44100 Hz and any positive finite host rate.
 *
 * Threading disciplines (enforced by convention, documented per method):
 *   - `init`/`deinit`/`allocateRenderResources`/`deallocateRenderResources`
 *     and every `enqueue*` method: any non-realtime thread. The queue is
 *     MPSC: any number of producers may push concurrently.
 *   - `render(...)`: exactly one realtime thread at a time. It is the only
 *     code that touches the engine instance while rendering can happen.
 *   - `mirror*` accessors and `droppedCommandCount`: any thread, any time.
 *
 * The realtime path allocates nothing and takes no lock other than the
 * bridge queue's nonblocking `try_pop` (and the mirror's relaxed atomics):
 * every buffer, string and table it touches is preallocated in
 * `allocateRenderResources`.
 */

import AVFoundation
import AudioToolbox
import ChimeraCore
import ChimeraEngine

// MARK: - Parameter addresses

/// The stable AU parameter addresses of the Chimera AU.
///
/// Addresses `0...28` are exactly the engine `ChimeraParameter` indices
/// (`CHIMERA_PARAM_GENDER == 0` ... `CHIMERA_PARAM_DORSUM == 28`); the
/// pronunciation selection and master output gain live at the two
/// high addresses below. There is deliberately no pitch parameter:
/// MIDI notes own the active pitch, and the UI's manual pitch only
/// drives previews (see `ChimeraRenderEngine.enqueueManualPitch(_:)`).
public enum ChimeraAudioAddress {
    /// Engine parameter count; addresses `0..<parameterCount` are
    /// `ChimeraParameter` raw indices.
    public static let parameterCount: AUParameterAddress = 29

    /// Pronunciation selection: the raw `Pronunciation` index `0...98`.
    public static let pronunciation: AUParameterAddress = 0x8000

    /// Master output gain, `0...2`, default `1`.
    public static let masterGain: AUParameterAddress = 0x8001

    /// Master gain bounds and default.
    public static let masterGainMinimum: Float = 0
    public static let masterGainMaximum: Float = 2
    public static let masterGainDefault: Float = 1

    /// Number of selectable phonemes (`Pronunciation` cases, the raw
    /// catalog indices `0...98`).
    public static let pronunciationCount: Int = 99
}

// MARK: - Mirror slots

/// Fixed float-slot addresses of the ChimeraBridge mirror.
///
/// Slots `0...28` mirror the engine parameters by `ChimeraParameter`
/// index, slot 29 the master gain, slot 30 the actual current pitch
/// (published by the render thread from `chimera_get_pitch`; see
/// `ChimeraAudioMirrorSlot.pitch`). The selected phoneme and its
/// generation are published through the mirror's separate
/// phoneme/generation words (see `ChimeraAudioSelectionSnapshot`).
public enum ChimeraAudioMirrorSlot {
    /// Engine parameters occupy slots `0..<parameterCount` by index.
    public static let parameterCount: UInt32 = 29

    /// Master gain (`0...2`).
    public static let gain: UInt32 = 29

    /// The actual current engine pitch in Hz, as the UI's pitch display
    /// reads it: while a voice sounds it is the sounding note's (bent)
    /// pitch or the preview's pitch, republished by the render thread
    /// every block; while silent it holds the last actual pitch, or the
    /// pending manual preview target right after an idle
    /// `enqueueManualPitch(hz:)` edit. It is never a mere stored manual
    /// target while a voice sounds.
    public static let pitch: UInt32 = 30

    /// Total float slot count of the mirror.
    public static let count: UInt32 = 31
}

// MARK: - Selection snapshot

/// A consistent read of the mirror's selected-phoneme publication.
///
/// The bridge stores the raw `Pronunciation` index in the mirror's phoneme
/// word and packs the selection bookkeeping into the generation word:
/// bit 31 is the engine's `chimera_is_started` state, the low 31 bits a
/// counter bumped on every selection change. `ChimeraRenderEngine.mirroredSelection()`
/// re-reads the word pair until consistent, so every field here belongs to
/// one point in the render timeline.
public struct ChimeraAudioSelectionSnapshot: Equatable, Sendable {
    /// Bit 31 of the mirror generation word: the engine is sounding.
    public static let isStartedBit: UInt32 = 0x8000_0000

    /// The raw `Pronunciation` index (`0...98`).
    public let phonemeIndex: UInt32

    /// The full generation word: bit 31 `isStarted`, low bits the selection
    /// generation counter.
    public let generationWord: UInt32

    /// The selection generation counter (low 31 bits of `generationWord`).
    public var generation: UInt32 { generationWord & ~Self.isStartedBit }

    /// Whether the engine's phoneme is sounding (`chimera_is_started`).
    public var isStarted: Bool { generationWord & Self.isStartedBit != 0 }

    /// The selected phoneme, when the index is a valid `Pronunciation`.
    public var phoneme: Pronunciation? { Pronunciation(rawValue: UInt8(truncatingIfNeeded: phonemeIndex)) }

    public init(phonemeIndex: UInt32, generationWord: UInt32) {
        self.phonemeIndex = phonemeIndex
        self.generationWord = generationWord
    }
}

// MARK: - Command kinds

/// The fixed command vocabulary carried by `ChimeraBridgeCommand.kind`.
///
/// The queue never interprets commands; this enum documents how
/// `ChimeraRenderEngine` fills a `ChimeraBridgeCommand` for each kind.
/// `generation` is always the producing engine's monotonic push stamp.
public enum ChimeraAudioCommandKind: UInt32, Sendable {
    /// `address` = `ChimeraParameter` index `0...28`, `value` = new value.
    /// Applies `chimera_set_parameter` (clamped by the engine) and mirrors
    /// the accepted value.
    case parameter = 0

    /// `value` = gender `0...1`, `auxiliary` = `Float(age).bitPattern`
    /// (age `0...1`). Applies both atomically through `chimera_set_body_mix`
    /// and mirrors the accepted gender/age. The body mix is fixed male:
    /// producers normalize finite values to 0, so the command is always
    /// an inert same-value write; the kind and its plumbing are kept for
    /// a future morphing engine.
    case bodyMix = 1

    /// `address` = raw `Pronunciation` index. `auxiliary` bit 0 = emit the
    /// pronunciation NRPN (the UI's explicit send), bits `8...15` = the MIDI
    /// channel `0...15` to emit on. A no-op when the selection is
    /// unchanged; the emission happens once, at the current block
    /// timestamp, as the six-message pronunciation NRPN transaction,
    /// which carries the phoneme's value in the IPA dictionary (CC6 =
    /// 127, CC38 = the shifted raw index / `ipaValue` = `rawValue + 1`,
    /// not the canonical `id`). A changed selection
    /// while a voice sounds transitions the sounding phoneme in place
    /// (`chimera_transition` at the event's sample offset: pitch,
    /// amplitude, note identity, preview state and the audio's continuity
    /// are preserved); while silent it only arms the next voice start.
    case selectPhoneme = 2

    /// `address` = raw `Pronunciation` index, `value` = preview pitch in Hz.
    /// Temporarily cancels the audible host voice (the note stack is kept)
    /// and sounds the given phoneme at the given pitch. The render kernel
    /// also presents the accepted (clamped) pitch on the MIDI output at
    /// the command's sample offset: the previewed phoneme's NRPN
    /// snapshot, the 14-bit bend for the exact microtonal pitch, then
    /// the note-on (velocity 127, channel 1) — a previously emitted
    /// preview note is released exactly once first, and a frequency
    /// without a note+bend representation withholds the output rather
    /// than recording a wrong pitch (see
    /// `ChimeraRenderEngine.previewMIDIEmittedNote`).
    case previewStart = 3

    /// Releases the preview, then resumes the most recent held/sustained
    /// host note if any, else stops the voice. The preview's emitted MIDI
    /// note — if any — is released exactly once (note-off, then center
    /// bend) at the command's sample offset; a stale release after a
    /// takeover emits nothing.
    case previewStop = 4

    /// `value` = manual preview pitch in Hz. Affects previews only; MIDI
    /// notes own the active pitch. Stored as the render-side preview
    /// target (`ChimeraRenderEngine.manualPitch`); the pitch mirror
    /// (slot 30) keeps showing the actual current pitch — while no
    /// voice is started the producer mirrors the accepted target there
    /// optimistically, and the render thread republishes
    /// `chimera_get_pitch` while a voice sounds.
    case manualPitch = 5

    /// Unit reset: clears every note, the preview, pitch bends and sustain
    /// pedals, and calls `chimera_reset` (parameters, selection, gain and
    /// the manual pitch are kept, as `chimera_reset` keeps them). The
    /// preview's emitted MIDI note — if any — is cleaned up exactly once.
    case reset = 6
}
