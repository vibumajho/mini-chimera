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
    /// `version` is not 1 (version 1 is the only version; future versions are
    /// rejected until this type learns them).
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
    /// "pronunciation" is not an integer in `0...38`; the associated value
    /// reports the number's truncated integer form.
    case pronunciationOutOfRange(Int)
    /// "dictionary" is not a plain number (booleans are rejected).
    case dictionaryWrongType
    /// "dictionary" is not an integer in `0...127`; the associated value
    /// reports the number's truncated integer form (NaN and infinities
    /// included).
    case dictionaryOutOfRange(Int)
    /// "dictionary" is a whole number in `0...127` but not a supported
    /// dictionary: only the ARPABET dictionary (76) exists, and any other
    /// dictionary ID is rejected, never treated as ARPABET.
    case dictionaryUnsupported(Int)
}

/// The component's saved state (format version 1).
///
/// `values` holds the complete float values for all 29 engine parameters
/// plus master gain, keyed by stable address (30 entries; pronunciation
/// and dictionary are not part of it). `pronunciation` is the selected
/// ARPAbet phoneme as a ChimeraCore `Pronunciation` (raw catalog index
/// `0...38`). `dictionary` is the selected pronunciation dictionary byte;
/// only the ARPABET dictionary (76) is supported. Nothing else persists —
/// no held notes or pedals, no preview state, no resampler phase. Values
/// are always within their definitions' ranges: every initializer and the
/// default factory guarantee it.
///
/// The canonical `NSDictionary` form (plist-ready, see
/// `dictionaryRepresentation()`) is:
///
///   "version"       -> NSNumber(1)
///   "parameters"    -> NSDictionary, string decimal address -> NSNumber
///   "pronunciation" -> NSNumber(raw catalog index)
///   "dictionary"    -> NSNumber(dictionary byte)
///
/// Loading validates everything before any value is applied: wrong types
/// (booleans never pass as numbers), non-finite values, missing values,
/// out-of-range values, unsupported dictionaries and unknown future
/// versions are rejected. The "dictionary" key may be absent in a state
/// written before the parameter existed: it then defaults to the ARPABET
/// dictionary (still version 1). Extra keys — at the top level and inside
/// "parameters" — are tolerated for forward compatibility.
public struct MiniChimeraSavedState: Sendable, Equatable {
    /// The state format version this type reads and writes.
    public static let version = 1

    /// Canonical top-level keys.
    private static let versionKey = "version"
    private static let parametersKey = "parameters"
    private static let pronunciationKey = "pronunciation"
    private static let dictionaryKey = "dictionary"

    /// All 30 float parameter values keyed by stable address (the 29 engine
    /// parameters plus master gain; pronunciation and dictionary live in
    /// their own fields). Always complete and within range.
    public var values: [UInt32: Float]

    /// The selected pronunciation (raw engine ARPAbet catalog index
    /// `0...38`).
    public var pronunciation: Pronunciation

    /// The selected pronunciation dictionary byte. Only the ARPABET
    /// dictionary (76) is supported; every initializer guarantees it.
    public var dictionary: UInt8

    /// The dictionary byte a full state always carries while only one
    /// dictionary exists.
    public static let supportedDictionary: UInt8 = Pronunciation.arpabetDictionary

