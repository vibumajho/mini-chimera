/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * AutomationEventTests — the host automation events the UI paths must
 * emit for Touch-mode-style recording: exact-parameter
 * kAudioUnitEvent_ParameterValueChange events (never the AnyParameter
 * broadcast) and the kAudioUnitEvent_Begin/EndParameterChangeGesture
 * edges, all delivered through AUEventListenerNotify and verified with
 * a real AUEventListener built via AUEventListenerCreate +
 * AUEventListenerAddEventType — the modern event machinery hosts bind
 * automation recording to, not the old AUParameterListener API.
 *
 * Why a registered instance instead of a bare fake pointer: the AUEvent
 * dispatcher validates the AudioUnit each registration refers to and
 * answers '!obj' (kAudioUnitErr_InvalidObject) for an instance the
 * Component Manager does not know, and every value it delivers to a
 * listener is its own AudioUnitGetParameter read of that instance.
 * These tests therefore register the real factory in-process
 * (AudioComponentRegister: no bundle, no host application, no visible
 * UI — the registration is private to the test process and flagged
 * unsearchable) and open a genuine AudioComponentInstance through the
 * real dispatch (factory shim -> mc_* -> MiniChimeraComponent). The
 * Swift object behind the instance comes back through
 * ChimeraComponentGetImplementation, the same registry the Cocoa view
 * factory resolves instances by, and the delivered values are the
 * dispatcher's GetParameter reads of the component's optimistic mirror.
 *
 * The AnyParameter broadcast (AUParameterListenerNotify) stays reserved
 * for saved-state/preset restoration; the last test pins that behavior
 * with the old-style parameter-listener API it is addressed by.
 */

import AudioToolbox
import ChimeraComponent
import ChimeraCore
import ChimeraEngine
import MiniChimeraAU
import XCTest

// MARK: - ABI constants (the SDK constant names do not import into Swift)

/// kAudioUnitEvent_ParameterValueChange.
private let parameterValueChangeEvent: UInt32 = 0
/// kAudioUnitEvent_BeginParameterChangeGesture.
private let beginParameterChangeGestureEvent: UInt32 = 1
/// kAudioUnitEvent_EndParameterChangeGesture.
private let endParameterChangeGestureEvent: UInt32 = 2

// MARK: - errors

private enum AutomationEventTestError: Error, CustomStringConvertible {
    case componentRegistrationFailed
    case instanceOpenFailed(OSStatus)
    case implementationMissing
    case listenerCreateFailed(OSStatus)
    case addEventTypeFailed(OSStatus)
    case getParameterFailed(OSStatus)

    var description: String {
        switch self {
        case .componentRegistrationFailed:
            return "AudioComponentRegister did not register the factory"
        case .instanceOpenFailed(let status):
            return "AudioComponentInstanceNew failed (\(status))"
        case .implementationMissing:
            return "ChimeraComponentGetImplementation found no open implementation"
        case .listenerCreateFailed(let status):
            return "AUEventListenerCreate failed (\(status))"
        case .addEventTypeFailed(let status):
            return "AUEventListenerAddEventType failed (\(status))"
        case .getParameterFailed(let status):
            return "AudioUnitGetParameter failed (\(status))"
        }
    }
}

// MARK: - in-process registration

/// Registers the MiniChimera factory with the in-process Component
/// Manager exactly once per test process: the real dispatch shim with
/// the real description ('aumu' / 'nrpn' / 'MChm', sandbox-safe), flagged
/// unsearchable so the private registration stays invisible to
/// AudioComponentFindNext scans (an installed copy, if any, is never
/// shadowed). Every test opens its own instance from this component.
/// @MainActor: registration, instance opens and gestures are all
/// main-thread work (the ChimeraUI threading model).
@MainActor
private enum MiniChimeraInProcessRegistration {
    /// Component flags (their SDK constant names do not import into
    /// Swift; the values are the ABI): 1 is
    /// kAudioComponentFlag_Unsearchable, 2 is
    /// kAudioComponentFlag_SandboxSafe.
    private static let unsearchableAndSandboxSafe: UInt32 = 1 | 2

    static let component: AudioComponent = {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: OSType(bitPattern: 0x6E_72_70_6E), // 'nrpn'
            componentManufacturer: OSType(bitPattern: 0x4D_43_68_6D), // 'MChm'
            componentFlags: unsearchableAndSandboxSafe,
            componentFlagsMask: 0)
        return AudioComponentRegister(&description,
                                      "MiniChimera Automation Event Tests" as CFString,
                                      65_536,
                                      MiniChimeraComponentFactory)
    }()
}

