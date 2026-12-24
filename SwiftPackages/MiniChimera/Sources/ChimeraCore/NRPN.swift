/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

/// A complete 3-byte MIDI channel voice message: `status` (channel nibble
/// included), `controller` and `value`.
public struct MIDIChannelVoiceMessage: Equatable, Sendable {
    public var status: UInt8
    public var controller: UInt8
    public var value: UInt8

    public init(status: UInt8, controller: UInt8, value: UInt8) {
        self.status = status
        self.controller = controller
        self.value = value
    }

    /// `true` when the status byte carries a Control Change (0xBn).
    public var isControlChange: Bool { status & 0xF0 == 0xB0 }
}

/// Controller numbers and the RPN Null value used by the protocol.
private enum CC {
    static let dataEntryMSB: UInt8 = 6
    static let dataEntryLSB: UInt8 = 38
    static let nrpnLSB: UInt8 = 98
    static let nrpnMSB: UInt8 = 99
    static let rpnLSB: UInt8 = 100
    static let rpnMSB: UInt8 = 101
    static let null: UInt8 = 127
}

/// Encoder for the pronunciation exchange: one NRPN parameter (0/0)
/// where CC6 selects the pronunciation dictionary and CC38 carries the
/// dictionary-local phoneme value. One emission is one complete
/// six-message transaction.
public enum PronunciationNRPN {
    /// Messages in one complete transaction (selection, dictionary,
    /// value, RPN Null pair).
    public static let transactionMessageCount = 6

    /// Emits the six 3-byte channel voice messages for one `phoneme`
    /// under `dictionary` (default: the IPA dictionary — CC38 carries
    /// the shifted raw index / `ipaValue`, not the canonical `id`), in
    /// exact protocol order, on `channel` (0...15), calling `body` once
    /// per message. One complete transaction, which applies at its CC38:
    ///
    ///   1. CC99 = 0 (NRPN MSB — parameter 0)
    ///   2. CC98 = 0 (NRPN LSB — the pronunciation selection 0/0)
    ///   3. CC6  = the dictionary ID (127 IPA, 76 ARPABET)
    ///   4. CC38 = the dictionary-local phoneme value — the selection
    ///      applies here
    ///   5. CC101 = 127 (RPN Null MSB)
    ///   6. CC100 = 127 (RPN Null LSB)
    ///
    /// The data applies at the CC38 message: the trailing RPN Null pair
    /// deselects the selection afterwards (a courtesy to the stream, not
    /// a terminator the decoder ever requires — `PronunciationDecoder`
    /// applies the data without it). `body` is non-escaping and no Array
    /// is built, so the emission allocates nothing — suitable for
    /// render-thread MIDI output. A phoneme the dictionary cannot encode
    /// is a programmer contract violation and traps.
    public static func forEachMessage(for phoneme: Pronunciation,
                                      dictionary: PronunciationDictionary = .ipa,
                                      channel: UInt8,
                                      _ body: (MIDIChannelVoiceMessage) -> Void) {
        precondition(channel <= 15, "MIDI channel must be 0...15")
        guard let value = dictionary.value(for: phoneme) else {
            preconditionFailure("the \(dictionary.name) dictionary cannot encode \(phoneme.ipa)")
        }
        let status: UInt8 = 0xB0 | channel
        // The selection applies at the transaction's CC38.
        forEachTransaction(dictionaryID: dictionary.rawValue, value: value,
                           status: status, body)
    }

    /// One complete six-message transaction (selection, dictionary,
    /// value, RPN Null pair) on the prepared `status` byte.
    private static func forEachTransaction(dictionaryID: UInt8,
                                           value: UInt8,
                                           status: UInt8,
                                           _ body: (MIDIChannelVoiceMessage) -> Void) {
        body(MIDIChannelVoiceMessage(status: status, controller: CC.nrpnMSB, value: 0))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.nrpnLSB, value: 0))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.dataEntryMSB,
                                     value: dictionaryID))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.dataEntryLSB, value: value))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.rpnMSB, value: CC.null))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.rpnLSB, value: CC.null))
    }

    /// The same six messages as `forEachMessage(for:dictionary:channel:_:)`,
    /// as an Array for ordinary callers and tests.
    public static func messages(for phoneme: Pronunciation,
                                dictionary: PronunciationDictionary = .ipa,
                                channel: UInt8) -> [MIDIChannelVoiceMessage] {
        var messages: [MIDIChannelVoiceMessage] = []
        messages.reserveCapacity(transactionMessageCount)
        forEachMessage(for: phoneme, dictionary: dictionary, channel: channel) { messages.append($0) }
        return messages
    }
}