    /// Build a state from known-good values. The values must be complete
    /// (every address except the pronunciation and the dictionary), finite
    /// and within their definitions' ranges — violated programmer
    /// contracts trap here (use the dictionary initializers for untrusted
    /// input). The pronunciation is valid by its type; the dictionary must
    /// be the supported one.
    public init(values: [UInt32: Float], pronunciation: Pronunciation,
                dictionary: UInt8 = MiniChimeraSavedState.supportedDictionary) {
        precondition(dictionary == MiniChimeraSavedState.supportedDictionary,
                     "only the ARPABET dictionary (76) is supported")
        var validated: [UInt32: Float] = [:]
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress
            && definition.id != MiniChimeraParameterCatalog.pronunciationDictionaryAddress {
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
        self.dictionary = dictionary
    }

    /// The default state: every parameter at its definition default, the
    /// pronunciation "AA" (the catalog's pronunciation default, raw 0) and
    /// the ARPABET dictionary.
    public init() {
        var defaults: [UInt32: Float] = [:]
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress
            && definition.id != MiniChimeraParameterCatalog.pronunciationDictionaryAddress {
            defaults[definition.id] = definition.defaultValue
        }
        values = defaults
        pronunciation = .aa
        dictionary = Self.supportedDictionary
    }

    /// The canonical plist-ready representation (see the type discussion).
    public func dictionaryRepresentation() -> NSDictionary {
        let parametersDictionary = NSMutableDictionary(capacity: values.count)
        for (address, value) in values {
            parametersDictionary[String(address)] = NSNumber(value: value)
        }

        let dictionary = NSMutableDictionary(capacity: 4)
        dictionary[Self.versionKey] = NSNumber(value: Self.version)
        dictionary[Self.parametersKey] = parametersDictionary
        dictionary[Self.pronunciationKey] = NSNumber(value: pronunciation.rawValue)
        dictionary[Self.dictionaryKey] = NSNumber(value: self.dictionary)
        return dictionary
    }

    /// Full validation of an untrusted dictionary, before any value is
    /// applied. See the type discussion for the accepted shape and the
    /// rejected cases; extra keys are tolerated.
    public init(dictionary: [AnyHashable: Any]) throws {
        // Version: must be exactly 1 (and a plain number, not a boolean).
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
        validated.reserveCapacity(MiniChimeraParameterCatalog.definitions.count - 2)
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress
            && definition.id != MiniChimeraParameterCatalog.pronunciationDictionaryAddress {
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

        // Pronunciation: a plain integral number within 0...38.
        guard let pronunciationValue = dictionary[Self.pronunciationKey] as? NSNumber else {
            if dictionary[Self.pronunciationKey] == nil { throw MiniChimeraSavedStateError.missingKey(Self.pronunciationKey) }
            throw MiniChimeraSavedStateError.pronunciationWrongType
        }
        if isBooleanNumber(pronunciationValue) { throw MiniChimeraSavedStateError.pronunciationWrongType }
        let rawPronunciation = pronunciationValue.doubleValue
        guard rawPronunciation.isFinite else {
            throw MiniChimeraSavedStateError.pronunciationOutOfRange(pronunciationValue.intValue)
        }
        guard rawPronunciation.rounded() == rawPronunciation else {
            throw MiniChimeraSavedStateError.pronunciationOutOfRange(Int(rawPronunciation))
        }
        let pronunciationIndex = Int(rawPronunciation)
        guard pronunciationIndex >= 0,
            Float(pronunciationIndex) <= MiniChimeraParameterCatalog.pronunciation.maxValue,
            let pronunciation = Pronunciation(rawValue: UInt8(pronunciationIndex))
        else {
            throw MiniChimeraSavedStateError.pronunciationOutOfRange(pronunciationIndex)
        }

        // Dictionary: absent in states written before the parameter
        // existed (it then defaults to the ARPABET dictionary); present,
        // it must be a plain integral number within 0...127 — and only
        // the ARPABET dictionary is supported, so any other whole
        // dictionary ID is rejected, never treated as ARPABET.
        var dictionaryByte = MiniChimeraSavedState.supportedDictionary
        if let dictionaryValue = dictionary[Self.dictionaryKey] {
            guard let number = dictionaryValue as? NSNumber else {
                throw MiniChimeraSavedStateError.dictionaryWrongType
            }
            if isBooleanNumber(number) { throw MiniChimeraSavedStateError.dictionaryWrongType }
            let rawDictionary = number.doubleValue
            guard rawDictionary.isFinite else {
                throw MiniChimeraSavedStateError.dictionaryOutOfRange(number.intValue)
            }
            guard rawDictionary.rounded() == rawDictionary else {
                throw MiniChimeraSavedStateError.dictionaryOutOfRange(Int(rawDictionary))
            }
            let dictionaryIndex = Int(rawDictionary)
            guard dictionaryIndex >= 0, dictionaryIndex <= 127 else {
                throw MiniChimeraSavedStateError.dictionaryOutOfRange(dictionaryIndex)
            }
            guard dictionaryIndex == Int(MiniChimeraSavedState.supportedDictionary) else {
                throw MiniChimeraSavedStateError.dictionaryUnsupported(dictionaryIndex)
            }
            dictionaryByte = MiniChimeraSavedState.supportedDictionary
        }

        values = validated
        self.pronunciation = pronunciation
        self.dictionary = dictionaryByte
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