// MARK: - one open instance

/// One open MiniChimera AudioComponentInstance: the real dispatch (the
/// factory shim's Open -> mc_construct), kept open for the test's
/// lifetime and disposed after. The instance doubles as the identity the
/// recorded events must carry (the component's hostInstance is exactly
/// this pointer). The init is @MainActor (registration and opens are
/// main-thread work, matching the @MainActor tests); the stored handles
/// are plain pointers, so the nonisolated deinit disposes them.
private final class AutomationInstanceBox {
    let instance: AudioComponentInstance
    let component: MiniChimeraComponent

    @MainActor
    init() throws {
        let registered = MiniChimeraInProcessRegistration.component
        var opened: AudioComponentInstance?
        let status = AudioComponentInstanceNew(registered, &opened)
        guard status == noErr, let instance = opened else {
            throw AutomationEventTestError.instanceOpenFailed(status)
        }
        self.instance = instance
        guard let impl = ChimeraComponentGetImplementation(instance) else {
            throw AutomationEventTestError.implementationMissing
        }
        component = Unmanaged<MiniChimeraComponent>.fromOpaque(impl).takeUnretainedValue()
    }

    deinit {
        AudioComponentInstanceDispose(instance)
    }

    /// The component's current mirror value through the real dispatch —
    /// the same read the AUEvent dispatcher performs when it delivers a
    /// value to a listener.
    func getParameter(_ id: AudioUnitParameterID) throws -> Float {
        var value: AudioUnitParameterValue = 0
        let status = AudioUnitGetParameter(instance, id, kAudioUnitScope_Global, 0, &value)
        guard status == noErr else { throw AutomationEventTestError.getParameterFailed(status) }
        return value
    }
}

// MARK: - the AUEventListener harness

/// Records every AUEvent the dispatcher delivers to the listener.
/// @unchecked Sendable is honest: the callback runs on the main runloop
/// (the listener is created on it), but the C callback itself is
/// nonisolated, so the array is lock-guarded.
private final class AutomationEventRecorder: @unchecked Sendable {
    struct RecordedEvent: Equatable {
        var eventType: UInt32
        var audioUnit: UInt
        var parameterID: AudioUnitParameterID
        var scope: AudioUnitScope
        var element: AudioUnitElement
        var value: Float32
    }

    private let lock = NSLock()
    private var events: [RecordedEvent] = []

    var snapshot: [RecordedEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func record(_ event: AudioUnitEvent, value: Float32) {
        lock.lock()
        defer { lock.unlock() }
        let parameter = event.mArgument.mParameter
        events.append(RecordedEvent(eventType: event.mEventType.rawValue,
                                    audioUnit: UInt(bitPattern: parameter.mAudioUnit),
                                    parameterID: parameter.mParameterID,
                                    scope: parameter.mScope,
                                    element: parameter.mElement,
                                    value: value))
    }

    func events(parameterID: AudioUnitParameterID) -> [RecordedEvent] {
        snapshot.filter { $0.parameterID == parameterID }
    }
}

/// The AUEventListenerProc the dispatcher calls (top level so a C
/// function pointer forms from it); the refcon is the recorder,
/// unretained — the listener object owns and outlives it.
private func automationEventListenerProc(userData: UnsafeMutableRawPointer?,
                                         inObject: UnsafeMutableRawPointer?,
                                         event: UnsafePointer<AudioUnitEvent>,
                                         eventHostTime: UInt64,
                                         parameterValue: Float32) {
    guard let userData else { return }
    Unmanaged<AutomationEventRecorder>.fromOpaque(userData).takeUnretainedValue()
        .record(event.pointee, value: parameterValue)
}

/// One AUEventListener on the main runloop, with the (event type,
/// parameter) tuples each test registers through
/// AUEventListenerAddEventType — exactly the way a host begins
/// listening for automation events.
private final class AutomationEventListener {
    let recorder: AutomationEventRecorder
    private let listener: AUEventListenerRef

