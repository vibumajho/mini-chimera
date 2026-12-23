/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import AudioToolbox
import ChimeraCore
import Foundation

/// Validation failures for an untrusted saved-state dictionary. Each case
/// names exactly what was wrong; the initializers reject the whole state
/// before any value is applied.
public enum MiniChimeraSavedStateError: Error, Equatable, Sendable {
    /// A required top-level key is absent: "version", "parameters" or
    /// "pronunciation".
    case missingKey(String)
    /// A top-level value has the wrong type.
    case wrongType(key: String)
    /// `version` is not 2 (version 2 is the only version; version 1 —
    /// the pre-catalog state — and any future version are rejected
    /// without compatibility work).
    case unsupportedVersion(Int)
    /// A required parameter value is absent from "parameters".
    case missingParameter(AudioUnitParameterID)
    /// A parameter value is not a plain number (booleans are rejected).
    case parameterWrongType(AudioUnitParameterID)
    /// A parameter value is NaN or infinite.
    case parameterNotFinite(AudioUnitParameterID)
    /// A parameter value lies outside its definition's range.
    case parameterOutOfRange(AudioUnitParameterID)
    /// "pronunciation" is not a plain number (booleans are rejected).
    case pronunciationWrongType
    /// "pronunciation" is not an integer in `0...98`; the associated
    /// value reports the number's truncated integer form — saturated
    /// (NSNumber.intValue) for values beyond the integer range and for
    /// non-finite values, never a trapping conversion.
    case pronunciationOutOfRange(Int)
}

/// The component's saved state (format version 2).
///
/// `values` holds the complete float values for all 29 engine parameters
/// plus master gain, keyed by stable address (30 entries; pronunciation
/// is not part of it). `pronunciation` is the selected phoneme as a
/// ChimeraCore `Pronunciation` (raw catalog index `0...98`). Nothing
/// else persists — no held notes or pedals, no preview state, no
/// resampler phase. Values are always within their definitions' ranges:
/// every initializer and the default factory guarantee it.
///
/// The canonical `NSDictionary` form (plist-ready, see
/// `dictionaryRepresentation()`) is:
///
///   "version"       -> NSNumber(2)
///   "parameters"    -> NSDictionary, string decimal address -> NSNumber
///   "pronunciation" -> NSNumber(raw catalog index)
///
/// Loading validates everything before any value is applied: wrong types
/// (booleans never pass as numbers), non-finite values, missing values,
/// out-of-range values and unknown versions are rejected — version 1
/// states (the old 39-entry catalog with a separate "dictionary" key)
/// are refused outright, with no compatibility work. Extra keys — at the
/// top level and inside "parameters" — are tolerated for forward
/// compatibility.
public struct MiniChimeraSavedState: Sendable, Equatable {
    /// The state format version this type reads and writes.
    public static let version = 2

    /// Canonical top-level keys.
    private static let versionKey = "version"
    private static let parametersKey = "parameters"
    private static let pronunciationKey = "pronunciation"

    /// All 30 float parameter values keyed by stable address (the 29
    /// engine parameters plus master gain; pronunciation lives in its
    /// own field). Always complete and within range.
    public var values: [UInt32: Float]

    /// The selected pronunciation (raw engine phoneme catalog index
    /// `0...98`).
    public var pronunciation: Pronunciation

    /// Build a state from known-good values. The values must be complete
    /// (every address except the pronunciation), finite and within their
    /// definitions' ranges — violated programmer contracts trap here
    /// (use the dictionary initializers for untrusted input). The
    /// pronunciation is valid by its type.
    public init(values: [UInt32: Float], pronunciation: Pronunciation) {
        var validated: [UInt32: Float] = [:]
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress {
            guard let value = values[definition.id] else {
                preconditionFailure("saved state is missing parameter \(definition.id)")
            }
            precondition(value.isFinite, "saved state parameter \(definition.id) is not finite")
            precondition(value >= definition.minValue && value <= definition.maxValue,
                "saved state parameter \(definition.id) is out of range")
            validated[definition.id] = value
        }
        precondition(values.count == validated.count, "saved state carries an unknown parameter address")
        self.values = validated
        self.pronunciation = pronunciation
    }

    /// The default state: every parameter at its definition default, the
    /// pronunciation row 0 ("ɑ (A)", the catalog's pronunciation
    /// default, raw 0).
    public init() {
        var defaults: [UInt32: Float] = [:]
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress {
            defaults[definition.id] = definition.defaultValue
        }
        values = defaults
        pronunciation = .aa
    }

