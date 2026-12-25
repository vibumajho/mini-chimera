/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import AudioToolbox
import ChimeraCore
import ChimeraEngine
import Foundation

/// AUv2 parameter metadata for the mini-chimera component: the stable
/// parameter addresses, their definitions, defaults and range helpers.
///
/// Everything is built once from the engine's instance-free metadata
/// (`chimera_parameter_name/unit/range/default`) and the ChimeraCore
/// `Pronunciation` catalog mirror — no engine instance is created and no
/// state is held beyond the built tables. All names, addresses and ranges
/// are stable across releases.
public enum MiniChimeraParameterCatalog {

    // MARK: Stable addresses

    /// Engine parameters keep their `ChimeraParameter` index as the AU
    /// address: `0 ... CHIMERA_PARAM_COUNT - 1` (29).
    public static let engineParameterCount: Int = Int(CHIMERA_PARAM_COUNT.rawValue)

    /// Pronunciation: indexed over the 99 `Pronunciation` catalog rows
    /// (raw indices `0...98`), each labeled with its canonical IPA
    /// followed by its ASCII X-SAMPA in parentheses.
    public static let pronunciationAddress: AudioUnitParameterID = 0x8000

    /// Master output gain: linear `0...2`, default `defaultGain` (1).
    public static let masterGainAddress: AudioUnitParameterID = 0x8001

    /// The master gain default.
    public static let defaultGain: Float = 1

    // MARK: Definition

    /// One AU parameter definition: pure metadata, safe to share anywhere.
    public struct Definition: Sendable, Equatable {
        /// Stable parameter address.
        public let id: AudioUnitParameterID
        /// Parameter display name (the engine's own spelling; stable).
        public let name: String
        public let minValue: Float
        public let maxValue: Float
        public let defaultValue: Float
        public let unit: AudioUnitParameterUnit
        /// Custom unit display name for `.customUnit` parameters (the
        /// engine's own unit spelling, e.g. "cmH2O"); nil for standard units.
        public let unitName: String?
        /// Value labels for `.indexed` parameters (pronunciation only).
        public let valueStrings: [String]?

        public init(
            id: AudioUnitParameterID,
            name: String,
            minValue: Float,
            maxValue: Float,
            defaultValue: Float,
            unit: AudioUnitParameterUnit,
            unitName: String?,
            valueStrings: [String]?
        ) {
            self.id = id
            self.name = name
            self.minValue = minValue
            self.maxValue = maxValue
            self.defaultValue = defaultValue
            self.unit = unit
            self.unitName = unitName
            self.valueStrings = valueStrings
        }
    }

    // MARK: Definitions

    /// The 29 engine parameters, ordered by engine `ChimeraParameter` index
    /// (the order is the address order `0...28`); equal to
    /// `definitions[0..<engineParameterCount]`.
    public static let engineDefinitions: [Definition] = makeEngineDefinitions()

    /// The pronunciation parameter (`0x8000`): indexed `0...98`, default
    /// 0 (row 0, "ɑ (A)"), with the 99 IPA (X-SAMPA) labels as the value
    /// strings of the rows.
    public static let pronunciation: Definition = makePronunciationDefinition()

    /// The master gain parameter (`0x8001`): linear `0...2`,
    /// default `defaultGain`.
    public static let masterGain: Definition = Definition(
        id: masterGainAddress,
        name: "Master Gain",
        minValue: 0,
        maxValue: 2,
        defaultValue: defaultGain,
        unit: .linearGain,
        unitName: nil,
        valueStrings: nil
    )

    /// Every parameter (31): the engine parameters in index order, then
    /// pronunciation, then master gain (stable-address order).
    ///
    /// The order itself carries no Logic-specific trick: host MPE/MIDI
    /// Mono Mode UI is kept off through the component's explicit
    /// `kAudioUnitProperty_SupportsMPE` metadata (0 — this monophonic
    /// unit does not support MPE; see MiniChimeraComponent's property
    /// handling), not through parameter placement.
    public static let definitions: [Definition] =
        engineDefinitions + [pronunciation, masterGain]

    /// The default value of every parameter, keyed by address (31
    /// entries).
    public static let defaultValues: [AudioUnitParameterID: Float] = {
        var values: [AudioUnitParameterID: Float] = [:]
        for definition in definitions { values[definition.id] = definition.defaultValue }
        return values
    }()

    // MARK: Helpers

