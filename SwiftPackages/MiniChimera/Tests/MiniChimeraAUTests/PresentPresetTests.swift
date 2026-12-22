/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AudioToolbox
import ChimeraCore
import ChimeraEngine
import XCTest

@testable import MiniChimeraAU
import MiniChimeraAU

/// The present preset is truthful: "Default"/0 only while the whole
/// patch exactly equals the factory defaults (MiniChimeraSavedState's
/// defaults); any deviation — a host SetParameter, a UI edit, an
/// incoming pronunciation NRPN, a restored non-default state — reports
/// the no-current-preset marker (-1, "Custom"). Setting PresentPreset 0
/// restores the defaults and reports Default again; the custom marker
/// written back is a no-op. FactoryPresets stays the one Default preset.
final class PresentPresetTests: XCTestCase {
    private var box: ComponentBox!

    override func setUp() {
        super.setUp()
        box = ComponentBox()
    }

    override func tearDown() {
        box = nil
        super.tearDown()
    }

    // MARK: helpers

    @discardableResult
    private func initialize(sampleRate: Float64 = 44100) -> OSStatus {
        if sampleRate != 44100 {
            var rate = sampleRate
            XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_SampleRate, kAudioUnitScope_Global, 0,
                                           &rate, UInt32(MemoryLayout<Float64>.size)), noErr)
        }
        return mc_initialize(box.impl)
    }

    @discardableResult
    private func render(_ frames: Int, sampleTime: Float64) -> OSStatus {
        let buffers = RenderBox(frameCapacity: frames)
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTime
        timestamp.mFlags = AudioTimeStampFlags.sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        return mc_render(box.impl, &flags, &timestamp, 0, UInt32(frames), buffers.list)
    }

    private func getParameter(_ id: AudioUnitParameterID) -> Float {
        var value: AudioUnitParameterValue = -1
        XCTAssertEqual(mc_getParameter(box.impl, id, kAudioUnitScope_Global, 0, &value), noErr)
        return value
    }

    /// Reads the present preset through the real dispatch; releases the
    /// +1 name the component returned.
    private func presentPreset() -> (number: Int32, name: String) {
        let result = getPropertyBuffer(kAudioUnitProperty_PresentPreset, scope: kAudioUnitScope_Global,
                                       element: 0, size: MemoryLayout<AUPreset>.size)
        XCTAssertEqual(result.status, noErr)
        let preset = result.bytes.withUnsafeBytes { $0.load(as: AUPreset.self) }
        let name = preset.presetName!.takeUnretainedValue() as String
        let number = preset.presetNumber
        preset.presetName!.release()
        return (number, name)
    }

    /// Reads the factory presets through the real dispatch; releases the
    /// +1 name.
    private func factoryPresets() -> (count: Int, number: Int32, name: String) {
        let result = getPropertyBuffer(kAudioUnitProperty_FactoryPresets, scope: kAudioUnitScope_Global,
                                       element: 0, size: MemoryLayout<AUPreset>.size)
        XCTAssertEqual(result.status, noErr)
        let preset = result.bytes.withUnsafeBytes { $0.load(as: AUPreset.self) }
        let name = preset.presetName!.takeUnretainedValue() as String
        let number = preset.presetNumber
        preset.presetName!.release()
        return (1, number, name)
    }

    private func getPropertyBuffer(_ id: AudioUnitPropertyID, scope: AudioUnitScope,
                                   element: AudioUnitElement, size: Int) -> (status: OSStatus, bytes: [UInt8]) {
        var data = [UInt8](repeating: 0, count: size)
        var ioSize = UInt32(size)
        let status = data.withUnsafeMutableBytes { raw in
            mc_getProperty(box.impl, id, scope, element, raw.baseAddress, &ioSize)
        }
        return (status, Array(data[0..<Int(ioSize)]))
    }

    @discardableResult
    private func setPreset(number: Int32, name: String = "Anything") -> OSStatus {
        var preset = AUPreset(presetNumber: number,
                              presetName: Unmanaged.passUnretained(name as CFString))
        return withUnsafePointer(to: &preset) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_PresentPreset, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<AUPreset>.size))
        }
    }

    // MARK: the truthful default

    /// A fresh component — allocated or not — reports the Default preset.
    func testFreshComponentReportsDefault() {
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
        // The one factory preset stays Default.
        let factory = factoryPresets()
        XCTAssertEqual(factory.count, 1)
        XCTAssertEqual(factory.number, 0)
        XCTAssertEqual(factory.name, "Default")
    }

    // MARK: deviations become Custom

    /// A host SetParameter deviation reports Custom; writing the default
    /// value back reports Default again (the comparison is with the
    /// actual state, not a dirty flag).
    func testHostParameterChangeBecomesCustomAndBack() {
        XCTAssertEqual(initialize(), noErr)
        let parameter = AudioUnitParameterID(CHIMERA_PARAM_PRESSURE.rawValue)
        let defaultValue = chimera_parameter_default(ChimeraParameter(rawValue: parameter))

        XCTAssertEqual(mc_setParameter(box.impl, parameter, kAudioUnitScope_Global, 0, 9.0, 0), noErr)
        XCTAssertEqual(getParameter(parameter), 9)
        XCTAssertEqual(presentPreset().number, -1, "a modified patch reports the no-current-preset marker")
        XCTAssertEqual(presentPreset().name, "Custom")

        // Writing the exact default back: the patch equals the defaults
        // again, so the preset is Default once more.
        XCTAssertEqual(mc_setParameter(box.impl, parameter, kAudioUnitScope_Global, 0,
                                       defaultValue, 0), noErr)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
    }

    /// A host pronunciation change reports Custom.
    func testPronunciationChangeBecomesCustom() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 5, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress), 5)
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(presentPreset().name, "Custom")
    }

    /// A master gain change reports Custom; restoring through the preset
    /// returns both the gain and the Default report.
    func testGainChangeBecomesCustomAndPresetRestoresIt() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.masterGainAddress,
                                       kAudioUnitScope_Global, 0, 1.5, 0), noErr)
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(setPreset(number: 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress), 1,
                       "the preset restored the gain default")
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
    }

    /// The present-preset comparison includes the pronunciation dictionary:
    /// the only accepted value IS the default, so setting it never turns
    /// the patch Custom, and a full-state restore carries it.
    func testDictionaryParameterParticipatesInThePresetComparison() {
        XCTAssertEqual(initialize(), noErr)
        // The exact supported value equals the default: still Default.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                       kAudioUnitScope_Global, 0, 76, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress), 76)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")

        // A deviation elsewhere still reports Custom; restoring the preset
        // brings the dictionary (and everything else) back.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 5, 0), noErr)
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(setPreset(number: 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress), 76,
                       "the preset restored the dictionary default")
        XCTAssertEqual(presentPreset().number, 0)
    }

    /// A saved state from before the dictionary parameter existed (no
    /// "dictionary" key) restores as the ARPABET dictionary and stays
    /// Default; a state carrying an unsupported dictionary is refused and
    /// changes nothing.
    func testClassInfoDictionaryOldAndUnsupportedStates() {
        XCTAssertEqual(initialize(), noErr)
        // An old state without the key.
        let old = MiniChimeraSavedState().dictionaryRepresentation().mutableCopy() as! NSMutableDictionary
        old.removeObject(forKey: "dictionary")
        var oldPointer = Unmanaged.passUnretained(old).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &oldPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress), 76,
                       "the missing key defaulted to the ARPABET dictionary")
        XCTAssertEqual(presentPreset().number, 0)

        // An unsupported dictionary is rejected wholesale.
        let unsupported = MiniChimeraSavedState().dictionaryRepresentation().mutableCopy() as! NSMutableDictionary
        unsupported["dictionary"] = NSNumber(value: 75)
        var unsupportedPointer = Unmanaged.passUnretained(unsupported).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &unsupportedPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, kAudioUnitErr_InvalidPropertyValue)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress), 76,
                       "a rejected state changed nothing")
        XCTAssertEqual(presentPreset().number, 0)

        // A state with the supported dictionary restores it.
        let supported = MiniChimeraSavedState().dictionaryRepresentation().mutableCopy() as! NSMutableDictionary
        supported["dictionary"] = NSNumber(value: 76)
        var supportedPointer = Unmanaged.passUnretained(supported).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &supportedPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress), 76)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
    }

    /// A UI parameter edit reports Custom (the mirror moves before any
    /// render). @MainActor: the UI paths are main-thread witnesses; the
    /// box's impl pointer is the component object itself (mc_construct's
    /// retained return).
    @MainActor
    func testUiChangeBecomesCustom() {
        XCTAssertEqual(initialize(), noErr)
        let component = Unmanaged<MiniChimeraComponent>.fromOpaque(box.impl).takeUnretainedValue()
        component.uiSetParameter(Int32(CHIMERA_PARAM_TENSION.rawValue), 0.9)
        XCTAssertEqual(getParameter(AudioUnitParameterID(CHIMERA_PARAM_TENSION.rawValue)), 0.9)
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(presentPreset().name, "Custom")

        // A UI phoneme selection deviates too (the pronunciation moved).
        component.uiSelectPhoneme("SH")
        XCTAssertEqual(presentPreset().number, -1)
    }

    /// An incoming pronunciation NRPN (the CC99/98/6/38 exchange) selects
    /// at render and the patch becomes Custom — computed from the actual
    /// state after the render applied it.
    func testIncomingNrpnChangeBecomesCustom() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(presentPreset().number, 0, "still Default before the render")
        guard let sh = Pronunciation(twoLetter: "SH") else {
            return XCTFail("SH is a catalog symbol")
        }
        let words = PronunciationNRPN.messages(for: sh, channel: 0).map {
            ump1(status: $0.status, data1: $0.controller, data2: $0.value)
        }
        withEventList(packets: [(0, words)]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), noErr)
        }
        XCTAssertEqual(render(128, sampleTime: 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress),
                       Float(sh.rawValue), "the NRPN selected SH")
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(presentPreset().name, "Custom")
    }

    // MARK: restoration computes from the actual state

    /// A full-state restore through ClassInfo reports Custom for a
    /// non-default state and Default for a default-equal one — no preset
    /// bookkeeping, the comparison answers from the actual mirror.
    func testClassInfoRestoreComputesFromActualState() {
        XCTAssertEqual(initialize(), noErr)

        // Build a modified state dictionary the way a host saves it.
        let modified = MiniChimeraSavedState().dictionaryRepresentation().mutableCopy() as! NSMutableDictionary
        var parameters = (modified["parameters"] as! NSMutableDictionary).mutableCopy() as! NSMutableDictionary
        parameters["3"] = NSNumber(value: Float(9.0)) // pressure
        modified["parameters"] = parameters
        modified["pronunciation"] = NSNumber(value: 7)

        // Apply it: the patch deviates, so Custom.
        var modifiedPointer = Unmanaged.passUnretained(modified).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &modifiedPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        XCTAssertEqual(getParameter(3), 9, "the state applied")
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(presentPreset().name, "Custom")

        // A default-equal state restores Default.
        let defaults = MiniChimeraSavedState().dictionaryRepresentation()
        var defaultsPointer = Unmanaged.passUnretained(defaults).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &defaultsPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
    }

    /// A state captured from one modified component and applied to a
    /// fresh one reports Custom there too — the marker follows the state,
    /// not the component.
    func testCapturedModifiedStateReportsCustomOnAFreshComponent() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, 4, kAudioUnitScope_Global, 0, 0.7, 0), noErr)

        // Capture through the ClassInfo GET (+1 dictionary; the take below
        // consumes it).
        var size: UInt32 = 8
        var dictionaryPointer: UnsafeMutableRawPointer?
        XCTAssertEqual(withUnsafeMutablePointer(to: &dictionaryPointer) { pointer in
            mc_getProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeMutableRawPointer(pointer), &size)
        }, noErr)
        let captured = Unmanaged<NSDictionary>.fromOpaque(dictionaryPointer!).takeRetainedValue()

        // Apply the captured state to a second, initialized component
        // through its own dispatch entry.
        let fresh = ComponentBox()
        XCTAssertEqual(mc_initialize(fresh.impl), noErr)
        var pointer = Unmanaged.passUnretained(captured).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &pointer) { raw in
            mc_setProperty(fresh.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        XCTAssertEqual(presentPreset(of: fresh).number, -1)
        XCTAssertEqual(presentPreset(of: fresh).name, "Custom")
    }

    // MARK: the marker written back

    /// The host writing the Custom marker back is a no-op: nothing
    /// restates, nothing notifies, the patch is untouched and the next
    /// GET recomputes.
    func testCustomMarkerSetIsANoOp() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 0, 9.0, 0), noErr)
        XCTAssertEqual(setPreset(number: -1, name: "Custom"), noErr)
        XCTAssertEqual(getParameter(3), 9, "the patch is untouched")
        XCTAssertEqual(presentPreset().number, -1)
        XCTAssertEqual(presentPreset().name, "Custom")
    }

    /// Any other preset number is refused.
    func testUnknownPresetNumberIsRefused() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(setPreset(number: 7), kAudioUnitErr_InvalidPropertyValue)
        XCTAssertEqual(presentPreset().number, 0, "a refused set changed nothing")
    }

    /// Setting PresentPreset 0 on a multi-parameter deviation restores
    /// every parameter and the pronunciation, and reports Default again.
    func testPresetZeroRestoresEverything() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 0, 9.0, 0), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 5, 0), noErr)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.masterGainAddress,
                                       kAudioUnitScope_Global, 0, 0.25, 0), noErr)
        XCTAssertEqual(presentPreset().number, -1)

        XCTAssertEqual(setPreset(number: 0), noErr)
        for id in 0..<AudioUnitParameterID(MiniChimeraParameterCatalog.engineParameterCount) {
            XCTAssertEqual(getParameter(id),
                           chimera_parameter_default(ChimeraParameter(rawValue: id)),
                           "parameter \(id) restored")
        }
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress), 0)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress), 1)
        XCTAssertEqual(presentPreset().number, 0)
        XCTAssertEqual(presentPreset().name, "Default")
    }

    // MARK: helpers over a second component

    private func getPropertyBuffer(_ id: AudioUnitPropertyID, scope: AudioUnitScope,
                                   element: AudioUnitElement, size: Int,
                                   of box: ComponentBox) -> (status: OSStatus, bytes: [UInt8]) {
        var data = [UInt8](repeating: 0, count: size)
        var ioSize = UInt32(size)
        let status = data.withUnsafeMutableBytes { raw in
            mc_getProperty(box.impl, id, scope, element, raw.baseAddress, &ioSize)
        }
        return (status, Array(data[0..<Int(ioSize)]))
    }

    private func presentPreset(of box: ComponentBox) -> (number: Int32, name: String) {
        let result = getPropertyBuffer(kAudioUnitProperty_PresentPreset, scope: kAudioUnitScope_Global,
                                       element: 0, size: MemoryLayout<AUPreset>.size, of: box)
        XCTAssertEqual(result.status, noErr)
        let preset = result.bytes.withUnsafeBytes { $0.load(as: AUPreset.self) }
        let name = preset.presetName!.takeUnretainedValue() as String
        let number = preset.presetNumber
        preset.presetName!.release()
        return (number, name)
    }
}
