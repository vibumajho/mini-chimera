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
/// the phoneme catalog mirror from ChimeraCore).
final class MiniChimeraStateTests: XCTestCase {

    // MARK: - Parameter catalog

    /// Definitions: count, order and the exact stable addresses.
    func testDefinitionCountOrderAndAddresses() {
        XCTAssertEqual(MiniChimeraParameterCatalog.engineDefinitions.count, Int(CHIMERA_PARAM_COUNT.rawValue))
        XCTAssertEqual(MiniChimeraParameterCatalog.engineParameterCount, 29)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.count, MiniChimeraParameterCatalog.engineParameterCount + 2)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.count, 31)
        for (index, definition) in MiniChimeraParameterCatalog.engineDefinitions.enumerated() {
            XCTAssertEqual(definition.id, AudioUnitParameterID(index))
            XCTAssertEqual(MiniChimeraParameterCatalog.engineIndex(for: definition.id), index)
        }
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciationAddress, 0x8000)
        XCTAssertEqual(MiniChimeraParameterCatalog.masterGainAddress, 0x8001)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions[MiniChimeraParameterCatalog.engineParameterCount].id,
            MiniChimeraParameterCatalog.pronunciationAddress)
        XCTAssertEqual(MiniChimeraParameterCatalog.definitions.last?.id,
            MiniChimeraParameterCatalog.masterGainAddress)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: 0)?.name,
            MiniChimeraParameterCatalog.engineDefinitions[0].name)
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: MiniChimeraParameterCatalog.pronunciationAddress)?.name,
            "Pronunciation")
        XCTAssertEqual(MiniChimeraParameterCatalog.definition(id: MiniChimeraParameterCatalog.masterGainAddress)?.name,
            "Master Gain")
        XCTAssertNil(MiniChimeraParameterCatalog.engineIndex(for: MiniChimeraParameterCatalog.pronunciationAddress))
        XCTAssertNil(MiniChimeraParameterCatalog.engineIndex(for: MiniChimeraParameterCatalog.masterGainAddress))
        XCTAssertNil(MiniChimeraParameterCatalog.definition(id: 0x8002),
                     "the old pronunciation dictionary address is gone, not a parameter")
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
    /// spelling; gain linear; pronunciation indexed.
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
    }

    /// Pronunciation: the 99 IPA labels in catalog order — each
    /// canonical IPA followed by its ASCII X-SAMPA in parentheses —
    /// matching both the ChimeraCore mirror and the engine catalog;
    /// range 0...98, default row 0 (ɑ).
    func testPronunciationLabels() throws {
        let labels = MiniChimeraParameterCatalog.pronunciation.valueStrings
        XCTAssertEqual(labels?.count, 99)
        XCTAssertEqual(labels, Pronunciation.allCases.map(\.valueLabel))
        XCTAssertEqual(labels?.first, "ɑ (A)")
        XCTAssertEqual(labels?[7], "ɝ (3`)")
        XCTAssertEqual(labels?[16], "tʃ (tS)")
        XCTAssertEqual(labels?.last, "ɚ (@`)")
        let count = Int(chimera_phoneme_count())
        XCTAssertEqual(labels?.count, count)
        for index in 0..<count {
            let ipa = String(cString: try XCTUnwrap(chimera_phoneme_ipa(UInt32(index))))
            let xSampa = String(cString: try XCTUnwrap(chimera_phoneme_xsampa(UInt32(index))))
            XCTAssertEqual(labels?[index], "\(ipa) (\(xSampa))", "label at index \(index)")
        }
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.minValue, 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.maxValue, 98)
        XCTAssertEqual(MiniChimeraParameterCatalog.pronunciation.defaultValue, Float(Pronunciation.aa.rawValue),
                       "the default is an actual row")
    }

    /// The removed pronunciation dictionary address (0x8002) is not a
    /// parameter anywhere: no definition, no clamp, no default.
    func testRemovedDictionaryAddressIsUnknown() {
        XCTAssertNil(MiniChimeraParameterCatalog.definition(id: 0x8002))
        XCTAssertNil(MiniChimeraParameterCatalog.clamp(0x8002, 7.5))
        XCTAssertNil(MiniChimeraParameterCatalog.defaultValues[0x8002])
        XCTAssertFalse(MiniChimeraParameterCatalog.definitions.contains { $0.id == 0x8002 })
    }

    /// Clamp: finite values clamp into range — except the body mix,
    /// where every finite GENDER/AGE value normalizes to 0 (fixed male;
    /// their public 0...1 metadata is untouched) — non-finite values
    /// return the default, unknown addresses return nil.
    func testClamp() {
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, 0.5), 0,
                       "a finite gender value normalizes to the fixed-male 0")
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, -1), 0,
                       "a finite gender value normalizes to the fixed-male 0")
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(1, 1), 0,
                       "age normalizes exactly like gender")
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(9, 99), MiniChimeraParameterCatalog.definition(id: 9)!.maxValue)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.masterGainAddress, 5), 2)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.masterGainAddress, -5), 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationAddress, 150), 98)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationAddress, -3), 0,
                       "values below the parameter's minimum clamp to row 0")
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(MiniChimeraParameterCatalog.pronunciationAddress, -1), 0)
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(0, .nan), MiniChimeraParameterCatalog.definition(id: 0)!.defaultValue,
                       "non-finite body values keep returning the default")
        XCTAssertEqual(MiniChimeraParameterCatalog.clamp(1, .nan), MiniChimeraParameterCatalog.definition(id: 1)!.defaultValue)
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
    /// definition default, pronunciation row 0 (ɑ).
    func testDefaultState() {
        let state = MiniChimeraSavedState()
        XCTAssertEqual(state.values.count, MiniChimeraParameterCatalog.definitions.count - 1)
        XCTAssertEqual(state.values[MiniChimeraParameterCatalog.masterGainAddress], MiniChimeraParameterCatalog.defaultGain)
        XCTAssertEqual(state.pronunciation, .aa)
        // The default pronunciation is the catalog's pronunciation default.
        XCTAssertEqual(Int(state.pronunciation.rawValue),
            Int(MiniChimeraParameterCatalog.pronunciation.defaultValue))
        for definition in MiniChimeraParameterCatalog.definitions
        where definition.id != MiniChimeraParameterCatalog.pronunciationAddress {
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
        XCTAssertEqual(dictionary.count, 3)
        XCTAssertEqual((dictionary["version"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((dictionary["pronunciation"] as? NSNumber)?.intValue, 7)
        XCTAssertNil(dictionary["dictionary"], "no dictionary key exists any more")
        let parameters = dictionary["parameters"] as! [String: NSNumber]
        XCTAssertEqual(parameters.count, 30)
        XCTAssertEqual(parameters["2"]?.floatValue, 0.5)
        XCTAssertEqual(parameters["32769"]?.floatValue, 1.75)
        XCTAssertNil(parameters["32768"]) // pronunciation lives in its own key

        let restored = try MiniChimeraSavedState(dictionary: dictionary as! [AnyHashable: Any])
        XCTAssertEqual(restored, state)
        XCTAssertEqual(restored.pronunciation, .er)
        // The failable NSDictionary entry point accepts the same form.
        XCTAssertNotNil(MiniChimeraSavedState(dictionary: dictionary))
    }

    /// Version 1 states — the old 39-entry catalog format with its
    /// separate "dictionary" key — are refused wholesale: no
    /// compatibility work.
    func testVersionOneStateIsRejected() throws {
        var versionOne = canonicalDictionary()
        versionOne["version"] = NSNumber(value: 1)
        versionOne["dictionary"] = NSNumber(value: 76)
        assertThrows(.unsupportedVersion(1), from: versionOne)
        XCTAssertNil(MiniChimeraSavedState(dictionary: versionOne as NSDictionary))

        // The canonical v2 form stripped of its "dictionary" extra key
        // (the shape a v1 save would have had, modulo the version) still
        // only fails on the version.
        var stripped = canonicalDictionary()
        stripped["version"] = NSNumber(value: 1)
        assertThrows(.unsupportedVersion(1), from: stripped)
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
    /// "parameters", string and boolean parameter values, and a boolean
    /// or string pronunciation.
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
    /// range, the gain beyond 0...2, and the pronunciation beyond
    /// 0...98 or fractional.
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

        for bad: Double in [99, -1, 2.5] {
            dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: bad)
            assertThrows(.pronunciationOutOfRange(Int(bad)), from: dictionary)
        }
        // The full 0...98 catalog range loads.
        for good in [0, 39, 98] {
            dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: good)
            let restored = try MiniChimeraSavedState(dictionary: dictionary)
            XCTAssertEqual(restored.pronunciation, Pronunciation(rawValue: UInt8(good)))
        }
    }

    /// Huge integral and non-finite pronunciation values throw
    /// `pronunciationOutOfRange` instead of trapping: the Double is
    /// bounded against 0...98 before any Int conversion, and the
    /// error's associated value comes from NSNumber.intValue, which
    /// saturates. Both entry points are covered — the throwing
    /// initializer and the failable NSDictionary convenience (nil,
    /// never a crash — the host-crash regression).
    func testHugeAndNonFinitePronunciationThrowInsteadOfTrapping() {
        for hostile: Double in [1e300, -1e300, .greatestFiniteMagnitude,
                                 -.greatestFiniteMagnitude, .nan, .infinity, -.infinity] {
            var dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: hostile)
            XCTAssertThrowsError(try MiniChimeraSavedState(dictionary: dictionary)) { error in
                guard case MiniChimeraSavedStateError.pronunciationOutOfRange(_) = error else {
                    return XCTFail("expected pronunciationOutOfRange, got \(error)")
                }
            }
            XCTAssertNil(MiniChimeraSavedState(dictionary: dictionary as NSDictionary),
                         "the failable convenience returns nil, never crashes")
        }
    }

    /// Ordinary out-of-range and fractional values keep their exact
    /// truncated associated value — the reported semantics are
    /// unchanged, including the in-range fractional case.
    func testPronunciationOutOfRangeReportsTruncatedValues() throws {
        for (bad, reported) in [(99.0, 99), (-1.0, -1), (2.5, 2), (7.5, 7),
                                (98.9, 98), (-0.5, 0)] {
            var dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: bad)
            assertThrows(.pronunciationOutOfRange(reported), from: dictionary)
            XCTAssertNil(MiniChimeraSavedState(dictionary: dictionary as NSDictionary))
        }
        // The range boundary itself stays valid, end to end.
        for good: Double in [0, 39, 98] {
            var dictionary = canonicalDictionary()
            dictionary["pronunciation"] = NSNumber(value: good)
            let state = try MiniChimeraSavedState(dictionary: dictionary)
            XCTAssertEqual(state.pronunciation, Pronunciation(rawValue: UInt8(good)))
        }
    }

    /// Unknown future versions are rejected.
    func testFutureVersionRejected() {
        for future in [3, 4, -1] {
            var dictionary = canonicalDictionary()
            dictionary["version"] = NSNumber(value: future)
            assertThrows(.unsupportedVersion(future), from: dictionary)
        }
    }

    /// Extra keys are tolerated for forward compatibility: unknown
    /// top-level keys (including a stray old "dictionary" key, which the
    /// version-2 format simply does not have) and unknown entries
    /// inside "parameters".
    func testExtraKeysTolerated() throws {
        var dictionary = canonicalDictionary()
        dictionary["future"] = "anything"
        dictionary["another"] = 42
        dictionary["dictionary"] = NSNumber(value: 76) // an old stray key: ignored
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
        bad["version"] = 3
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
