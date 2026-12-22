/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 */

import AudioToolbox
import ChimeraCore
import ChimeraEngine
import XCTest

import MiniChimeraAU

/// Coverage for the MiniChimeraAU parameter catalog and saved-state
/// validation (the test target must declare MiniChimeraAU, ChimeraEngine and
/// ChimeraCore as dependencies: engine truth comes from ChimeraEngine and
/// the ARPAbet mirror from ChimeraCore).
final class MiniChimeraStateTests: XCTestCase {

    // MARK: - Parameter catalog

    /// Definitions: count, order and the exact stable addresses.
    func testDefinitionCountOrderAndAddresses() {
        XCTAssertEqual(MiniChimeraParameterCatalog.engineDefinitions.count, Int(CHIMERA_PARAM_COUNT.rawValue))
        XCTAssertEqual(MiniChimeraParameterCatalog.engineParameterCount, 29)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.count, MiniChimeraParameterCatalog.engineParameterCount + 3)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.count, 32)
        for (index, definition) in MiniChimeraParameterCatalog.engineDefinitions.enumerated() {
            XCTAssertEqual(definition.id, AudioUnitParameterID(index))
            XCTAssertEqual(MiniChimeraParameterCatalog.engineIndex(for: definition.id), index)
        }
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciationAddress, 0x8000)
        XCTAssertEqual(MiniChimeraParameterCatalog.masterGainAddress, 0x8001)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciationDictionaryAddress, 0x8002)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions[MiniChimeraParameterCatalog.engineParameterCount].id,
            MiniChimeraParameterCatalog.pronunciationAddress)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions[MiniChimeraParameterCatalog.engineParameterCount + 1].id,
            MiniChimeraParameterCatalog.masterGainAddress)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.last?.id,
            MiniChimeraParameterCatalog.pronunciationDictionaryAddress)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 0)?.name,
            MiniChimeraParameterCatalog.engineDefinitions[0].name)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: MiniChimeraParameterCatalog.pronunciationAddress)?.name,
            "Pronunciation")
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: MiniChimeraParameterCatalog.masterGainAddress)?.name,
            "Master Gain")
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: MiniChimeraParameterCatalog.pronunciationDictionaryAddress)?.name,
            "Pronunciation Dictionary")
        XCTAssertNil(MiniChimeraParameterCatalog.engineIndex(for: MiniChimeraParameterCatalog.pronunciationAddress))
        XCTAssertNil(MiniChimeraParameterCatalog.engineIndex(for: MiniChimeraParameterCatalog.masterGainAddress))
        XCTAssertNil(MiniChimeraParameterCatalog.engineIndex(for: MiniChimeraParameterCatalog.pronunciationDictionaryAddress))
        XCTAssertNil(MiniChimeraParameterCatalog.definition(id: 0x8003))
    }

    /// The 29 engine definitions mirror the engine's instance-free metadata
    /// exactly, and every default lies within its range.
    func testEngineDefinitionsMatchEngineMetadata() {
        for (index, definition) in MiniChimeraParameterCatalog.engineDefinitions.enumerated() {
            let parameter = ChimeraParameter(rawValue: ChimeraParameter.RawValue(index))
            XCTAssertEqual(definition.name, String(cString: chimera_parameter_name(parameter)))
            var minValue: Float = 0
            var maxValue: Float = 0
            chimera_parameter_range(parameter, &minValue, &maxValue)
            XCTAssertEqual(definition.minValue, minValue)
            XCTAssertEqual(definition.maxValue, maxValue)
            XCTAssertEqual(definition.defaultValue, chimera_parameter_default(parameter))
        }
        for definition in MiniChimeraParameterCatalog.definitions {
            XCTAssertGreaterThanOrEqual(definition.defaultValue, definition.minValue)
            XCTAssertLessThanOrEqual(definition.defaultValue, definition.maxValue)
        }
    }

    /// Unit mapping: gender/age dimensionless (`.generic`, the principal's
    /// call — `AudioUnitParameterUnit` has no Normalized member); "s" and
    /// "Hz" seconds/hertz; other engine units custom with the engine's own
    /// spelling; gain linear; pronunciation and dictionary indexed.
    func testUnitMapping() {
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 0)!.unit, .generic)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 1)!.unit, .generic)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 2)!.unit, .seconds)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 9)!.unit, .hertz)
        XCTAssertNil(MiniChimeraParameterCatalog.definition(id: 2)!.unitName)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 3)!.unit, .customUnit)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 3)!.unitName, "cmH2O")
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 12)!.unit, .customUnit)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 12)!.unitName, "cm")
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.unit, .indexed)
        XCTAssertEqual(MiniChimeraParameterCatalog.masterGain.unit, .linearGain)
        XCTAssertNil(MiniChimeraParameterCatalog.masterGain.unitName)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciationDictionary.unit, .indexed)
        XCTAssertNil(MiniChimeraParameterCatalog.pronunciationDictionary.unitName)
    }

    /// Pronunciation: 39 labels in catalog order, matching both the
    /// ChimeraCore mirror and the engine catalog; default "AA" (raw 0).
    func testPronunciationLabels() {
        let labels = MiniChimeraParameterCatalog.pronunciation.valueStrings
        XCTAssertEqual(labels?.count, 39)
        XCTAssertEqual(labels, Pronunciation.allCases.map(\.twoLetter))
        XCTAssertEqual(labels?.first, "AA")
        XCTAssertEqual(labels?.last, "ZH")
        let count = Int(chimera_arpabet_count())
        XCTAssertEqual(labels?.count, count)
        for index in 0..<count {
            XCTAssertEqual(labels?[index], String(cString: chimera_arpabet_symbol(UInt32(index))))
        }
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.minValue, 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.maxValue, 38)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.defaultValue, Float(Pronunciation.aa.rawValue))
    }

    /// The pronunciation dictionary parameter: name, range `0...127`,
    /// default the ARPABET dictionary (76), no value strings (only the
    /// pronunciation parameter carries strings, unchanged).
    func testPronunciationDictionaryDefinition() {
        let definition = MiniChimeraParameterCatalog.pronunciationDictionary
        XCTAssertEqual(definition.id, 0x8002)
        XCTAssertEqual(definition.name, "Pronunciation Dictionary")
        XCTAssertEqual(definition.minValue, 0)
        XCTAssertEqual(definition.maxValue, 127)
        XCTAssertEqual(definition.defaultValue, 76)
        XCTAssertEqual(definition.defaultValue, Float(Pronunciation.arpabetDictionary))
        XCTAssertNil(definition.valueStrings,
                     "only the pronunciation parameter carries value strings")
        XCTAssertEqual(MiniChimeraParameterCatalog.defaultValues[definition.id], 76)
    }

    /// Clamp: finite values clamp into range, non-finite values return the
    /// default, unknown addresses return nil.
    func testClamp() {
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, 0.5), 0.5)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, -1), MiniChimeraParameterCatalog.definition(id: 0)!.minValue)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(9, 99), MiniChimeraParameterCatalog.definition(id: 9)!.maxValue)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.masterGainAddress, 5), 2)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.masterGainAddress, -5), 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationAddress, 50), 38)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationAddress, -3), 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationDictionaryAddress, 7.5), 7.5)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationDictionaryAddress, 200), 127)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationDictionaryAddress, -3), 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, .nan), MiniChimeraParameterCatalog.definition(id: 0)!.defaultValue)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.masterGainAddress, .infinity),
            MiniChimeraParameterCatalog.defaultGain)
        XCTAssertNil(MiniChimeraParameterCatalog.clamp(0x8003, 7.5))
    }

    /// The defaults dictionary covers every parameter with its definition
    /// default, and the gain default is pinned.
    func testDefaultValuesComplete() {
        XCTAssertEqual(MiniChimeraParameterCatalog.defaultValues.count, MiniChimeraParameterCatalog.definitions.count)
        for definition in MiniChimeraParameterCatalog.definitions {
            XCTAssertEqual(MiniChimeraParameterCatalog.defaultValues[definition.id], definition.defaultValue)
        }
        XCTAssertEqual(MiniChimeraParameterCatalog.defaultGain, 1)
        XCTAssertEqual(MiniChimeraParameterCatalog.masterGain.defaultValue, MiniChimeraParameterCatalog.defaultGain)
        XCTAssertEqual(MiniChimeraParameterCatalog.defaultValues[MiniChimeraParameterCatalog.masterGainAddress],
            MiniChimeraParameterCatalog.defaultGain)
    }

    // MARK: - Saved state

    /// The default state: complete (30 float values), every value at its
    /// definition default, pronunciation "AA" (raw 0), dictionary 76.
    func testDefaultState() {
        let state = MiniChimeraSavedState()
        XCTAssertEqual(state.values.count, MiniChimeraParameterCatalog.definitions.count - 2)
        XCTAssertEqual(state.values[MiniChimeraParameterCatalog.masterGainAddress], MiniChimeraParameterCatalog.defaultGain)
        XCTAssertEqual(state.pronunciation, .aa)
        XCTAssertEqual(state.dictionary, MiniChimeraSavedState.supportedDictionary)
        XCTAssertEqual(state.dictionary, 76)
        // The default pronunciation is the catalog's pronunciation default.
        XCTAssertEqual(Int(state.pronunciation.rawValue),
            Int(MiniChimeraParameterCatalog.pronunciation.defaultValue))
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress
            && definition.id != MiniChimeraParameterCatalog.pronunciationDictionaryAddress {
            XCTAssertEqual(state.values[definition.id], definition.defaultValue)
        }
    }

    /// Canonical representation and a full roundtrip: shape, key spellings,
    /// string decimal addresses, and value equality after validation.
    func testCanonicalRoundtrip() throws {
        var state = MiniChimeraSavedState()
        state.values[2] = 0.5 // glide, within 0.002...1
        state.values[MiniChimeraParameterCatalog.masterGainAddress] = 1.75
        state.pronunciation = .er // raw catalog index 7

        let dictionary = state.dictionaryRepresentation()
        XCTAssertEqual(dictionary.count, 4)
        XCTAssertEqual((dictionary["version"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((dictionary["pronunciation"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual((dictionary["dictionary"] as? NSNumber)?.intValue, 76)
        let parameters = dictionary["parameters"] as! [String: NSNumber]
        XCTAssertEqual(parameters.count, 30)
        XCTAssertEqual(parameters["2"]?.floatValue, 0.5)
        XCTAssertEqual(parameters["32769"]?.floatValue, 1.75)
        XCTAssertNil(parameters["32768"]) // pronunciation lives in its own key
        XCTAssertNil(parameters["32770"]) // the dictionary too

        let restored = try MiniChimeraSavedState(dictionary: dictionary as! [AnyHashable: Any])
        XCTAssertEqual(restored, state)
        XCTAssertEqual(restored.pronunciation, .er)
        XCTAssertEqual(restored.dictionary, 76)
        // The failable NSDictionary entry point accepts the same form.
        XCTAssertNotNil(MiniChimeraSavedState(dictionary: dictionary))
    }

    /// A state written before the dictionary parameter existed (no
    /// "dictionary" key) is still version 1 and defaults to the ARPABET
    /// dictionary.
    func testOldStateWithoutDictionaryKeyDefaultsToARPABET() throws {
        var dictionary = canonicalDictionary()
        dictionary.removeValue(forKey: "dictionary")
        let restored = try MiniChimeraSavedState(dictionary: dictionary)
        XCTAssertEqual(restored.dictionary, 76)
        XCTAssertEqual(restored, MiniChimeraSavedState(),
                       "an old default state equals the current default state")
        // The failable entry point accepts it as well.
        XCTAssertNotNil(MiniChimeraSavedState(dictionary: dictionary as NSDictionary))

        // A modified old state keeps its values and still defaults.
        var modified = dictionary
        var parameters = try parametersDictionary(of: modified)
        parameters["5"] = NSNumber(value: Float(0.25))
        modified["parameters"] = parameters
        let restoredModified = try MiniChimeraSavedState(dictionary: modified)
        XCTAssertEqual(restoredModified.values[5], 0.25)
        XCTAssertEqual(restoredModified.dictionary, 76)
    }

    /// Missing values are rejected: each top-level key, and one parameter
    /// address inside "parameters".
    func testMissingRejections() throws {
        for key in ["version", "parameters", "pronunciation"] {
            var dictionary = canonicalDictionary()
            dictionary.removeValue(forKey: key)
            assertThrows(.missingKey(key), from: dictionary)
        }
        var dictionary = canonicalDictionary()
        var parameters = try parametersDictionary(of: dictionary)
        parameters.removeValue(forKey: "5")
        dictionary["parameters"] = parameters
        assertThrows(.missingParameter(5), from: dictionary)
    }

    /// Wrong types are rejected: a string version, a non-dictionary
    /// "parameters", string and boolean parameter values, a boolean or
    /// string pronunciation, and a boolean or string dictionary.
    func testWrongTypeRejections() throws {
        var dictionary = canonicalDictionary()
        dictionary["version"] = "one"
        assertThrows(.wrongType(key: "version"), from: dictionary)

        dictionary = canonicalDictionary()
        dictionary["parameters"] = "nope"
        assertThrows(.wrongType(key: "parameters"), from: dictionary)

        dictionary = canonicalDictionary()
        var parameters = try parametersDictionary(of: dictionary)
        parameters["0"] = "zero"
        dictionary["parameters"] = parameters
        assertThrows(.parameterWrongType(0), from: dictionary)

        dictionary = canonicalDictionary()
        parameters = try parametersDictionary(of: dictionary)
        parameters["3"] = true
        dictionary["parameters"] = parameters
        assertThrows(.parameterWrongType(3), from: dictionary)

        dictionary = canonicalDictionary()
        dictionary["pronunciation"] = "seven"
        assertThrows(.pronunciationWrongType, from: dictionary)

        dictionary = canonicalDictionary()
        dictionary["pronunciation"] = true
        assertThrows(.pronunciationWrongType, from: dictionary)

        dictionary = canonicalDictionary()
        dictionary["dictionary"] = "arpabet"
        assertThrows(.dictionaryWrongType, from: dictionary)

        dictionary = canonicalDictionary()
        dictionary["dictionary"] = true
        assertThrows(.dictionaryWrongType, from: dictionary)
    }

    /// Non-finite parameter values (NaN, both infinities) are rejected.
    func testNonFiniteRejections() throws {
        for bad: Float in [.nan, .infinity, -.infinity] {
            var dictionary = canonicalDictionary()
            var parameters = try parametersDictionary(of: dictionary)
            parameters["0"] = NSNumber(value: bad)
            dictionary["parameters"] = parameters
            assertThrows(.parameterNotFinite(0), from: dictionary)
        }
        var dictionary = canonicalDictionary()
        var parameters = try parametersDictionary(of: dictionary)
        parameters["32769"] = NSNumber(value: Float.infinity)
        dictionary["parameters"] = parameters
        assertThrows(.parameterNotFinite(32769), from: dictionary)
    }

    /// Out-of-range values are rejected: an engine parameter beyond its
    /// range, the gain beyond 0...2, the pronunciation beyond 0...38 or
    /// fractional, the dictionary beyond 0...127 or fractional.
    func testOutOfRangeRejections() throws {
        var dictionary = canonicalDictionary()
        var parameters = try parametersDictionary(of: dictionary)
        parameters["0"] = NSNumber(value: 1.5) // gender is 0...1
        dictionary["parameters"] = parameters
        assertThrows(.parameterOutOfRange(0), from: dictionary)

        dictionary = canonicalDictionary()
        parameters = try parametersDictionary(of: dictionary)
        parameters["32769"] = NSNumber(value: 2.5) // gain is 0...2
        dictionary["parameters"] = parameters
        assertThrows(.parameterOutOfRange(32769), from: dictionary)

        for bad: Double in [39, -1, 2.5] {
            dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: bad)
            assertThrows(.pronunciationOutOfRange(Int(bad)), from: dictionary)
        }

        for bad: Double in [-1, 128, 1000, 76.5, -0.5] {
            dictionary = canonicalDictionary()
            dictionary["dictionary"] = NSNumber(value: bad)
            assertThrows(.dictionaryOutOfRange(Int(bad)), from: dictionary)
        }
    }

    /// A whole dictionary within 0...127 that is not the supported ARPABET
    /// one is rejected as unsupported — never treated as ARPABET.
    func testUnsupportedDictionaryRejections() throws {
        for bad in [0, 1, 75, 77, 100, 127] {
            var dictionary = canonicalDictionary()
            dictionary["dictionary"] = NSNumber(value: bad)
            assertThrows(.dictionaryUnsupported(bad), from: dictionary)
        }
        // The supported value loads.
        var dictionary = canonicalDictionary()
        dictionary["dictionary"] = NSNumber(value: 76)
        XCTAssertEqual(try MiniChimeraSavedState(dictionary: dictionary).dictionary, 76)
    }

    /// Non-finite dictionary values are rejected.
    func testNonFiniteDictionaryRejections() throws {
        for bad: Double in [.nan, .infinity, -.infinity] {
            var dictionary = canonicalDictionary()
            dictionary["dictionary"] = NSNumber(value: bad)
            assertThrows(.dictionaryOutOfRange(NSNumber(value: bad).intValue), from: dictionary)
        }
    }

    /// Unknown future versions are rejected.
    func testFutureVersionRejected() {
        for future in [2, 3, -1] {
            var dictionary = canonicalDictionary()
            dictionary["version"] = NSNumber(value: future)
            assertThrows(.unsupportedVersion(future), from: dictionary)
        }
    }

    /// Extra keys are tolerated for forward compatibility: unknown
    /// top-level keys and unknown entries inside "parameters".
    func testExtraKeysTolerated() throws {
        var dictionary = canonicalDictionary()
        dictionary["future"] = "anything"
        dictionary["another"] = 42
        var parameters = try parametersDictionary(of: dictionary)
        parameters["9999"] = NSNumber(value: 0) // unknown address
        parameters["not-an-address"] = "ignored"
        dictionary["parameters"] = parameters
        XCTAssertEqual(try MiniChimeraSavedState(dictionary: dictionary), MiniChimeraSavedState())
    }

    /// The failable NSDictionary initializer accepts the canonical form and
    /// rejects an invalid one.
    func testFailableInitializer() {
        let good = MiniChimeraSavedState().dictionaryRepresentation()
        XCTAssertNotNil(MiniChimeraSavedState(dictionary: good))
        let bad = good.mutableCopy() as! NSMutableDictionary
        bad["version"] = 2
        XCTAssertNil(MiniChimeraSavedState(dictionary: bad))
    }

    // MARK: - Helpers

    /// The canonical representation of the default state, as the component
    /// would read it back.
    private func canonicalDictionary() -> [AnyHashable: Any] {
        MiniChimeraSavedState().dictionaryRepresentation() as! [AnyHashable: Any]
    }

    /// The "parameters" entry of a canonical dictionary, as a mutable
    /// string-keyed dictionary.
    private func parametersDictionary(of dictionary: [AnyHashable: Any]) throws -> [String: Any] {
        try XCTUnwrap(dictionary["parameters"] as? [String: Any])
    }

    /// Asserts that validating `dictionary` throws exactly `expected`.
    private func assertThrows(
        _ expected: MiniChimeraSavedStateError,
        from dictionary: [AnyHashable: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try MiniChimeraSavedState(dictionary: dictionary), file: file, line: line) { error in
            XCTAssertEqual(error as? MiniChimeraSavedStateError, expected, file: file, line: line)
        }
    }
}
