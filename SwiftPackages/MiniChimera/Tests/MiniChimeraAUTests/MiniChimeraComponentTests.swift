/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Component tests driven directly through the mc_* callbacks with a
 * harmless fake instance pointer: no AudioComponent infrastructure, no
 * host notifications (no paths that call AUParameterListenerNotify), no
 * visible UI.
 */

import AudioToolbox
@testable import MiniChimeraAU
import ChimeraCore
import ChimeraEngine
import XCTest

/// One constructed component with its fake host pointers.
final class ComponentBox {
    let impl: UnsafeMutableRawPointer
    private let fakeSelf: UnsafeMutableRawPointer
    private let fakeInstanceStorage: UnsafeMutableRawPointer
    let fakeInstance: AudioComponentInstance

    init() {
        fakeSelf = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        fakeInstanceStorage = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        memset(fakeInstanceStorage, 0, 64)
        fakeInstance = AudioComponentInstance(bitPattern: UInt(bitPattern: fakeInstanceStorage))!
        impl = mc_construct(fakeSelf, fakeInstance)!
    }

    deinit {
        mc_destruct(impl)
        fakeSelf.deallocate()
        fakeInstanceStorage.deallocate()
    }
}

/// A two-plane noninterleaved Float32 render buffer.
final class RenderBox {
    let list: UnsafeMutablePointer<AudioBufferList>
    let raw: UnsafeMutableRawPointer
    let frameCapacity: Int

    init(frameCapacity: Int, channels: Int = 2) {
        self.frameCapacity = frameCapacity
        let bytes = MemoryLayout<AudioBufferList>.stride + (channels - 1) * MemoryLayout<AudioBuffer>.stride
        raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioBufferList>.alignment)
        list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let view = UnsafeMutableAudioBufferListPointer(list)
        list.pointee.mNumberBuffers = UInt32(channels)
        for index in 0..<channels {
            view[index].mNumberChannels = 1
            view[index].mDataByteSize = UInt32(frameCapacity * MemoryLayout<Float>.stride)
            view[index].mData = UnsafeMutableRawPointer.allocate(byteCount: frameCapacity * MemoryLayout<Float>.stride,
                                                                 alignment: MemoryLayout<Float>.alignment)
        }
    }

    deinit {
        let view = UnsafeMutableAudioBufferListPointer(list)
        for index in 0..<Int(list.pointee.mNumberBuffers) where view[index].mData != nil {
            view[index].mData!.deallocate()
        }
        raw.deallocate()
    }

    func fill(_ value: Float) {
        let view = UnsafeMutableAudioBufferListPointer(list)
        for index in 0..<Int(list.pointee.mNumberBuffers) {
            view[index].mData?.assumingMemoryBound(to: Float.self).update(repeating: value, count: frameCapacity)
        }
    }

    func plane(_ index: Int) -> [Float] {
        let view = UnsafeMutableAudioBufferListPointer(list)
        guard index < Int(list.pointee.mNumberBuffers), let data = view[index].mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: frameCapacity))
    }
}

final class MiniChimeraComponentTests: XCTestCase {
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