    /// The canonical plist-ready representation (see the type discussion).
    public func dictionaryRepresentation() -> NSDictionary {
        let parametersDictionary = NSMutableDictionary(capacity: values.count)
        for (address, value) in values {
            parametersDictionary[String(address)] = NSNumber(value: value)
        }

        let dictionary = NSMutableDictionary(capacity: 3)
        dictionary[Self.versionKey] = NSNumber(value: Self.version)
        dictionary[Self.parametersKey] = parametersDictionary
        dictionary[Self.pronunciationKey] = NSNumber(value: pronunciation.rawValue)
        return dictionary
    }

    /// Full validation of an untrusted dictionary, before any value is
    /// applied. See the type discussion for the accepted shape and the
    /// rejected cases; extra keys are tolerated.
    public init(dictionary: [AnyHashable: Any]) throws {
        // Version: must be exactly 2 (and a plain number, not a boolean).
        guard let versionValue = dictionary[Self.versionKey] as? NSNumber else {
            if dictionary[Self.versionKey] == nil { throw MiniChimeraSavedStateError.missingKey(Self.versionKey) }
            throw MiniChimeraSavedStateError.wrongType(key: Self.versionKey)
        }
        if isBooleanNumber(versionValue) { throw MiniChimeraSavedStateError.wrongType(key: Self.versionKey) }
        guard versionValue.doubleValue == Double(Self.version) else {
            throw MiniChimeraSavedStateError.unsupportedVersion(versionValue.intValue)
        }

        // Parameter values: every required address present, a plain finite
        // in-range number. Unknown entries are ignored (forward compat).
        guard let parametersValue = dictionary[Self.parametersKey] else {
            throw MiniChimeraSavedStateError.missingKey(Self.parametersKey)
        }
        guard let parametersDictionary = parametersValue as? [String: Any] else {
            throw MiniChimeraSavedStateError.wrongType(key: Self.parametersKey)
        }
        var validated: [UInt32: Float] = [:]
        validated.reserveCapacity(MiniChimeraParameterCatalog.definitions.count - 1)
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress {
            let key = String(definition.id)
            guard let raw = parametersDictionary[key] else {
                throw MiniChimeraSavedStateError.missingParameter(definition.id)
            }
            guard let number = raw as? NSNumber, !isBooleanNumber(number) else {
                throw MiniChimeraSavedStateError.parameterWrongType(definition.id)
            }
            let value = number.floatValue
            guard value.isFinite else {
                throw MiniChimeraSavedStateError.parameterNotFinite(definition.id)
            }
            guard value >= definition.minValue && value <= definition.maxValue else {
                throw MiniChimeraSavedStateError.parameterOutOfRange(definition.id)
            }
            validated[definition.id] = value
        }

        // Pronunciation: a plain integral number within 0...98. The
        // Double is bounded against the range BEFORE any Int conversion —
        // a huge integral value (1e300, the greatest finite Double) would
        // trap a direct Int(_:) conversion; the associated error value
        // comes from NSNumber.intValue, which saturates instead of
        // trapping. Non-finite values take the same nontrapping path.
        guard let pronunciationValue = dictionary[Self.pronunciationKey] as? NSNumber else {
            if dictionary[Self.pronunciationKey] == nil { throw MiniChimeraSavedStateError.missingKey(Self.pronunciationKey) }
            throw MiniChimeraSavedStateError.pronunciationWrongType
        }
        if isBooleanNumber(pronunciationValue) { throw MiniChimeraSavedStateError.pronunciationWrongType }
        let rawPronunciation = pronunciationValue.doubleValue
        guard rawPronunciation.isFinite,
              rawPronunciation >= 0,
              rawPronunciation <= Double(MiniChimeraParameterCatalog.pronunciation.maxValue),
              rawPronunciation.rounded() == rawPronunciation else {
            throw MiniChimeraSavedStateError.pronunciationOutOfRange(pronunciationValue.intValue)
        }
        let pronunciationIndex = Int(rawPronunciation)
        guard let pronunciation = Pronunciation(rawValue: UInt8(pronunciationIndex)) else {
            throw MiniChimeraSavedStateError.pronunciationOutOfRange(pronunciationIndex)
        }

        values = validated
        self.pronunciation = pronunciation
    }

    /// Failable convenience for the integration entry point (a dictionary
    /// read from a plist or another untrusted source): nil on any validation
    /// failure. Equivalent to `try? init(dictionary: [AnyHashable: Any])`.
    public init?(dictionary: NSDictionary) {
        guard let bridged = dictionary as? [AnyHashable: Any],
            let state = try? MiniChimeraSavedState(dictionary: bridged) else { return nil }
        self = state
    }
}

/// True when the number is backed by CFBoolean (a plist `<true/>`/`<false/>`)
/// — a boolean must never satisfy a numeric parameter slot, and
/// `as? NSNumber` alone would accept one.
private func isBooleanNumber(_ number: NSNumber) -> Bool {
    CFGetTypeID(number) == CFBooleanGetTypeID()
}