/// Stateful decoder for the pronunciation exchange, one per MIDI channel.
///
/// Feed every complete 3-byte MIDI message of one channel's stream
/// through `consume` in stream order (the channel nibble is ignored —
/// `ChimeraAudio`'s `VoiceState` keeps 16 independent decoders, one per
/// channel, and routes each channel's CCs to its own). When a CC38
/// arrives while the 0/0 NRPN selection (CC99=0, CC98=0) is active and
/// a CC6 has been seen under that selection, `consume` returns the
/// phoneme the dictionary/CC38 pair selects; every other message yields
/// `nil`.
///
/// The CC6 (dictionary) is required before a CC38 can apply, and it
/// persists: repeated CC38s under the same selection keep applying
/// through the stored dictionary. A newer CC6 replaces the stored
/// dictionary even when its ID is unknown — the unknown dictionary's
/// CC38s are then ignored, and the selection and the stored CC6
/// survive for a later, known dictionary. A fresh 0/0 selection clears
/// any stale CC6. An unknown dictionary or an unknown CC38 value is
/// ignored the same way: no result, state retained.
///
/// Non-CC messages are ignored; unrelated CCs leave state untouched;
/// any other NRPN or RPN selection deselects; the RPN Null
/// (CC101=127, CC100=127, either order) deselects once both halves
/// have been seen — never a required terminator, data applies at its
/// own CC38 — and a new NRPN selection voids any in-flight Null, so
/// stale halves from an earlier transaction never terminate a later
/// one. The decoder never decodes arbitrary numeric parameter IDs.
/// The IPA dictionary's unused zero value (CC38 = 0) and any unknown
/// dictionary/value pair select nothing. It is a plain struct with
/// fixed-size state — no classes, locks or I/O, no allocation in
/// `consume` — safe for realtime render-thread use.
public struct PronunciationDecoder: Sendable {
    /// CC99 was 0 for the selection currently being opened.
    private var nrpnMSBIsZero = false
    /// CC98=0 completed: NRPN 0/0 — the selection is ours.
    private var selectionActive = false
    /// The raw CC6 (dictionary ID) seen under the active selection —
    /// any value, known or unknown; `nil` until one arrives, cleared by
    /// every fresh selection.
    private var dictionary: UInt8?
    /// RPN Null halves seen so far (CC101=127 / CC100=127, any order).
    private var rpnNullMSBSeen = false
    private var rpnNullLSBSeen = false

    public init() {}

    /// Consumes one complete 3-byte message; returns the decoded phoneme
    /// for a valid CC38 under the selection with a stored dictionary,
    /// else `nil` — including for a missing CC6, an unknown dictionary
    /// or an unknown value, which keep the selection and the stored CC6
    /// alive.
    @discardableResult
    public mutating func consume(_ message: MIDIChannelVoiceMessage) -> Pronunciation? {
        guard message.isControlChange else { return nil } // notes and friends: ignored
        switch message.controller {
        case CC.nrpnMSB: // a new NRPN selection opens; prior dictionary and Null reset
            nrpnMSBIsZero = message.value == 0
            selectionActive = false
            dictionary = nil
            resetRPNNull()
        case CC.nrpnLSB: // completes the selection; only 0/0 is ours, never a stale Null
            selectionActive = nrpnMSBIsZero && message.value == 0
            dictionary = nil
            resetRPNNull()
        case CC.dataEntryMSB: // the dictionary ID, meaningful inside our selection only
            if selectionActive { dictionary = message.value & 0x7F }
        case CC.dataEntryLSB: // the dictionary-local phoneme value: the selection applies here
            guard selectionActive, let rawDictionary = dictionary else { return nil }
            // An unknown dictionary ID (or an unknown value in a known
            // one) selects nothing; the selection and the stored CC6
            // survive.
            guard let knownDictionary = PronunciationDictionary(rawValue: rawDictionary),
                  let phoneme = knownDictionary.phoneme(for: message.value)
            else { return nil }
            return phoneme
        case CC.rpnMSB:
            if message.value == CC.null {
                rpnNullMSBSeen = true
                if rpnNullLSBSeen { completeRPNNull() }
            } else {
                deselect() // another RPN selection: no longer ours
            }
        case CC.rpnLSB:
            if message.value == CC.null {
                rpnNullLSBSeen = true
                if rpnNullMSBSeen { completeRPNNull() }
            } else {
                deselect()
            }
        default: break // unrelated CC: ignored, state untouched
        }
        return nil
    }

    /// RPN Null completed once both 127s were seen: the selection ends.
    private mutating func completeRPNNull() {
        deselect()
        resetRPNNull()
    }

    /// A new NRPN selection begins: any in-flight RPN Null is void, so
    /// stale halves from an earlier transaction never terminate a later
    /// one.
    private mutating func resetRPNNull() {
        rpnNullMSBSeen = false
        rpnNullLSBSeen = false
    }

    /// Some other selection took over the stream; nothing of ours survives.
    private mutating func deselect() {
        nrpnMSBIsZero = false
        selectionActive = false
        dictionary = nil
        rpnNullMSBSeen = false
        rpnNullLSBSeen = false
    }
}
