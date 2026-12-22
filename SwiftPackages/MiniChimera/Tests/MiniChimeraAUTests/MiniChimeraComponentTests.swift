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
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)
        // Rejections.
        var scratch: AudioUnitParameterValue = 0
        XCTAssertEqual(mc_getParameter(box.impl, 99_999, kAudioUnitScope_Global, 0, &scratch),
                       kAudioUnitErr_InvalidParameter)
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
        XCTAssertEqual(CFArrayGetCount(array), 39)
        let first = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFString.self) as String
        XCTAssertEqual(first, "AA")
        let last = unsafeBitCast(CFArrayGetValueAtIndex(array, 38), to: CFString.self) as String
        XCTAssertEqual(last, "ZH")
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

        // The pronunciation address accepts the exact raw index.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 5, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationAddress).value, 5)

        // The dictionary address accepts the exact ARPABET dictionary only.
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                       kAudioUnitScope_Global, 0, 76, 0), noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)

        // Rejections: unknown id, non-finite, wrong scope/element, and a
        // fractional pronunciation index.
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
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationAddress,
                                       kAudioUnitScope_Global, 0, 3.5, 0),
                       kAudioUnitErr_InvalidParameterValue)
    }

    /// The dictionary parameter accepts the exact ARPABET dictionary only:
    /// unsupported whole IDs, fractional and non-finite values are value
    /// errors that queue nothing and change no state.
    func testSetParameterDictionaryAcceptsOnlyARPABET() {
        XCTAssertEqual(initialize(), noErr)
        for other: AudioUnitParameterValue in [0, 1, 75, 77, 100, 127, -1, 200] {
            XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                           kAudioUnitScope_Global, 0, other, 0),
                           kAudioUnitErr_InvalidParameterValue,
                           "dictionary \(other) must be refused")
        }
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                       kAudioUnitScope_Global, 0, 76.5, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                       kAudioUnitScope_Global, 0, .nan, 0),
                       kAudioUnitErr_InvalidParameterValue)
        XCTAssertEqual(mc_setParameter(box.impl, MiniChimeraParameterCatalog.pronunciationDictionaryAddress,
                                       kAudioUnitScope_Global, 0, .infinity, 0),
                       kAudioUnitErr_InvalidParameterValue)
        // Nothing moved: still the exact ARPABET dictionary.
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)

        // Ramped ScheduleParameters events on the dictionary are refused
        // (a dictionary is not a modulation target).
        var events = [AudioUnitParameterEvent()]
        events[0].scope = kAudioUnitScope_Global
        events[0].element = 0
        events[0].parameter = MiniChimeraParameterCatalog.pronunciationDictionaryAddress
        events[0].eventType = .parameterEvent_Ramped
        events[0].eventValues.ramp.startBufferOffset = 0
        events[0].eventValues.ramp.durationInFrames = 32
        events[0].eventValues.ramp.startValue = 76
        events[0].eventValues.ramp.endValue = 76
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_CannotDoInCurrentContext)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)

        // An immediate ScheduleParameters event with the exact value is
        // accepted, an unsupported one refused.
        events[0].eventType = .parameterEvent_Immediate
        events[0].eventValues.immediate.value = 76
        events[0].eventValues.immediate.bufferOffset = 0
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, noErr)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)
        events[0].eventValues.immediate.value = 75
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_CannotDoInCurrentContext)
        XCTAssertEqual(getParameter(MiniChimeraParameterCatalog.pronunciationDictionaryAddress).value, 76)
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

        // A fractional end index is a value error before the ring.
        events[0].eventValues.ramp.endValue = 3.5
        XCTAssertEqual(events.withUnsafeBytes { raw in
            mc_scheduleParameters(box.impl, raw.bindMemory(to: AudioUnitParameterEvent.self).baseAddress, 1)
        }, kAudioUnitErr_InvalidParameterValue)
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
        XCTAssertEqual(state?.dictionary, 76)
        XCTAssertEqual((dictionary["dictionary"] as? NSNumber)?.intValue, 76,
                       "the full state carries the dictionary at the top level")
        for (address, value) in MiniChimeraSavedState().values {
            XCTAssertEqual(state?.values[address], value, "address \(address)")
        }
        XCTAssertEqual(dictionary["version"] as? Int, 1)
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
        XCTAssertEqual(name, "Pronunciation NRPN")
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

    func testHostMIDIProtocolAcceptsOnlyMIDI1() {
        var one: UInt32 = 1
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &one, 4), noErr)
        var two: UInt32 = 2
        XCTAssertEqual(mc_setProperty(box.impl, kAudioUnitProperty_HostMIDIProtocol, kAudioUnitScope_Global, 0,
                                      &two, 4), kAudioUnitErr_InvalidPropertyValue)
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
