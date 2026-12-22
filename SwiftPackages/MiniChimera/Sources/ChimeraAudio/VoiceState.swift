/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Internal realtime voice state: the monophonic note stack, per-channel
 * pitch bends and sustain pedals, the preview flag, the engine's
 * actually sounding phoneme, and the 16 independent pronunciation NRPN
 * decoders.
 *
 * Fixed-capacity value types only: no allocation in any method. All 16
 * channels x 128 note identities have a slot (2048), so the stack can
 * never overflow. "Stack order" is a monotonically increasing stamp; the
 * audible voice is always the highest-stamped active identity
 * (last-note priority), which makes retrigger (same key moves to top),
 * resume (release the current, the next-most-recent sounds) and sustain
 * (note-offs park under the pedal) plain stack mutations.
 */

import ChimeraCore

struct VoiceState {
    /// One identity slot per (channel, note) pair: 16 channels x 128 notes.
    static let slotCount = 16 * 128

    /// The life of one identity in the stack.
    enum NoteSlotState: UInt8 {
        /// No note with this identity is held or sustained.
        case inactive
        /// The key is physically held (note-on delivered, no note-off yet).
        case held
        /// The key was released while the sustain pedal was down.
        case sustained
    }

    /// One (channel, note) slot: its stack state, order stamp and velocity.
    struct NoteSlot {
        var state: NoteSlotState = .inactive
        var order: UInt32 = 0
        var velocity: UInt8 = 0
    }

    /// All 2048 identity slots, indexed by `identity(channel:note:)`.
    var slots: [NoteSlot] = Array(repeating: NoteSlot(), count: VoiceState.slotCount)

    /// Monotonic stack stamp; the audible voice is the highest active one.
    var nextOrder: UInt32 = 1

    /// Raw 14-bit pitch bend per channel, center 8192.
    var bends: [UInt16] = Array(repeating: 8192, count: 16)

    /// Sustain pedal (CC64 >= 64) per channel.
    var sustainDown: [Bool] = Array(repeating: false, count: 16)

    /// 16 independent pronunciation NRPN decoders, one per channel.
    var decoders: [PronunciationDecoder] = Array(repeating: PronunciationDecoder(), count: 16)

    /// True while a UI preview owns the audible voice; host notes then
    /// mutate the stack silently, and a host note-on cancels the preview.
    var previewActive = false

    /// The host identity the audible engine voice belongs to, if any.
    /// Nil while silent or while a preview sounds. Reconciling the audible
    /// voice to `topIdentity()` whenever the stack mutates yields
    /// last-note-priority semantics.
    var audibleIdentity: Int?

    /// The phoneme the engine's audible voice is actually sounding, if
    /// any. Written at every engine `chimera_start` (a host note starts
    /// the current selection; a preview starts its own phoneme) and at
    /// every successful `chimera_transition` (a selection change while
    /// the voice sounds co-articulates the sounding phoneme to the new
    /// one). Read only by the body-change preserve path, which restarts
    /// what actually sounds — after a mid-note transition that is the
    /// NEW phoneme, never an older selection.
    var soundingPhoneme: Pronunciation?

    // MARK: identity arithmetic

    static func identity(channel: UInt8, note: UInt8) -> Int {
        Int(channel) << 7 | Int(note)
    }

    static func channel(of identity: Int) -> UInt8 {
        UInt8(identity >> 7)
    }

    static func note(of identity: Int) -> UInt8 {
        UInt8(identity & 0x7F)
    }

    // MARK: stack mutations

    /// Note-on: a fresh identity enters at the top; an already-held or
    /// sustained identity retriggers (its stamp moves to the top).
    mutating func noteOn(channel: UInt8, note: UInt8, velocity: UInt8) {
        let id = VoiceState.identity(channel: channel, note: note)
        slots[id].state = .held
        slots[id].velocity = velocity
        slots[id].order = nextOrder
        nextOrder &+= 1 // wraps only after 2^32 note-ons; order equality is harmless
    }

    /// Note-off: under a held pedal the identity parks as sustained,
    /// otherwise it leaves the stack. Returns the identity's prior state.
    mutating func noteOff(channel: UInt8, note: UInt8) -> NoteSlotState {
        let id = VoiceState.identity(channel: channel, note: note)
        let prior = slots[id].state
        guard prior != .inactive else { return prior }
        slots[id].state = sustainDown[Int(channel)] ? .sustained : .inactive
        return prior
    }

    /// All-notes-off (CC123) on one channel: every active identity there
    /// parks under the pedal or leaves, exactly like an individual note-off.
    mutating func allNotesOff(channel: UInt8) {
        for n in 0..<128 {
            let id = VoiceState.identity(channel: channel, note: UInt8(n))
            guard slots[id].state != .inactive else { continue }
            slots[id].state = sustainDown[Int(channel)] ? .sustained : .inactive
        }
    }

    /// Pedal release: every sustained identity on the channel leaves.
    mutating func releaseSustained(channel: UInt8) {
        let base = Int(channel) << 7
        for i in base..<(base + 128) where slots[i].state == .sustained {
            slots[i].state = .inactive
        }
    }

    /// Clears every identity on every channel (panic paths only).
    mutating func clearAllNotes() {
        for i in 0..<VoiceState.slotCount {
            slots[i] = NoteSlot()
        }
    }

    /// Reset All Controllers (CC121) channel state: bend to center,
    /// pedal up.
    mutating func resetControllers(channel: UInt8) {
        bends[Int(channel)] = 8192
        sustainDown[Int(channel)] = false
    }

    /// Clears every channel's bend and pedal state (unit reset only).
    mutating func resetAllControllers() {
        for c in 0..<16 {
            bends[c] = 8192
            sustainDown[c] = false
        }
    }

    // MARK: queries

    /// The most recent active identity (held or sustained), or nil when
    /// the stack is empty. This is the identity a resumed voice plays.
    func topIdentity() -> Int? {
        var best: Int?
        var bestOrder: UInt32 = 0
        for (id, slot) in slots.enumerated() where slot.state != .inactive && slot.order > bestOrder {
            best = id
            bestOrder = slot.order
        }
        return best
    }

    /// The active state of one identity.
    func state(of identity: Int) -> NoteSlotState {
        slots[identity].state
    }

    /// The stored velocity of one identity (0 when inactive).
    func velocity(of identity: Int) -> UInt8 {
        slots[identity].velocity
    }
}