    init() throws {
        recorder = AutomationEventRecorder()
        let refcon = Unmanaged.passUnretained(recorder).toOpaque()
        var created: AUEventListenerRef?
        let status = AUEventListenerCreate(automationEventListenerProc, refcon,
                                           RunLoop.main.getCFRunLoop(),
                                           "kCFRunLoopDefaultMode" as CFString,
                                           0.01, 0.01, &created)
        guard status == noErr, let listener = created else {
            throw AutomationEventTestError.listenerCreateFailed(status)
        }
        self.listener = listener
    }

    deinit {
        AUListenerDispose(listener)
    }

    /// Registers one (event type, parameter) tuple on the instance:
    /// global scope, element 0 — the only scope and element the
    /// component's parameters live at.
    func listen(eventType: UInt32, parameter: AudioUnitParameterID,
                on instance: AudioComponentInstance) throws {
        var event = AudioUnitEvent()
        event.mEventType = AudioUnitEventType(rawValue: eventType)!
        event.mArgument.mParameter = AudioUnitParameter(mAudioUnit: instance,
                                                        mParameterID: parameter,
                                                        mScope: kAudioUnitScope_Global,
                                                        mElement: 0)
        let status = AUEventListenerAddEventType(listener, nil, &event)
        guard status == noErr else { throw AutomationEventTestError.addEventTypeFailed(status) }
    }
}

// MARK: - the old-style parameter listener (AnyParameter broadcast only)

/// Records every old-style AUParameterListener callback: the parameter
/// the dispatcher notified and the value it read back.
private final class OldParameterRecorder: @unchecked Sendable {
    struct RecordedCall: Equatable {
        var parameterID: AudioUnitParameterID
        var value: Float32
    }

    private let lock = NSLock()
    private var calls: [RecordedCall] = []

    var snapshot: [RecordedCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func record(_ parameter: UnsafePointer<AudioUnitParameter>, value: Float32) {
        lock.lock()
        defer { lock.unlock() }
        calls.append(RecordedCall(parameterID: parameter.pointee.mParameterID, value: value))
    }
}

/// AUParameterListenerProc (top level for the C function pointer); the
/// refcon is the recorder, unretained.
private func oldParameterListenerProc(userData: UnsafeMutableRawPointer?,
                                      inObject: UnsafeMutableRawPointer?,
                                      parameter: UnsafePointer<AudioUnitParameter>,
                                      value: Float32) {
    guard let userData else { return }
    Unmanaged<OldParameterRecorder>.fromOpaque(userData).takeUnretainedValue()
        .record(parameter, value: value)
}

// MARK: - the MIDI output recorder (the pronunciation NRPN check)

/// Records the host-side event-list output block's calls (property 63),
/// walking the MIDIEventList exactly per the MIDIEventPacketNext rule.
private final class AutomationMIDIOutputRecorder: @unchecked Sendable {
    struct Call: Equatable {
        var sampleTime: AUEventSampleTime
        var cable: UInt8
        var words: [UInt32]
        var timestamps: [UInt64]
    }

    private let lock = NSLock()
    private var calls: [Call] = []

    var snapshot: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func record(_ time: AUEventSampleTime, _ cable: UInt8, _ list: UnsafePointer<MIDIEventList>?) {
        guard let list else { return }
        var words: [UInt32] = []
        var stamps: [UInt64] = []
        var cursor = UnsafeRawPointer(list).advanced(by: 8)
        for _ in 0..<Int(list.pointee.numPackets) {
            let wordCount = cursor.load(fromByteOffset: 8, as: UInt32.self)
            // Non-first packets can be 4-byte aligned: assemble the
            // UInt64 timeStamp from two words.
            let low = cursor.load(as: UInt32.self)
            let high = cursor.load(fromByteOffset: 4, as: UInt32.self)
            stamps.append(UInt64(low) | UInt64(high) << 32)
            for wordIndex in 0..<Int(wordCount) {
                words.append(cursor.load(fromByteOffset: 12 + wordIndex * 4, as: UInt32.self))
            }
            cursor = cursor.advanced(by: 12 + Int(wordCount) * 4)
        }
        lock.lock()
        defer { lock.unlock() }
        calls.append(Call(sampleTime: time, cable: cable, words: words, timestamps: stamps))
    }
}

/// One MIDI-1.0 channel-voice UMP word, the encoding the system produces
/// when converting legacy 3-byte channel messages.
private func automationUmp(status: UInt8, controller: UInt8, value: UInt8) -> UInt32 {
    (2 << 28) | UInt32(status) << 16 | UInt32(controller & 0x7f) << 8 | UInt32(value & 0x7f)
}

/// A two-plane noninterleaved Float32 render buffer.
private final class AutomationRenderBox {
    let list: UnsafeMutablePointer<AudioBufferList>
    private let raw: UnsafeMutableRawPointer
    private let planeByteCounts: [Int]