    private func initialize(sampleRate: Float64 = 44100) -> OSStatus {
        if sampleRate != 44100 {
            var rate = sampleRate
            XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_SampleRate, kAudioUnitScope_Global, 0,
                                           &rate, UInt32(MemoryLayout<Float64>.size)), noErr)
        }
        return mc_initialize(box.impl)
    }

    @discardableResult
    private func render(frames: Int, into buffers: RenderBox, sampleTime: Float64 = 0) -> OSStatus {
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTime
        timestamp.mFlags = AudioTimeStampFlags.sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        return mc_render(box.impl, &flags, &timestamp, 0, UInt32(frames), buffers.list)
    }

    private func getParameter(_ id: AudioUnitParameterID) -> (status: OSStatus, value: Float) {
        var value: AudioUnitParameterValue = -1
        let status = mc_getParameter(box.impl, id, kAudioUnitScope_Global, 0, &value)
        return (status, value)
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

    private func maxAbs(_ samples: [Float], _ range: Range<Int>) -> Float {
        range.filter { $0 < samples.count }.reduce(Float(0)) { max($0, abs(samples[$1])) }
    }

    private func rms(_ samples: [Float], _ range: Range<Int>) -> Double {
        var total = 0.0
        var count = 0
        for i in range where i < samples.count {
            total += Double(samples[i]) * Double(samples[i])
            count += 1
        }
        return count > 0 ? (total / Double(count)).squareRoot() : 0
    }

    // MARK: lifecycle

    func testConstructInitializeUninitializeLifecycle() {
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_uninitialize(box.impl), noErr)
        XCTAssertEqual(mc_uninitialize(box.impl), noErr, "uninitialize is idempotent")
        // Re-initialize on the same stable engine object.
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(mc_reset(box.impl, kAudioUnitScope_Global, 0), noErr)
        XCTAssertEqual(mc_reset(box.impl, kAudioUnitScope_Output, 0), kAudioUnitErr_InvalidScope)
    }

    // MARK: parameters

    func testInitializedDefaultsThroughGetParameter() {
        XCTAssertEqual(initialize(), noErr)
        for id in 0..<AudioUnitParameterID(MiniChimeraParameterCatalog.engineParameterCount) {
            let result = getParameter(id)
            XCTAssertEqual(result.status, noErr, "parameter \(id)")
            XCTAssertEqual(result.value, chimera_parameter_default(ChimeraParameter(rawValue: id)),
                           accuracy: 0, "parameter \(id) default")
        }
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 1)
        // The removed dictionary address (0x8002) is an unknown parameter.
        var scratch: AudioUnitParameterValue = 0
        XCTAssertEqual(mc_getParameter(box.impl, 99_999, kAudioUnitScope_Global, 0, &scratch),
                       kAudioUnitErr_InvalidParameter)
        XCTAssertEqual(mc_getParameter(box.impl, 0x8002, kAudioUnitScope_Global, 0, &scratch),
                       kAudioUnitErr_InvalidParameter,
                       "the old dictionary address reads as unknown")
        XCTAssertEqual(mc_getParameter(box.impl, 0, kAudioUnitScope_Output, 0, &scratch),
                       kAudioUnitErr_InvalidScope)
        XCTAssertEqual(mc_getParameter(box.impl, 0, kAudioUnitScope_Global, 1, &scratch),
                       kAudioUnitErr_InvalidScope)
    }

    func testParameterList() {
        var size: UInt32 = 0
        var writable = DarwinBoolean(false)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0,
                                           &size, &writable), noErr)
        XCTAssertEqual(size, UInt32(MiniChimeraParameterCatalog.definitions.count * 4))
        XCTAssertFalse(writable.boolValue)
        let list = getPropertyBuffer(kAudioUnitProperty_ParameterList, scope: kAudioUnitScope_Global,
                                      element: 0, size: Int(size))
        XCTAssertEqual(list.status, noErr)
        let ids = list.bytes.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: AudioUnitParameterID.self))
        }
        XCTAssertEqual(ids, MiniChimeraParameterCatalog.definitions.map(\.id))
    }

    func testParameterInfoForEveryDefinition() {
        for definition in MiniChimeraParameterCatalog.definitions {
            var size: UInt32 = 0
            var writable = DarwinBoolean(true)
            XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global,
                                              definition.id, &size, &writable), noErr, definition.name)
            XCTAssertEqual(size, UInt32(MemoryLayout<AudioUnitParameterInfo>.size))
            XCTAssertFalse(writable.boolValue)
            let infoResult = getPropertyBuffer(kAudioUnitProperty_ParameterInfo, scope: kAudioUnitScope_Global,
                                               element: definition.id, size: Int(size))
            XCTAssertEqual(infoResult.status, noErr, definition.name)
            guard infoResult.status == noErr else { continue }
            let info = infoResult.bytes.withUnsafeBytes { $0.load(as: AudioUnitParameterInfo.self) }
            XCTAssertEqual(info.minValue, definition.minValue, definition.name)
            XCTAssertEqual(info.maxValue, definition.maxValue, definition.name)
            XCTAssertEqual(info.defaultValue, definition.defaultValue, definition.name)
            // The +1 CF name carries the release flag; the test is the
            // host here and releases it.
            XCTAssertEqual(info.flags.contains(.flag_HasCFNameString), true, definition.name)
            XCTAssertEqual(info.flags.contains(.flag_CFNameRelease), true, definition.name)
            let name = info.cfNameString!.takeUnretainedValue() as String
            XCTAssertEqual(name, definition.name, definition.name)
            info.cfNameString!.release()
            info.unitName?.release()
        }
        // Unknown parameter and bad scope are refused.
        var size: UInt32 = 0
        var writable = DarwinBoolean(false)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global,
                                          99_999, &size, &writable), kAudioUnitErr_InvalidParameter)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Output,
                                          0, &size, &writable), kAudioUnitErr_InvalidScope)
    }

    func testParameterValueStringsForPronunciation() {
        let result = getPropertyBuffer(kAudioUnitProperty_ParameterValueStrings, scope: kAudioUnitScope_Global,
                                       element: MiniChimeraParameterCatalog.pronunciationAddress, size: 8)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(result.bytes.count, 8)
        // The test is the host: adopt the +1 array; ARC releases it at
        // scope exit.
        let array = Unmanaged<CFArray>.fromOpaque(result.bytes.withUnsafeBytes { $0.load(as: UnsafeRawPointer.self) })
            .takeRetainedValue()
        // The indexed labels map from the parameter's minimum value
        // (0): the rows 0...98 in catalog order.
        XCTAssertEqual(CFArrayGetCount(array), 99)
        let first = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFString.self) as String
        XCTAssertEqual(first, "ɑ (A)")
        let eighth = unsafeBitCast(CFArrayGetValueAtIndex(array, 7), to: CFString.self) as String
        XCTAssertEqual(eighth, "ɝ (3`)")
        let affricate = unsafeBitCast(CFArrayGetValueAtIndex(array, 16), to: CFString.self) as String
        XCTAssertEqual(affricate, "tʃ (tS)")
        let last = unsafeBitCast(CFArrayGetValueAtIndex(array, 98), to: CFString.self) as String
        XCTAssertEqual(last, "ɚ (@`)")
        // The row labels are exactly the catalog's IPA (X-SAMPA) value
        // labels.
        XCTAssertEqual(unsafeBitCast(array, to: NSArray.self) as? [String],
                       Pronunciation.allCases.map(\.valueLabel))
        // Any other element is refused.
        var size: UInt32 = 8
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterValueStrings, kAudioUnitScope_Global,
                                           MiniChimeraParameterCatalog.masterGainAddress, &size, nil),
                       kAudioUnitErr_InvalidParameter)
    }

    // MARK: stream format

    func testStreamFormatValidation() {
        // Default: stereo Float32 noninterleaved at 44100.
        let formatResult = getPropertyBuffer(kAudioUnitProperty_StreamFormat, scope: kAudioUnitScope_Output,
                                             element: 0, size: MemoryLayout<AudioStreamBasicDescription>.size)
        XCTAssertEqual(formatResult.status, noErr)
        let format = formatResult.bytes.withUnsafeBytes { $0.load(as: AudioStreamBasicDescription.self) }
        XCTAssertEqual(format.mChannelsPerFrame, 2)
        XCTAssertEqual(format.mBitsPerChannel, 32)
        XCTAssertEqual(format.mBytesPerFrame, 4)
        XCTAssertEqual(format.mBytesPerPacket, 4)
        XCTAssertNotEqual(format.mFormatFlags & kAudioFormatFlagIsFloat, 0)
        XCTAssertNotEqual(format.mFormatFlags & kAudioFormatFlagIsNonInterleaved, 0)
        XCTAssertEqual(format.mSampleRate, 44100)

        // A valid 48 kHz stereo Float32 format is accepted pre-init.
        var requested = format
        requested.mSampleRate = 48000
        XCTAssertEqual(withUnsafeBytes(of: &requested) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                           raw.baseAddress, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }, noErr)
        let rateResult = getPropertyBuffer(kAudioUnitProperty_SampleRate, scope: kAudioUnitScope_Global,
                                           element: 0, size: MemoryLayout<Float64>.size)
        XCTAssertEqual(rateResult.status, noErr)
        XCTAssertEqual(rateResult.bytes.withUnsafeBytes { $0.load(as: Float64.self) }, 48_000)

        // Mono is refused.
        var mono = format
        mono.mChannelsPerFrame = 1
        mono.mBytesPerFrame = 4
        mono.mBytesPerPacket = 4
        XCTAssertEqual(withUnsafeBytes(of: &mono) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                           raw.baseAddress, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }, kAudioUnitErr_FormatNotSupported)

        // The bad element and scope are refused.
        XCTAssertEqual(withUnsafeBytes(of: &requested) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                           raw.baseAddress, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }, kAudioUnitErr_InvalidScope)
        XCTAssertEqual(withUnsafeBytes(of: &requested) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Global, 0,
                           raw.baseAddress, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }, kAudioUnitErr_InvalidScope)

        // After initialization the format is locked.
        XCTAssertEqual(initialize(), noErr)
        XCTAssertEqual(withUnsafeBytes(of: &requested) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                           raw.baseAddress, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }, kAudioUnitErr_Initialized)
    }

    // MARK: Set/Get parameter

    func testSetAndGetParameter() {
        XCTAssertEqual(initialize(), noErr)
        // A finite in-range value: accepted, mirrored immediately.
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 0, 9.0, 0), noErr)
        XCTAssertEqual(getParameter(3).value, 9.0)

        // Finite out-of-range clamps to the definition range.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.masterGainAddress,
                                       kAudioUnitScope_Global, 0, 5.0, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 2)

        // The pronunciation address quantizes: exact integers pass
        // through unchanged.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 5, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 5)

        // Rejections: unknown id (including the removed dictionary
        // address), non-finite, wrong scope/element.
        XCTAssertEqual(mc_setParameter(box.impl, 0x8002, kAudioUnitScope_Global, 0, 76, 0),
                       kAudioUnitErr_InvalidParameter,
                       "the old dictionary address writes as unknown")
        XCTAssertEqual(mc_setParameter(box.impl, 99_999, kAudioUnitScope_Global, 0, 1.0, 0),
                       kAudioUnitErr_InvalidParameter)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 0, .nan, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 0, .infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Output, 0, 1.0, 0),
                       kAudioUnitErr_InvalidScope)
        XCTAssertEqual(mc_setParameter(box.impl, 3, kAudioUnitScope_Global, 1, 1.0, 0),
                       kAudioUnitErr_InvalidScope)

        // The pronunciation address quantizes every finite value (clamp
        // 0...98, round half away from zero): fractional and
        // out-of-range values take the nearest row, and the exact
        // quantized index is what GetParameter returns — automation,
        // the plugin UI and the engine selection can never disagree.
        // Only a non-finite pronunciation value is refused.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 3.5, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 4)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 3.4, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 3)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, -0.5, 0), noErr,
                       "a fractional negative value clamps and rounds to row 0")
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, -1, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 99, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 98)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 1e30, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 98)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, .nan, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, .infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, -.infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
    }

    /// The removed pronunciation dictionary address (0x8002) is refused on
    /// every surface: SetParameter is an unknown-parameter error, and
    /// immediate or ramped ScheduleParameters events are unknown-parameter
    /// errors that queue nothing and change no state.
    func testRemovedDictionaryParameterIsRefusedEverywhere() {
        XCTAssertEqual(initialize(), noErr)
        let removed: AudioUnitParameterID = 0x8002
        for value: AudioUnitParameterValue in [0, 1, 75, 76, 77, 100, 127, -1, 200, 76.5, .nan, .infinity] {
            XCTAssertEqual(mc_setParameter(box.impl, removed, kAudioUnitScope_Global, 0, value, 0),
                           kAudioUnitErr_InvalidParameter,
                           "dictionary \(value) must be refused as unknown")
        }

        // Ramped ScheduleParameters events on the removed address are
        // refused before any scheduling.
        var events = [AudioUnitParameterEvent()]
        events[0].scope = kAudioUnitScope_Global
        events[0].element = 0
        events[0].parameter = removed
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startBufferOffset = 0
        events[0].eventValues.ramp.durationInFrames = 32
        events[0].eventValues.ramp.startValue = 76
        events[0].eventValues.ramp.endValue = 76
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameter)

        // Immediate events are refused alike.
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = 76
        events[0].eventValues.immediate.bufferOffset = 0
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameter)

        // The address is absent from the parameter list, and nothing
        // above disturbed the state.
        var size: UInt32 = 0
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0,
                                          &size, nil), noErr)
        let list = getPropertyBuffer(kAudioUnitProperty_ParameterList, scope: kAudioUnitScope_Global,
                                     element: 0, size: Int(size))
        let ids = list.bytes.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: AudioUnitParameterID.self))
        }
        XCTAssertEqual(ids.count, MiniChimeraParameterCatalog.definitions.count)
        XCTAssertFalse(ids.contains(removed))
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)
    }

    // MARK: ScheduleParameters

    func testScheduleParametersImmediateAndRamped() {
        XCTAssertEqual(initialize(), noErr)
        var events = [AudioUnitParameterEvent()]
        events[0].scope = kAudioUnitScope_Global
        events[0].element = 0
        events[0].parameter = MiniChimeraParameterCatalog.masterGainAddress
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = 0.5
        events[0].eventValues.immediate.bufferOffset = 0
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 0.5,
                       "the immediate target is mirrored optimistically")

        // A ramp is a moving target: nothing is mirrored at schedule time
        // (no early end value), and the render then tracks the exactly
        // interpolated value — here 0.5 -> 1.5 across 128 frames starting
        // at 32, so each 64-frame block boundary lands on an exact value.
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startBufferOffset = 32
        events[0].eventValues.ramp.durationInFrames = 128
        events[0].eventValues.ramp.startValue = 0.5
        events[0].eventValues.ramp.endValue = 1.5
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 0.5,
                       "scheduling a ramp mirrors no end value early")
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 0.5)

        func ramp(_ start: Float, _ end: Float, elapsed: Int, duration: Int) -> Float {
            let t = min(max(Double(elapsed) / Double(duration), 0), 1)
            return Float(Double(start) + (Double(end) - Double(start)) * t)
        }
        // Block 1 (0..<64): the ramp runs 32..<160; at the boundary the
        // mirror holds the interpolated value at 64 (elapsed 32/128).
        XCTAssertEqual(render(frames: 64, into: RenderBox(frameCapacity: 64)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value,
                       ramp(0.5, 1.5, elapsed: 32, duration: 128))
        XCTAssertEqual(render(frames: 64, into: RenderBox(frameCapacity: 64)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value,
                       ramp(0.5, 1.5, elapsed: 96, duration: 128))
        // Block 3 covers the ramp's end (160): the end value is reached
        // exactly and stays.
        XCTAssertEqual(render(frames: 64, into: RenderBox(frameCapacity: 64)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 1.5)
        XCTAssertEqual(render(frames: 64, into: RenderBox(frameCapacity: 64)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 1.5)

        // A zero-duration ramp is an immediate set of its end value at
        // its start offset — optimistic mirror included.
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startBufferOffset = 8
        events[0].eventValues.ramp.durationInFrames = 0
        events[0].eventValues.ramp.startValue = 1.5
        events[0].eventValues.ramp.endValue = 2
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.masterGainAddress).value, 2)

        // A ramped event with a non-finite start value is refused.
        events[0].eventValues.ramp.startValue = .infinity
        events[0].eventValues.ramp.endValue = 1
        events[0].eventValues.ramp.durationInFrames = 16
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameterValue)

        // Unknown ids are refused.
        events[0].parameter = 99_999
        events[0].eventValues.ramp.startValue = 1
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameter)
    }

    /// A ramped ScheduleParameters event on the pronunciation address
    /// selects its end index at the ramp's end — never early, never
    /// mid-ramp.
    func testScheduleParametersRampedPronunciationAppliesAtItsEnd() {
        XCTAssertEqual(initialize(), noErr)
        var events = [AudioUnitParameterEvent()]
        events[0].scope = kAudioUnitScope_Global
        events[0].element = 0
        events[0].parameter = MiniChimeraParameterCatalog.pronunciationAddress
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startBufferOffset = 16
        events[0].eventValues.ramp.durationInFrames = 64
        events[0].eventValues.ramp.startValue = 0
        events[0].eventValues.ramp.endValue = 5
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0,
                       "the selection has not moved before the render")

        // A 32-frame block leaves the ramp running (its end is at 80):
        // the selection is still the old one.
        XCTAssertEqual(render(frames: 32, into: RenderBox(frameCapacity: 32)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0,
                       "mid-ramp the selection has still not moved")
        // The next block covers the end: the end index applies.
        XCTAssertEqual(render(frames: 64, into: RenderBox(frameCapacity: 64)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 5)

        // A fractional end index quantizes to the nearest row (the ramp
        // is stepped: no intermediate row applies mid-ramp) — never a
        // value error, never a dropped event.
        events[0].eventValues.ramp.endValue = 3.5
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 5,
                       "a ramp mirrors no end value early")
        XCTAssertEqual(render(frames: 96, into: RenderBox(frameCapacity: 96)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 4,
                       "3.5 quantizes to row 4 at the ramp's end")

        // Out-of-range finite ends clamp to the end rows; an immediate
        // negative event clamps to row 0 alike.
        events[0].eventValues.ramp.endValue = -1
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(render(frames: 96, into: RenderBox(frameCapacity: 96)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)
        events[0].eventValues.ramp.endValue = 500
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(render(frames: 96, into: RenderBox(frameCapacity: 96)), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 98)
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = -1
        events[0].eventValues.immediate.bufferOffset = 0
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 0)

        // A non-finite end value (and a non-finite immediate value) is
        // still refused.
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startValue = 0
        events[0].eventValues.ramp.endValue = .nan
        events[0].eventValues.ramp.durationInFrames = 16
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameterValue)
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = .nan
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameterValue)
    }

    // MARK: pronunciation automation quantization and metadata

    /// The canonical conversion across the AU surfaces: the values
    /// immediately below and above 28 (the /p/ row) map to /p/, halves
    /// round away from zero, huge finite values clamp into 0...98
    /// before any integer conversion, non-finite values refuse — and
    /// GetParameter always returns the exact quantized integer, so the
    /// host's automation value, the UI mirror and the selection agree.
    func testPronunciationAutomationQuantizesAcrossSurfaces() {
        XCTAssertEqual(initialize(), noErr)
        let pronunciation = MiniChimeraParameterCatalog.pronunciationAddress
        let cases: [(value: Float, expected: Float)] = [
            (Float(28).nextDown, 28), (Float(28).nextUp, 28),
            (27.5, 28), (28.5, 29), (27.4, 27), (28.4, 28),
        ]
        for entry in cases {
            XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0,
                                           entry.value, 0), noErr, "value \(entry.value)")
            XCTAssertEqual(getParameter(pronunciation).value, entry.expected,
                           "value \(entry.value) must quantize to \(entry.expected)")
        }
        // Huge finite values clamp before conversion (no traps).
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0, 1e30, 0), noErr)
        XCTAssertEqual(getParameter(pronunciation).value, 98)
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0, -1e30, 0), noErr)
        XCTAssertEqual(getParameter(pronunciation).value, 0)
        // Non-finite values are still refused.
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0, .nan, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0, .infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0, -.infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
        // The ScheduleParameters immediate surface quantizes alike.
        var events = [AudioUnitParameterEvent()]
        events[0].scope = kAudioUnitScope_Global
        events[0].element = 0
        events[0].parameter = pronunciation
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = 27.6
        events[0].eventValues.immediate.bufferOffset = 0
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(pronunciation).value, 28)
    }

    /// The discrete pronunciation menu never advertises CanRamp (hosts
    /// must not interpolate a selection through rows it does not have),
    /// while the continuous parameters — an engine parameter and the
    /// master gain — keep the flag.
    func testPronunciationParameterInfoDoesNotAdvertiseCanRamp() {
        XCTAssertEqual(initialize(), noErr)
        let canRamp = AudioUnitParameterOptions.flag_CanRamp
        func parameterFlags(_ id: AudioUnitParameterID) -> AudioUnitParameterOptions {
            let result = getPropertyBuffer(kAudioUnitProperty_ParameterInfo, scope: kAudioUnitScope_Global,
                                           element: AudioUnitElement(id),
                                           size: MemoryLayout<AudioUnitParameterInfo>.size)
            XCTAssertEqual(result.status, noErr)
            return result.bytes.withUnsafeBytes { $0.load(as: AudioUnitParameterInfo.self).flags }
        }
        XCTAssertFalse(parameterFlags(MiniChimeraParameterCatalog.pronunciationAddress).contains(canRamp),
                       "the indexed pronunciation menu is discrete: no CanRamp")
        XCTAssertTrue(parameterFlags(3).contains(canRamp),
                      "a continuous engine parameter keeps CanRamp")
        XCTAssertTrue(parameterFlags(MiniChimeraParameterCatalog.masterGainAddress).contains(canRamp),
                      "the continuous master gain keeps CanRamp")
    }

    /// The Logic lead-time scenario at the component surface: the
    /// pronunciation automation event (a fractional host value
    /// quantizing to /p/) and its note-on both land inside one
    /// 128-frame render call — a synthetic same-buffer analog (the
    /// repro's 9-tick lead is ~225 samples at 48 kHz, longer than a
    /// 128-frame call, so the events are moved to frames 50/100 to
    /// share one); both are accepted and the value the host
    /// reads is the exact quantized integer. The sounding-phoneme
    /// ordering itself is pinned at the engine level in
    /// TransitionTests.
    func testSameBufferFractionalPronunciationAndNoteAt128Frames() {
        XCTAssertEqual(initialize(), noErr)
        let pronunciation = MiniChimeraParameterCatalog.pronunciationAddress
        // The automation node: 50 frames into the call — a synthetic
        // same-buffer analog. The repro's 9-tick lead is ~225 samples
        // at 48 kHz, longer than a 128-frame call, so the pair is
        // deliberately moved to frames 50/100 to share one call.
        XCTAssertEqual(mc_setParameter(box.impl, pronunciation, kAudioUnitScope_Global, 0,
                                       Float(28).nextDown, 50), noErr)
        // The note-on: 100 frames into the same call.
        withEventList(packets: [(0, [ump1(status: 0x90, data1: 60, data2: 100)])]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 100, list), noErr)
        }
        XCTAssertEqual(render(frames: 128, into: RenderBox(frameCapacity: 128)), noErr)
        XCTAssertEqual(getParameter(pronunciation).value, 28,
                       "the quantized integer is what GetParameter shows")
    }

    // MARK: render

    func testUninitializedRenderReturnsErrorAndZeroes() {
        let buffers = RenderBox(frameCapacity: 256)
        buffers.fill(0.5)
        XCTAssertEqual(render(frames: 256, into: buffers), kAudioUnitErr_Uninitialized)
        XCTAssertEqual(maxAbs(buffers.plane(0), 0..<256), 0, "the kernel zeroed the output")
    }

    func testDefaultSilentRenderIsExactZero() {
        XCTAssertEqual(initialize(), noErr)
        let buffers = RenderBox(frameCapacity: 512)
        XCTAssertEqual(render(frames: 512, into: buffers), noErr)
        XCTAssertEqual(maxAbs(buffers.plane(0), 0..<512), 0, "rest state at 44100 is exact silence")
        XCTAssertEqual(buffers.plane(0), buffers.plane(1), "dual-mono stereo")
        // Wrong bus and null data are refused.
        var timestamp = AudioTimeStamp()
        var flags = AudioUnitRenderActionFlags()
        XCTAssertEqual(mc_render(box.impl, &flags, &timestamp, 1, 64, buffers.list),
                       kAudioUnitErr_InvalidElement)
        XCTAssertEqual(mc_render(box.impl, &flags, &timestamp, 0, 64, nil), kAudio_ParamError)
    }

    func testNoteRenderIsAudible() {
        XCTAssertEqual(initialize(), noErr)
        // MIDI input arrives as MIDIProtocolID 1_0 event lists — the form the
        // macOS dispatch produces for every host MusicDeviceMIDIEvent call.
        withEventList(packets: [(0, [ump1(status: 0x90, data1: 69, data2: 100)])]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), noErr)
        }
        let buffers = RenderBox(frameCapacity: 4096)
        XCTAssertEqual(render(frames: 4096, into: buffers), noErr)
        // The note was pre-scheduled for this block's frame 0: the onset
        // grows from a quiet start into a fully developed note.
        XCTAssertLessThan(maxAbs(buffers.plane(0), 0..<64), 0.02, "the onset starts small")
        XCTAssertGreaterThan(rms(buffers.plane(0), 1024..<4000), 0.002, "the note is sounding")
        // A release note-off; the voice releases into silence.
        withEventList(packets: [(0, [ump1(status: 0x80, data1: 69, data2: 0)])]) { list in
            XCTAssertEqual(mc_midiEventList(box.impl, 0, list), noErr)
        }
        let tail = RenderBox(frameCapacity: 2048)
        XCTAssertEqual(render(frames: 2048, into: tail), noErr)
        // A NULL list is an argument error; SysEx is ignored.
        XCTAssertEqual(mc_midiEventList(box.impl, 0, nil), kAudio_ParamError)
        XCTAssertEqual(mc_sysEx(box.impl, nil, 0), noErr)
    }

    // MARK: ClassInfo and presets

    func testClassInfoDefaultGet() {
        XCTAssertEqual(initialize(), noErr)
        var size: UInt32 = 8
        var dictionaryPointer: UnsafeMutableRawPointer?
        XCTAssertEqual(withUnsafeMutablePointer(to: &dictionaryPointer) { pointer in
            mc_getProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeMutableRawPointer(pointer), &size)
        }, noErr)
        // The test is the host: adopt the +1 dictionary; ARC releases it
        // at scope exit.
        let dictionary = Unmanaged<NSDictionary>.fromOpaque(dictionaryPointer!).takeRetainedValue()
        let state = MiniChimeraSavedState(dictionary: dictionary)
        XCTAssertNotNil(state)
        XCTAssertEqual(state?.pronunciation, .aa)
        XCTAssertNil(dictionary["dictionary"], "the format carries no dictionary key")
        for (address, value) in MiniChimeraSavedState().values {
            XCTAssertEqual(state?.values[address], value, "address \(address)")
        }
        XCTAssertEqual(dictionary["version"] as? Int, 2)
    }

    /// Saved-state restoration normalizes the body mix: a valid (in its
    /// public 0...1 metadata) saved gender/age applies through the
    /// optimistic schedule path as the fixed-male 0, and the state with
    /// only a body deviation then reads back as the untouched defaults.
    func testClassInfoRestoreNormalizesBodyMixToZero() {
        XCTAssertEqual(initialize(), noErr)

        // Build a state dictionary the way a host saves it: gender and
        // age deviate within their definitions' ranges (the saved-state
        // validation still accepts them).
        let modified = MiniChimeraSavedState().dictionaryRepresentation().mutableCopy() as! NSMutableDictionary
        var parameters = (modified["parameters"] as! NSMutableDictionary).mutableCopy() as! NSMutableDictionary
        parameters["0"] = NSNumber(value: Float(0.8)) // gender, 0...1
        parameters["1"] = NSNumber(value: Float(0.2)) // age, 0...1
        modified["parameters"] = parameters

        var modifiedPointer = Unmanaged.passUnretained(modified).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &modifiedPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        let gender = getParameter(0)
        XCTAssertEqual(gender.status, noErr)
        XCTAssertEqual(gender.value, 0, "the saved gender restores as the fixed-male 0")
        let age = getParameter(1)
        XCTAssertEqual(age.status, noErr)
        XCTAssertEqual(age.value, 0, "the saved age restores as the fixed-male 0")

        // Restoring the factory defaults afterwards leaves every engine
        // parameter at its default (the body deviation was normalized
        // away, so nothing but the pronunciation ever deviated).
        let defaults = MiniChimeraSavedState().dictionaryRepresentation()
        var defaultsPointer = Unmanaged.passUnretained(defaults).toOpaque()
        XCTAssertEqual(withUnsafePointer(to: &defaultsPointer) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                           UnsafeRawPointer(raw), UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }, noErr)
        for id in 0..<AudioUnitParameterID(MiniChimeraParameterCatalog.engineParameterCount) {
            XCTAssertEqual(getParameter(id).value,
                           chimera_parameter_default(ChimeraParameter(rawValue: id)),
                           accuracy: 0, "parameter \(id) back at its default")
        }
    }

    func testPresentPresetGetAndFactoryPresets() {
        let presetResult = getPropertyBuffer(kAudioUnitProperty_PresentPreset, scope: kAudioUnitScope_Global,
                                              element: 0, size: MemoryLayout<AUPreset>.size)
        XCTAssertEqual(presetResult.status, noErr)
        let preset = presetResult.bytes.withUnsafeBytes { $0.load(as: AUPreset.self) }
        XCTAssertEqual(preset.presetNumber, 0)
        XCTAssertEqual(preset.presetName!.takeUnretainedValue() as String, "Default")
        preset.presetName!.release()

        let factoryResult = getPropertyBuffer(kAudioUnitProperty_FactoryPresets, scope: kAudioUnitScope_Global,
                                               element: 0, size: MemoryLayout<AUPreset>.size)
        XCTAssertEqual(factoryResult.status, noErr)
        let factory = factoryResult.bytes.withUnsafeBytes { $0.load(as: AUPreset.self) }
        XCTAssertEqual(factory.presetNumber, 0)
        factory.presetName!.release()
    }

    func testMIDIOutputCallbackInfo() {
        let midiResult = getPropertyBuffer(kAudioUnitProperty_MIDIOutputCallbackInfo, scope: kAudioUnitScope_Global,
                                            element: 0, size: 8)
        XCTAssertEqual(midiResult.status, noErr)
        let array = Unmanaged<CFArray>.fromOpaque(midiResult.bytes.withUnsafeBytes { $0.load(as: UnsafeRawPointer.self) })
            .takeRetainedValue()
        XCTAssertEqual(CFArrayGetCount(array), 1)
        let name = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFString.self) as String
        XCTAssertEqual(name, "Chimera MIDI Output")
    }

    /// kAudioUnitProperty_MIDIOutputEventListCallback (63) is write-only:
    /// a get is refused even with a full-size buffer.
    func testMIDIOutputEventListCallbackIsWriteOnly() {
        var size: UInt32 = 0
        var writable = DarwinBoolean(false)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                          kAudioUnitScope_Global, 0, &size, &writable), noErr)
        XCTAssertEqual(size, UInt32(MemoryLayout<UnsafeRawPointer>.size))
        XCTAssertTrue(writable.boolValue)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                          kAudioUnitScope_Output, 0, &size, nil),
                       kAudioUnitErr_InvalidScope)

        var scratch = [UInt8](repeating: 0, count: MemoryLayout<UnsafeRawPointer>.size)
        XCTAssertEqual(scratch.withUnsafeMutableBytes { raw in
            var ioSize = UInt32(MemoryLayout<UnsafeRawPointer>.size)
            return mc_getProperty(box.impl, kAudioUnitProperty_MIDIOutputEventListCallback,
                                  kAudioUnitScope_Global, 0, raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidProperty, "write-only property")
    }

    // MARK: misc properties

    func testMaxFramesLatencyTailChannelsProtocol() {
        // MaximumFramesPerSlice is R/W before init.
        var frames: UInt32 = 512
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                      &frames, 4), noErr)
        var size: UInt32 = 4
        var readBack: UInt32 = 0
        XCTAssertEqual(mc_getProperty(box.impl, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                      &readBack, &size), noErr)
        XCTAssertEqual(readBack, 512)

        // Latency is zero at the direct 44100 rate, one engine sample
        // otherwise; the tail is 3 seconds; channels are {0, 2}; the AU
        // speaks MIDI 1.0.
        XCTAssertEqual(initialize(), noErr)
        let latency = getPropertyBuffer(kAudioUnitProperty_Latency, scope: kAudioUnitScope_Global, element: 0,
                                        size: MemoryLayout<Float64>.size)
        XCTAssertEqual(latency.status, noErr)
        XCTAssertEqual(latency.bytes.withUnsafeBytes { $0.load(as: Float64.self) }, 0)
        let tail = getPropertyBuffer(kAudioUnitProperty_TailTime, scope: kAudioUnitScope_Global, element: 0,
                                      size: MemoryLayout<Float64>.size)
        XCTAssertEqual(tail.status, noErr)
        XCTAssertEqual(tail.bytes.withUnsafeBytes { $0.load(as: Float64.self) }, 3)
        let channels = getPropertyBuffer(kAudioUnitProperty_SupportedNumChannels, scope: kAudioUnitScope_Global,
                                          element: 0, size: MemoryLayout<AUChannelInfo>.size)
        XCTAssertEqual(channels.status, noErr)
        let channelInfo = channels.bytes.withUnsafeBytes { $0.load(as: AUChannelInfo.self) }
        XCTAssertEqual(channelInfo.inChannels, 0)
        XCTAssertEqual(channelInfo.outChannels, 2)
        let protocolValue = getPropertyBuffer(kAudioUnitProperty_AudioUnitMIDIProtocol, scope: kAudioUnitScope_Global,
                                              element: 0, size: 4)
        XCTAssertEqual(protocolValue.status, noErr)
        XCTAssertEqual(protocolValue.bytes.withUnsafeBytes { $0.load(as: UInt32.self) }, 1,
                       "kMIDIProtocol_1_0")
        // Changing the format once initialized fails.
        var moreFrames: UInt32 = 1024
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                      &moreFrames, 4), kAudioUnitErr_Initialized)
    }

    func testHostMIDIProtocolAcceptsValidProtocols() {
        // Every valid MIDIProtocolID is accepted: 1_0 and 2_0 (the unit
        // keeps reporting — and emitting — MIDI 1.0; the framework
        // converts output to the host protocol).
        var one: UInt32 = 1
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &one, 4), noErr)
        var two: UInt32 = 2
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &two, 4), noErr)
        // 0 is kMIDIProtocol_Unspecified — refused, like unknown values.
        var zero: UInt32 = 0
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &zero, 4), kAudioUnitErr_InvalidPropertyValue)
        var three: UInt32 = 3
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &three, 4), kAudioUnitErr_InvalidPropertyValue)
    }

    /// kAudioUnitProperty_SupportsMPE: read-only UInt32 with the exact
    /// value 0 — this monophonic unit does not support MPE, and the
    /// explicit answer keeps hosts (Logic Pro) from enabling
    /// MPE/MIDI Mono Mode UI on an ambiguous, unanswered property. The
    /// property behaves like every other global scalar: wrong
    /// scope/element are scope errors, an undersized buffer is a
    /// value-size error, and a set is not writable.
    func testSupportsMPEIsReadOnlyZero() {
        // PropertyInfo: one UInt32, not writable, global scope only.
        var size: UInt32 = 0
        var writable = DarwinBoolean(true)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_SupportsMPE,
                                          kAudioUnitScope_Global, 0, &size, &writable), noErr)
        XCTAssertEqual(size, UInt32(MemoryLayout<UInt32>.size))
        XCTAssertFalse(writable.boolValue)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_SupportsMPE,
                                          kAudioUnitScope_Output, 0, &size, nil),
                       kAudioUnitErr_InvalidScope)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, kAudioUnitProperty_SupportsMPE,
                                          kAudioUnitScope_Global, 1, &size, nil),
                       kAudioUnitErr_InvalidScope)

        // Get: exactly 0 on the global element.
        let result = getPropertyBuffer(kAudioUnitProperty_SupportsMPE, scope: kAudioUnitScope_Global,
                                       element: 0, size: MemoryLayout<UInt32>.size)
        XCTAssertEqual(result.status, noErr)
        XCTAssertEqual(result.bytes.count, MemoryLayout<UInt32>.size)
        XCTAssertEqual(result.bytes.withUnsafeBytes { $0.load(as: UInt32.self) }, 0,
                       "the unit does not support MPE")

        // Wrong scope/element are refused like the other global scalars.
        var scratch: UInt32 = 99
        XCTAssertEqual(withUnsafeMutableBytes(of: &scratch) { raw in
            var ioSize = UInt32(MemoryLayout<UInt32>.size)
            return mc_getProperty(box.impl, kAudioUnitProperty_SupportsMPE, kAudioUnitScope_Output, 0,
                                  raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidScope)
        XCTAssertEqual(withUnsafeMutableBytes(of: &scratch) { raw in
            var ioSize = UInt32(MemoryLayout<UInt32>.size)
            return mc_getProperty(box.impl, kAudioUnitProperty_SupportsMPE, kAudioUnitScope_Global, 1,
                                  raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidScope)

        // An undersized buffer is a value-size error, like the others.
        XCTAssertEqual(withUnsafeMutableBytes(of: &scratch) { raw in
            var ioSize = UInt32(2)
            return mc_getProperty(box.impl, kAudioUnitProperty_SupportsMPE, kAudioUnitScope_Global, 0,
                                  raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidPropertyValue)

        // Set: read-only metadata, refused as not writable.
        var zero: UInt32 = 0
        XCTAssertEqual(withUnsafeBytes(of: zero) { raw in
            mc_setProperty(box.impl, kAudioUnitProperty_SupportsMPE, kAudioUnitScope_Global, 0,
                           raw.baseAddress, UInt32(MemoryLayout<UInt32>.size))
        }, kAudioUnitErr_PropertyNotWritable)
    }

    func testUnknownPropertyIsRefused() {
        var size: UInt32 = 8
        var scratch = [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(mc_getPropertyInfo(box.impl, 999_999, kAudioUnitScope_Global, 0, &size, nil),
                       kAudioUnitErr_InvalidProperty)
        XCTAssertEqual(scratch.withUnsafeMutableBytes { raw in
            var ioSize = UInt32(64)
            return mc_getProperty(box.impl, 999_999, kAudioUnitScope_Global, 0, raw.baseAddress, &ioSize)
        }, kAudioUnitErr_InvalidProperty)
        XCTAssertEqual(scratch.withUnsafeMutableBytes { raw in
            mc_setProperty(box.impl, 999_999, kAudioUnitScope_Global, 0, raw.baseAddress, 64)
        }, kAudioUnitErr_InvalidProperty)
        // Read-only properties refuse writes.
        var data: UInt32 = 0
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                      &data, 4), kAudioUnitErr_PropertyNotWritable)
    }
}
