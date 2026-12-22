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

/// Encoder for the `speech-synth-nrpn-poc` pronunciation exchange (README,
/// "Pronunciation Exchange Format"): NRPN 0/0 selects the parameter, CC6
/// carries the ARPABET dictionary, CC38 the phoneme, and RPN Null ends the
/// transaction.
public enum PronunciationNRPN {
    /// Emits the six 3-byte channel voice messages for one `phoneme` under
    /// `dictionary`, in exact protocol order, on `channel` (0...15), calling
    /// `body` once per message. CC6 carries the supplied dictionary byte; the
    /// strict decoder only ever applies a stream whose dictionary is the
    /// ARPABET one (76), so a non-ARPABET dictionary yields a stream no
    /// decoder will act on. The canonical sequence: `body` is non-escaping
    /// and no Array is built, so the emission allocates nothing — suitable
    /// for render-thread MIDI output.
    public static func forEachMessage(for phoneme: Pronunciation, dictionary: UInt8, channel: UInt8,
                                      _ body: (MIDIChannelVoiceMessage) -> Void) {
        precondition(channel <= 15, "MIDI channel must be 0...15")
        precondition(dictionary <= 0x7F, "dictionary must fit a MIDI data byte")
        let status: UInt8 = 0xB0 | channel
        body(MIDIChannelVoiceMessage(status: status, controller: CC.nrpnMSB, value: 0))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.nrpnLSB, value: 0))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.dataEntryMSB, value: dictionary))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.dataEntryLSB, value: phoneme.oneLetter))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.rpnMSB, value: CC.null))
        body(MIDIChannelVoiceMessage(status: status, controller: CC.rpnLSB, value: CC.null))
    }

    /// The same six messages as `forEachMessage(for:dictionary:channel:_:)`,
    /// as an Array for ordinary callers and tests.
    public static func messages(for phoneme: Pronunciation, dictionary: UInt8,
                                channel: UInt8) -> [MIDIChannelVoiceMessage] {
        var messages: [MIDIChannelVoiceMessage] = []
        messages.reserveCapacity(6)
        forEachMessage(for: phoneme, dictionary: dictionary, channel: channel) { messages.append($0) }
        return messages
    }

    /// Emits the six 3-byte channel voice messages for one `phoneme`, in exact
    /// protocol order, on `channel` (0...15), calling `body` once per message,
    /// with the ARPABET dictionary (76) in CC6. The canonical sequence: `body`
    /// is non-escaping and no Array is built, so the emission allocates
    /// nothing — suitable for render-thread MIDI output.
    public static func forEachMessage(for phoneme: Pronunciation, channel: UInt8,
                                      _ body: (MIDIChannelVoiceMessage) -> Void) {
        forEachMessage(for: phoneme, dictionary: Pronunciation.arpabetDictionary,
                       channel: channel, body)
    }

    /// The same six messages as `forEachMessage(for:channel:_:)`, as an Array
    /// for ordinary callers and tests.
    public static func messages(for phoneme: Pronunciation, channel: UInt8) -> [MIDIChannelVoiceMessage] {
        messages(for: phoneme, dictionary: Pronunciation.arpabetDictionary, channel: channel)
    }
}

/// Stateful decoder for the pronunciation exchange.
///
/// Feed every complete 3-byte MIDI message through `consume` in stream order.
/// When a CC38 arrives while the `speech-synth-nrpn-poc` selection (CC99=0,
/// CC98=0) is active with the ARPABET dictionary (CC6=76), `consume` returns
/// the phoneme to apply at that event's sample offset; every other message
/// yields `nil`.
///
/// Non-CC messages are ignored; unrelated CCs leave state untouched; any other
/// NRPN or RPN selection deselects; the RPN Null (CC101=127, CC100=127) clears
/// the selection once both nulls have been seen, in either order — and a new
/// NRPN selection voids any in-flight Null, so stale halves from an earlier
/// transaction never terminate a later one. The decoder never decodes
/// arbitrary numeric parameter IDs. It is a plain struct with fixed-size
/// state — no classes, locks or I/O, no allocation in `consume` — safe for
/// eventual render-thread use.
public struct PronunciationDecoder: Sendable {
    /// CC99 was 0 for the selection currently being opened.
    private var nrpnMSBIsZero = false
    /// CC98=0 completed: NRPN 0/0 — the selection is ours.
    private var selectionActive = false
    /// CC6 value under the active selection; `nil` until one arrives.
    private var dictionary: UInt8?
    /// RPN Null halves seen so far (CC101=127 / CC100=127, any order).
    private var rpnNullMSBSeen = false
    private var rpnNullLSBSeen = false

    public init() {}

    /// Consumes one complete 3-byte message; returns the decoded phoneme for a
    /// valid CC38, else `nil` — including for an invalid one-letter byte or a
    /// wrong dictionary, which keep the selection alive.
    @discardableResult
    public mutating func consume(_ message: MIDIChannelVoiceMessage) -> Pronunciation? {
        guard message.isControlChange else { return nil } // notes and friends: ignored
        switch message.controller {
        case CC.nrpnMSB: // a new NRPN selection opens; prior dictionary and Null reset
            nrpnMSBIsZero = message.value == 0
            selectionActive = false
            dictionary = nil
            resetRPNNull()
        case CC.nrpnLSB: // completes the selection; only 0/0 is ours, never stale Null
            selectionActive = nrpnMSBIsZero && message.value == 0
            dictionary = nil
            resetRPNNull()
        case CC.dataEntryMSB: // dictionary, only meaningful inside our selection
            if selectionActive { dictionary = message.value }
        case CC.dataEntryLSB: // phoneme, only under selection + ARPABET dictionary
            guard selectionActive, dictionary == Pronunciation.arpabetDictionary else { return nil }
            return Pronunciation(oneLetter: message.value)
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

    /// A new NRPN selection begins: any in-flight RPN Null is void, so stale
    /// halves from an earlier transaction never terminate a later one.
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