    /// The definition for a stable address; nil for unknown addresses.
    public static func definition(id: AudioUnitParameterID) -> Definition? {
        if let index = engineIndex(for: id) { return engineDefinitions[index] }
        if id == pronunciationAddress { return pronunciation }
        if id == masterGainAddress { return masterGain }
        return nil
    }

    /// The engine `ChimeraParameter` index for an engine-parameter
    /// address; nil for pronunciation, master gain and unknown
    /// addresses.
    public static func engineIndex(for id: AudioUnitParameterID) -> Int? {
        guard id < AudioUnitParameterID(engineParameterCount) else { return nil }
        return Int(id)
    }

    /// Clamp `value` for the parameter at `id`: finite values clamp into the
    /// parameter's range; non-finite values return the parameter's default;
    /// nil for an unknown address. The body mix is fixed male: every finite
    /// GENDER/AGE value normalizes to 0 (their public 0...1 metadata is
    /// untouched); non-finite body values keep returning the default.
    public static func clamp(_ id: AudioUnitParameterID, _ value: Float) -> Float? {
        guard let definition = definition(id: id) else { return nil }
        guard value.isFinite else { return definition.defaultValue }
        if id == AudioUnitParameterID(CHIMERA_PARAM_GENDER.rawValue)
            || id == AudioUnitParameterID(CHIMERA_PARAM_AGE.rawValue) {
            return 0
        }
        return min(max(value, definition.minValue), definition.maxValue)
    }

    // MARK: Private builders (instance-free engine metadata only)

    private static func makeEngineDefinitions() -> [Definition] {
        var definitions: [Definition] = []
        definitions.reserveCapacity(engineParameterCount)
        for index in 0..<engineParameterCount {
            let parameter = ChimeraParameter(rawValue: ChimeraParameter.RawValue(index))
            guard let nameC = chimera_parameter_name(parameter),
                let unitC = chimera_parameter_unit(parameter)
            else {
                preconditionFailure("ChimeraEngine parameter metadata contract violated at index \(index)")
            }
            var minValue: Float = 0
            var maxValue: Float = 0
            chimera_parameter_range(parameter, &minValue, &maxValue)
            let (unit, unitName) = audioUnit(forEngineIndex: index, engineUnit: String(cString: unitC))
            definitions.append(
                Definition(
                    id: AudioUnitParameterID(index),
                    name: String(cString: nameC),
                    minValue: minValue,
                    maxValue: maxValue,
                    defaultValue: chimera_parameter_default(parameter),
                    unit: unit,
                    unitName: unitName,
                    valueStrings: nil
                ))
        }
        return definitions
    }

    private static func makePronunciationDefinition() -> Definition {
        // The AU's native pronunciation labels: for the rows 0...98, the
        // canonical Unicode IPA followed by the ASCII X-SAMPA in
        // parentheses, e.g. "ɑ (A)", "tʃ (tS)", "ɚ (@`)" — hosts render
        // these with their own fonts.
        let labels = Pronunciation.allCases.map(\.valueLabel)
        return Definition(
            id: pronunciationAddress,
            name: "Pronunciation",
            minValue: 0,
            maxValue: Float(Pronunciation.allCases.count - 1),
            defaultValue: Float(Pronunciation.aa.rawValue),
            unit: .indexed,
            unitName: nil,
            valueStrings: labels
        )
    }

    /// AU unit for an engine parameter: gender/age are dimensionless `0...1`
    /// blend controls (`.generic`; `AudioUnitParameterUnit` has no
    /// "Normalized" member, so the principal picked `.generic`) — their
    /// public metadata is kept unchanged even though the body mix itself
    /// is fixed male (every accepted value normalizes to 0); the
    /// engine's "s" and "Hz" map to seconds/hertz; any other non-empty engine
    /// unit becomes a custom unit carrying the engine's own spelling
    /// ("cmH2O", "cents", "cm"); the empty unit maps to `.generic`.
    private static func audioUnit(forEngineIndex index: Int, engineUnit: String) -> (unit: AudioUnitParameterUnit, unitName: String?) {
        if index == Int(CHIMERA_PARAM_GENDER.rawValue) || index == Int(CHIMERA_PARAM_AGE.rawValue) {
            return (.generic, nil)
        }
        switch engineUnit {
        case "s": return (.seconds, nil)
        case "Hz": return (.hertz, nil)
        case "": return (.generic, nil)
        default: return (.customUnit, engineUnit)
        }
    }
}