    init(frameCapacity: Int) {
        let bytes = MemoryLayout<AudioBufferList>.stride + MemoryLayout<AudioBuffer>.stride
        raw = UnsafeMutableRawPointer.allocate(byteCount: bytes,
                                               alignment: MemoryLayout<AudioBufferList>.alignment)
        list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let view = UnsafeMutableAudioBufferListPointer(list)
        list.pointee.mNumberBuffers = 2
        planeByteCounts = (0..<2).map { _ in frameCapacity * MemoryLayout<Float>.stride }
        for index in 0..<2 {
            view[index].mNumberChannels = 1
            view[index].mDataByteSize = UInt32(planeByteCounts[index])
            view[index].mData = UnsafeMutableRawPointer.allocate(byteCount: planeByteCounts[index],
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
}

// MARK: - the tests

@MainActor
final class AutomationEventTests: XCTestCase {

    // MARK: helpers

    /// Runs the main runloop (where the listeners' callbacks land) until
    /// `predicate` holds; false on timeout.
    @discardableResult
    private func pumpMainRunloop(until predicate: () -> Bool,
                                 timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() >= deadline { return false }
            RunLoop.main.run(until: min(Date().addingTimeInterval(0.02), deadline))
        }
        return true
    }

    /// Runs the main runloop for a fixed short span, giving the
    /// dispatcher time to prove the absence of an event.
    private func pumpMainRunloop(duration: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    /// Asserts one recorded event's full identity: the exact event type,
    /// parameter ID, the exact instance the registration referred to,
    /// global scope, element 0, and (optionally) the delivered value.
    private func assertEvent(_ event: AutomationEventRecorder.RecordedEvent,
                             type: UInt32, parameter: AudioUnitParameterID,
                             instance: AudioComponentInstance, value: Float32? = nil,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(event.eventType, type, "event type", file: file, line: line)
        XCTAssertEqual(event.parameterID, parameter, "exact parameter ID", file: file, line: line)
        XCTAssertEqual(event.audioUnit, UInt(bitPattern: instance),
                       "the event carries the exact AudioUnit instance", file: file, line: line)
        XCTAssertEqual(event.scope, kAudioUnitScope_Global, "global scope", file: file, line: line)
        XCTAssertEqual(event.element, 0, "element 0", file: file, line: line)
        if let value {
            XCTAssertEqual(event.value, value, "delivered value", file: file, line: line)
        }
    }

    /// One fresh instance plus one fresh listener with the gesture/value
    /// tuples of `parameters` registered (begin, value change and end for
    /// each).
    private func makeListener(parameters: [AudioUnitParameterID])
        throws -> (box: AutomationInstanceBox, listener: AutomationEventListener) {
        let box = try AutomationInstanceBox()
        let listener = try AutomationEventListener()
        for parameter in parameters {
            for type in [beginParameterChangeGestureEvent, parameterValueChangeEvent,
                         endParameterChangeGestureEvent] {
                try listener.listen(eventType: type, parameter: parameter, on: box.instance)
            }
        }
        return (box, listener)
    }

    // MARK: uiParameterGesture

    func testUiParameterGestureEmitsExactBeginAndEndEdges() throws {
        let parameter = AudioUnitParameterID(CHIMERA_PARAM_VIBRATO_RATE.rawValue)
        let (box, listener) = try makeListener(parameters: [parameter])
        let recorder = listener.recorder

        // The UI's gesture hook: begin, then end, for exactly this
        // engine parameter — and no value event anywhere between.
        box.component.uiParameterGesture(Int32(parameter), .begin)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 1 }),
                      "the begin gesture event arrives")

        box.component.uiParameterGesture(Int32(parameter), .end)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 2 }),
                      "the end gesture event arrives")

        let events = recorder.snapshot
        XCTAssertEqual(events.count, 2, "exactly one begin and one end")
        assertEvent(events[0], type: beginParameterChangeGestureEvent,
                    parameter: parameter, instance: box.instance)
        assertEvent(events[1], type: endParameterChangeGestureEvent,
                    parameter: parameter, instance: box.instance)

        // Out-of-range indices are ignored by the gesture hook: no
        // begin, no end, no value event follows either phase.
        box.component.uiParameterGesture(-1, .begin)
        box.component.uiParameterGesture(Int32(MiniChimeraParameterCatalog.engineParameterCount), .end)
        pumpMainRunloop(duration: 0.2)
        XCTAssertEqual(recorder.snapshot.count, 2, "out-of-range gestures emit nothing")
    }

    // MARK: uiSetParameter

    func testUiSetParameterEmitsExactValueChangesInsideAGesture() throws {
        let parameter = AudioUnitParameterID(CHIMERA_PARAM_GLIDE.rawValue)
        let witness = AudioUnitParameterID(CHIMERA_PARAM_VELUM.rawValue)
        let (box, listener) = try makeListener(parameters: [parameter, witness])
        let recorder = listener.recorder
        let definition = MiniChimeraParameterCatalog.engineDefinitions[Int(parameter)]

        // An in-range value, then a far out-of-range value the engine
        // clamps to the definition's maximum — the accepted (clamped)
        // target is what the mirror and the delivered event carry.
        let inRange = definition.minValue + (definition.maxValue - definition.minValue) * 0.25
        let clampedTarget = definition.maxValue
        let overshoot = definition.maxValue * 4 + 1

        box.component.uiParameterGesture(Int32(parameter), .begin)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 1 }))
        box.component.uiSetParameter(Int32(parameter), inRange)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 2 }))
        box.component.uiSetParameter(Int32(parameter), overshoot)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 3 }))
        box.component.uiParameterGesture(Int32(parameter), .end)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 4 }))

        let events = recorder.events(parameterID: parameter)
        XCTAssertEqual(events.count, 4, "begin, two values, end")
        assertEvent(events[0], type: beginParameterChangeGestureEvent,
                    parameter: parameter, instance: box.instance)
        assertEvent(events[1], type: parameterValueChangeEvent,
                    parameter: parameter, instance: box.instance, value: inRange)
        assertEvent(events[2], type: parameterValueChangeEvent,
                    parameter: parameter, instance: box.instance, value: clampedTarget)
        assertEvent(events[3], type: endParameterChangeGestureEvent,
                    parameter: parameter, instance: box.instance)

        // The mirror holds the last accepted target: what the host's
        // GetParameter answers after the gesture.
        XCTAssertEqual(try box.getParameter(parameter), clampedTarget)

        // A value event goes to the exact parameter alone: the witness
        // parameter (also registered) never hears anything.
        XCTAssertTrue(recorder.events(parameterID: witness).isEmpty,
                      "no event for an unrelated parameter")
    }

    // MARK: uiSetBodyMix

    func testUiSetBodyMixEmitsValueEventsOnlyForChangedSides() throws {
        let gender = AudioUnitParameterID(CHIMERA_PARAM_GENDER.rawValue)
        let age = AudioUnitParameterID(CHIMERA_PARAM_AGE.rawValue)
        let witness = AudioUnitParameterID(CHIMERA_PARAM_GLIDE.rawValue)
        let (box, listener) = try makeListener(parameters: [gender, age, witness])
        let recorder = listener.recorder
        let genderDefinition = MiniChimeraParameterCatalog.engineDefinitions[Int(gender)]
        let ageDefinition = MiniChimeraParameterCatalog.engineDefinitions[Int(age)]

        // A fresh instance seeds the defaults; the body-mix guards are
        // pinned so the definitions really are the blend controls.
        XCTAssertEqual(Int(gender), Int(CHIMERA_PARAM_GENDER.rawValue))
        XCTAssertEqual(Int(age), Int(CHIMERA_PARAM_AGE.rawValue))
        let defaultGender = genderDefinition.defaultValue
        let defaultAge = ageDefinition.defaultValue
        XCTAssertEqual(try box.getParameter(gender), defaultGender)
        XCTAssertEqual(try box.getParameter(age), defaultAge)

        // Re-sending the current mix: both sides clamp to their current
        // values, so not a single event is emitted.
        box.component.uiSetBodyMix(defaultGender, defaultAge)
        pumpMainRunloop(duration: 0.2)
        XCTAssertEqual(recorder.snapshot.count, 0, "an unchanged mix emits nothing")

        // Gender moves alone: exactly one value event, for gender.
        let female = genderDefinition.maxValue
        box.component.uiSetBodyMix(female, defaultAge)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 1 }))
        assertEvent(recorder.events(parameterID: gender).first!,
                    type: parameterValueChangeEvent, parameter: gender,
                    instance: box.instance, value: female)
        XCTAssertEqual(recorder.events(parameterID: age).count, 0, "age did not move")

        // Age moves alone: exactly one value event, for age.
        let child = ageDefinition.maxValue
        box.component.uiSetBodyMix(female, child)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 2 }))
        assertEvent(recorder.events(parameterID: age).first!,
                    type: parameterValueChangeEvent, parameter: age,
                    instance: box.instance, value: child)

        // Both move: two value events, gender first, then age.
        let male = genderDefinition.minValue
        let adult = ageDefinition.minValue
        box.component.uiSetBodyMix(male, adult)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 4 }))
        let both = recorder.snapshot.suffix(2)
        XCTAssertEqual(both.first?.parameterID, gender, "gender is notified first")
        XCTAssertEqual(both.last?.parameterID, age, "age follows")
        for event in both {
            assertEvent(event, type: parameterValueChangeEvent,
                        parameter: event.parameterID, instance: box.instance,
                        value: event.parameterID == gender ? male : adult)
        }

        // Clamping: gender 5 clamps to 1 — a real change from male (0),
        // so gender emits once with the clamped value; age (already
        // adult) emits nothing (its two moves were its own two steps
        // above).
        box.component.uiSetBodyMix(5.0, adult)
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 5 }))
        let clampedEvent = recorder.events(parameterID: gender).last!
        assertEvent(clampedEvent, type: parameterValueChangeEvent, parameter: gender,
                    instance: box.instance, value: genderDefinition.maxValue)
        XCTAssertEqual(recorder.events(parameterID: age).count, 2,
                       "the clamped mix moved no age side")

        // Re-sending the same clamped mix changes nothing after
        // clamping: no event at all.
        box.component.uiSetBodyMix(5.0, adult)
        pumpMainRunloop(duration: 0.2)
        XCTAssertEqual(recorder.snapshot.count, 5, "an unchanged-after-clamping mix emits nothing")

        // The body-mix path emits value events only — never a gesture
        // edge (gestures belong to uiParameterGesture), and never an
        // event for an unrelated parameter.
        XCTAssertTrue(recorder.snapshot.allSatisfy { $0.eventType == parameterValueChangeEvent },
                      "body mix emits value events only")
        XCTAssertTrue(recorder.events(parameterID: witness).isEmpty,
                      "no event for an unrelated parameter")
    }

    // MARK: uiSelectPhoneme

    func testUiSelectPhonemeEmitsOneShotBeginValueEnd() throws {
        let pronunciation = MiniChimeraParameterCatalog.pronunciationAddress
        let witness = AudioUnitParameterID(CHIMERA_PARAM_GENDER.rawValue)
        let (box, listener) = try makeListener(parameters: [pronunciation, witness])
        let recorder = listener.recorder
        guard let sh = Pronunciation(twoLetter: "SH") else {
            return XCTFail("SH is a catalog symbol")
        }

        // One selection is one editing gesture: begin, the exact value
        // event (the catalog index), end — in that order, for the
        // pronunciation parameter alone.
        box.component.uiSelectPhoneme("SH")
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 3 }),
                      "begin, value and end arrive")
        let first = recorder.events(parameterID: pronunciation)
        XCTAssertEqual(first.count, 3)
        assertEvent(first[0], type: beginParameterChangeGestureEvent,
                    parameter: pronunciation, instance: box.instance)
        assertEvent(first[1], type: parameterValueChangeEvent,
                    parameter: pronunciation, instance: box.instance,
                    value: Float32(sh.rawValue))
        assertEvent(first[2], type: endParameterChangeGestureEvent,
                    parameter: pronunciation, instance: box.instance)

        // Re-selecting the same phoneme is another accepted selection:
        // another one-shot triple, same shape.
        box.component.uiSelectPhoneme("SH")
        XCTAssertTrue(pumpMainRunloop(until: { recorder.snapshot.count == 6 }))
        let second = recorder.events(parameterID: pronunciation).suffix(3)
        XCTAssertEqual(second.count, 3)
        assertEvent(second[second.startIndex], type: beginParameterChangeGestureEvent,
                    parameter: pronunciation, instance: box.instance)
        assertEvent(second[second.startIndex + 1], type: parameterValueChangeEvent,
                    parameter: pronunciation, instance: box.instance,
                    value: Float32(sh.rawValue))
        assertEvent(second[second.startIndex + 2], type: endParameterChangeGestureEvent,
                    parameter: pronunciation, instance: box.instance)

        // An unknown symbol changes nothing: no selection, no events.
        box.component.uiSelectPhoneme("QZ")
        pumpMainRunloop(duration: 0.2)
        XCTAssertEqual(recorder.snapshot.count, 6, "an unknown symbol emits nothing")
        XCTAssertTrue(recorder.events(parameterID: witness).isEmpty,
                      "the selection never touches engine parameters")
        XCTAssertEqual(try box.getParameter(pronunciation), Float32(sh.rawValue))
    }

    /// The UI selection still drives the six-message pronunciation NRPN
    /// through the render cycle's MIDI output — the behavior the
    /// automation events must not disturb. Driven through the real
    /// dispatch: the host declares its MIDI protocol first, installs the
    /// event-list output block (property 63), initializes, selects and
    /// renders. The macOS dispatch's MIDI router re-segments the
    /// component's one six-packet list into per-packet host calls (the
    /// component itself emits exactly one list — pinned by
    /// MiniChimeraEventListTests), so the assertion is the concatenated
    /// message stream, not the call count.
    func testUiSelectPhonemeStillEmitsThePronunciationNrpnAtRender() throws {
        let box = try AutomationInstanceBox()
        guard let sh = Pronunciation(twoLetter: "SH") else {
            return XCTFail("SH is a catalog symbol")
        }

        // The host declares MIDI 1.0 before installing the output
        // callback (the SDK-documented host setup order; without it the
        // dispatch's MIDI router refuses the 63 set with 'unimp').
        var hostMIDIProtocol: UInt32 = 1
        let protocolStatus = withUnsafePointer(to: &hostMIDIProtocol) { raw in
            AudioUnitSetProperty(box.instance, kAudioUnitProperty_HostMIDIProtocol,
                                 kAudioUnitScope_Global, 0, UnsafeRawPointer(raw),
                                 UInt32(MemoryLayout<UInt32>.size))
        }
        XCTAssertEqual(protocolStatus, noErr)

        // The host-side event-list output block (property 63); the test
        // keeps the block alive (the component borrows it, never
        // consumes it).
        let midiRecorder = AutomationMIDIOutputRecorder()
        let block: @convention(block) (AUEventSampleTime, UInt8, UnsafePointer<MIDIEventList>?) -> OSStatus =
            { time, cable, list in
                midiRecorder.record(time, cable, list)
                return noErr
            }
        let blockHolder = unsafeBitCast(block, to: AnyObject.self)
        var blockPointer = Unmanaged.passUnretained(blockHolder).toOpaque()
        let installStatus = withUnsafePointer(to: &blockPointer) { raw in
            AudioUnitSetProperty(box.instance, kAudioUnitProperty_MIDIOutputEventListCallback,
                                 kAudioUnitScope_Global, 0, UnsafeRawPointer(raw),
                                 UInt32(MemoryLayout<UnsafeRawPointer>.size))
        }
        XCTAssertEqual(installStatus, noErr)

        XCTAssertEqual(AudioUnitInitialize(box.instance), noErr)

        box.component.uiSelectPhoneme("SH")

        let buffers = AutomationRenderBox(frameCapacity: 256)
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = 44100
        timestamp.mFlags = AudioTimeStampFlags.sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        XCTAssertEqual(AudioUnitRender(box.instance, &flags, &timestamp, 0, 256, buffers.list),
                       noErr)

        // The pronunciation NRPN of that render cycle: the six messages
        // for SH, channel 0, exactly as ChimeraCore's encoder spells
        // them, delivered in order at the render call's sample time on
        // output number 0.
        let expectedWords = PronunciationNRPN.messages(for: sh, channel: 0).map {
            automationUmp(status: $0.status, controller: $0.controller, value: $0.value)
        }
        let calls = midiRecorder.snapshot
        XCTAssertFalse(calls.isEmpty, "the MIDI output block was called")
        XCTAssertEqual(calls.first?.sampleTime, 44100, "the render call's sample time")
        XCTAssertTrue(calls.allSatisfy { $0.cable == 0 }, "output number 0")
        XCTAssertEqual(calls.flatMap(\.words), expectedWords,
                       "the six UMP words in protocol order")
    }

    // MARK: host-originated automation

    /// A host-originated parameter write (the SetParameter dispatch
    /// entry) never notifies: automation the host itself originates must
    /// never echo back as events.
    func testHostOriginatedParameterWritesNeverNotify() throws {
        let parameter = AudioUnitParameterID(CHIMERA_PARAM_GLIDE.rawValue)
        let (box, listener) = try makeListener(parameters: [parameter])
        let recorder = listener.recorder
        let definition = MiniChimeraParameterCatalog.engineDefinitions[Int(parameter)]
        let offDefault = definition.defaultValue < definition.maxValue
            ? definition.maxValue : definition.minValue

        XCTAssertEqual(AudioUnitSetParameter(box.instance, parameter, kAudioUnitScope_Global, 0,
                                             offDefault, 0), noErr)
        XCTAssertEqual(try box.getParameter(parameter), offDefault,
                       "the host write landed in the mirror")
        pumpMainRunloop(duration: 0.3)
        XCTAssertEqual(recorder.snapshot.count, 0,
                      "a host-originated write emits no gesture or value event")
    }

    // MARK: saved-state / preset restoration

    /// Preset restoration keeps the AnyParameter broadcast: applying the
    /// default preset still notifies old-style parameter listeners (the
    /// only API the broadcast addresses) for every parameter — the value
    /// each listener receives is the restored default.
    func testPresetRestorationStillBroadcastsAnyParameter() throws {
        let box = try AutomationInstanceBox()
        let parameter = AudioUnitParameterID(CHIMERA_PARAM_GLIDE.rawValue)
        let definition = MiniChimeraParameterCatalog.engineDefinitions[Int(parameter)]
        let offDefault = definition.defaultValue < definition.maxValue
            ? definition.maxValue : definition.minValue

        // The old-style listener (AUListenerCreate + AUListenerAddParameter,
        // the pre-event API the AnyParameter broadcast speaks to).
        let oldRecorder = OldParameterRecorder()
        let refcon = Unmanaged.passUnretained(oldRecorder).toOpaque()
        var created: AUParameterListenerRef?
        let createStatus = AUListenerCreate(oldParameterListenerProc, refcon,
                                            RunLoop.main.getCFRunLoop(),
                                            "kCFRunLoopDefaultMode" as CFString,
                                            0.01, &created)
        guard createStatus == noErr, let oldListener = created else {
            return XCTFail("AUListenerCreate failed (\(createStatus))")
        }
        defer { AUListenerDispose(oldListener) }
        var interest = AudioUnitParameter(mAudioUnit: box.instance,
                                          mParameterID: parameter,
                                          mScope: kAudioUnitScope_Global,
                                          mElement: 0)
        XCTAssertEqual(AUListenerAddParameter(oldListener, nil, &interest), noErr)

        // Move the parameter off its default through the host's own
        // write path: that must stay silent for the old listener too.
        XCTAssertEqual(AudioUnitSetParameter(box.instance, parameter, kAudioUnitScope_Global, 0,
                                             offDefault, 0), noErr)
        pumpMainRunloop(duration: 0.2)
        XCTAssertEqual(oldRecorder.snapshot.count, 0,
                       "a host-originated write does not broadcast")

        // Apply the "Default" present-preset: every parameter restates
        // at once, which is exactly what the AnyParameter broadcast is
        // reserved for.
        var preset = AUPreset(presetNumber: 0,
                              presetName: Unmanaged.passUnretained("Default" as CFString))
        let status = withUnsafePointer(to: &preset) { raw in
            AudioUnitSetProperty(box.instance, kAudioUnitProperty_PresentPreset,
                                  kAudioUnitScope_Global, 0, UnsafeRawPointer(raw),
                                  UInt32(MemoryLayout<AUPreset>.size))
        }
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(try box.getParameter(parameter), definition.defaultValue,
                       "the preset restored the parameter's default")

        XCTAssertTrue(pumpMainRunloop(until: { oldRecorder.snapshot.count == 1 }),
                      "the AnyParameter broadcast reaches the old-style listener")
        XCTAssertEqual(oldRecorder.snapshot.count, 1, "exactly one broadcast callback")
        XCTAssertEqual(oldRecorder.snapshot.first?.parameterID, parameter)
        XCTAssertEqual(oldRecorder.snapshot.first?.value, definition.defaultValue,
                       "the broadcast carries the restored default value")
    }
}
