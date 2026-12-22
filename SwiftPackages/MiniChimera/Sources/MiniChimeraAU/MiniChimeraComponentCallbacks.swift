/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * The mc_* callbacks declared in ChimeraComponent.h: pure ABI bridges
 * from the C dispatch shim to MiniChimeraComponent. Unmanaged discipline:
 * mc_construct returns the object +1 (passRetained); mc_destruct consumes
 * that retain (release); every other callback borrows (takeUnretained),
 * which the shim guarantees is alive between Open and Close.
 *
 * The CA_REALTIME_API entries (getParameter, setParameter, render,
 * scheduleParameters, midiEvent, sysEx) are direct, allocation-free
 * forwards into the component's realtime-safe surface.
 */

import AudioToolbox
import ChimeraComponent

// MARK: - impl pointer helpers

private func component(from impl: UnsafeMutableRawPointer?) -> MiniChimeraComponent? {
    impl.map { Unmanaged<MiniChimeraComponent>.fromOpaque($0).takeUnretainedValue() }
}

// MARK: - lifecycle

/// Open: constructs the implementation object and returns it retained
/// (+1); the shim stores the raw pointer. `inSelf` is the shim's instance
/// struct — opaque here, never dereferenced.
@_cdecl("mc_construct")
public func mc_construct(_ inSelf: UnsafeMutableRawPointer?,
                         _ instance: AudioComponentInstance) -> UnsafeMutableRawPointer? {
    Unmanaged.passRetained(MiniChimeraComponent(hostInstance: instance)).toOpaque()
}

/// Close: consumes the retain returned by mc_construct, after the shim
/// unregistered the instance and before it frees the instance struct.
@_cdecl("mc_destruct")
public func mc_destruct(_ impl: UnsafeMutableRawPointer?) {
    guard let impl else { return }
    let component = Unmanaged<MiniChimeraComponent>.fromOpaque(impl).takeUnretainedValue()
    component.teardown()
    Unmanaged<MiniChimeraComponent>.fromOpaque(impl).release()
}

/// kAudioUnitInitializeSelect.
@_cdecl("mc_initialize")
public func mc_initialize(_ impl: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.initializeUnit()
}

/// kAudioUnitUninitializeSelect.
@_cdecl("mc_uninitialize")
public func mc_uninitialize(_ impl: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.uninitializeUnit()
}

// MARK: - properties

/// kAudioUnitGetPropertyInfoSelect.
@_cdecl("mc_getPropertyInfo")
public func mc_getPropertyInfo(_ impl: UnsafeMutableRawPointer?, _ prop: AudioUnitPropertyID,
                               _ scope: AudioUnitScope, _ elem: AudioUnitElement,
                               _ outDataSize: UnsafeMutablePointer<UInt32>?,
                               _ outWritable: UnsafeMutablePointer<DarwinBoolean>?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.propertyInfo(id: prop, scope: scope, element: elem,
                                  outDataSize: outDataSize, outWritable: outWritable)
}

/// kAudioUnitGetPropertySelect.
@_cdecl("mc_getProperty")
public func mc_getProperty(_ impl: UnsafeMutableRawPointer?, _ inID: AudioUnitPropertyID,
                           _ inScope: AudioUnitScope, _ inElement: AudioUnitElement,
                           _ outData: UnsafeMutableRawPointer?, _ ioDataSize: UnsafeMutablePointer<UInt32>?) -> OSStatus {
    guard let component = component(from: impl), let outData, let ioDataSize else {
        return kAudio_ParamError
    }
    return component.getProperty(id: inID, scope: inScope, element: inElement,
                                 outData: outData, ioDataSize: ioDataSize)
}

/// kAudioUnitSetPropertySelect.
@_cdecl("mc_setProperty")
public func mc_setProperty(_ impl: UnsafeMutableRawPointer?, _ inID: AudioUnitPropertyID,
                           _ inScope: AudioUnitScope, _ inElement: AudioUnitElement,
                           _ inData: UnsafeRawPointer?, _ inDataSize: UInt32) -> OSStatus {
    guard let component = component(from: impl), let inData else { return kAudio_ParamError }
    return component.setProperty(id: inID, scope: inScope, element: inElement,
                                 inData: inData, dataSize: inDataSize)
}

// MARK: - parameters (realtime safe)

/// kAudioUnitGetParameterSelect.
@_cdecl("mc_getParameter")
public func mc_getParameter(_ impl: UnsafeMutableRawPointer?, _ inID: AudioUnitParameterID,
                            _ inScope: AudioUnitScope, _ inElement: AudioUnitElement,
                            _ outValue: UnsafeMutablePointer<AudioUnitParameterValue>?) -> OSStatus {
    guard let component = component(from: impl), let outValue else { return kAudio_ParamError }
    return component.getParameter(id: inID, scope: inScope, element: inElement, outValue: outValue)
}

/// kAudioUnitSetParameterSelect.
@_cdecl("mc_setParameter")
public func mc_setParameter(_ impl: UnsafeMutableRawPointer?, _ inID: AudioUnitParameterID,
                            _ inScope: AudioUnitScope, _ inElement: AudioUnitElement,
                            _ inValue: AudioUnitParameterValue,
                            _ inBufferOffsetInFrames: UInt32) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.setParameter(id: inID, scope: inScope, element: inElement,
                                  value: inValue, bufferOffset: inBufferOffsetInFrames)
}

/// kAudioUnitResetSelect.
@_cdecl("mc_reset")
public func mc_reset(_ impl: UnsafeMutableRawPointer?, _ inScope: AudioUnitScope,
                     _ inElement: AudioUnitElement) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.resetUnit(scope: inScope, element: inElement)
}

// MARK: - property listeners

/// kAudioUnitAddPropertyListenerSelect.
@_cdecl("mc_addPropertyListener")
public func mc_addPropertyListener(_ impl: UnsafeMutableRawPointer?, _ prop: AudioUnitPropertyID,
                                   _ proc: AudioUnitPropertyListenerProc?,
                                   _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.addPropertyListener(id: prop, proc: proc, userData: userData)
}

/// kAudioUnitRemovePropertyListenerSelect.
@_cdecl("mc_removePropertyListener")
public func mc_removePropertyListener(_ impl: UnsafeMutableRawPointer?, _ prop: AudioUnitPropertyID,
                                      _ proc: AudioUnitPropertyListenerProc?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.removePropertyListener(id: prop, proc: proc)
}

/// kAudioUnitRemovePropertyListenerWithUserDataSelect.
@_cdecl("mc_removePropertyListenerWithUserData")
public func mc_removePropertyListenerWithUserData(_ impl: UnsafeMutableRawPointer?, _ prop: AudioUnitPropertyID,
                                                   _ proc: AudioUnitPropertyListenerProc?,
                                                   _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.removePropertyListener(id: prop, proc: proc, userData: userData)
}

// MARK: - render

/// kAudioUnitRenderSelect.
@_cdecl("mc_render")
public func mc_render(_ impl: UnsafeMutableRawPointer?,
                      _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>?,
                      _ inTimeStamp: UnsafePointer<AudioTimeStamp>?,
                      _ inOutputBusNumber: UInt32, _ inNumberFrames: UInt32,
                      _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.render(ioActionFlags: ioActionFlags, timeStamp: inTimeStamp,
                            bus: inOutputBusNumber, frames: inNumberFrames, ioData: ioData)
}

/// kAudioUnitAddRenderNotifySelect.
@_cdecl("mc_addRenderNotify")
public func mc_addRenderNotify(_ impl: UnsafeMutableRawPointer?, _ proc: AURenderCallback?,
                               _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.addRenderNotify(proc: proc, userData: userData)
}

/// kAudioUnitRemoveRenderNotifySelect.
@_cdecl("mc_removeRenderNotify")
public func mc_removeRenderNotify(_ impl: UnsafeMutableRawPointer?, _ proc: AURenderCallback?,
                                   _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    return component.removeRenderNotify(proc: proc, userData: userData)
}

/// kAudioUnitScheduleParametersSelect.
@_cdecl("mc_scheduleParameters")
public func mc_scheduleParameters(_ impl: UnsafeMutableRawPointer?,
                                  _ events: UnsafePointer<AudioUnitParameterEvent>?,
                                  _ numEvents: UInt32) -> OSStatus {
    guard let component = component(from: impl) else { return kAudio_ParamError }
    guard let events, numEvents > 0 else { return numEvents == 0 ? noErr : kAudio_ParamError }
    return component.scheduleParameters(events: events, count: numEvents)
}

// MARK: - MusicDevice (realtime safe)

/// kMusicDeviceSysExSelect: ignored (MIDI 1.0 channel voice only).
@_cdecl("mc_sysEx")
public func mc_sysEx(_ impl: UnsafeMutableRawPointer?, _ inData: UnsafePointer<UInt8>?,
                     _ inLength: UInt32) -> OSStatus {
    guard component(from: impl) != nil else { return kAudio_ParamError }
    return noErr
}

/// kMusicDeviceMIDIEventListSelect (0x0107). Required on modern macOS: the
/// system's AU dispatch delivers host MIDI exclusively through this entry.
@_cdecl("mc_midiEventList")
public func mc_midiEventList(_ impl: UnsafeMutableRawPointer?, _ inOffsetSampleFrame: UInt32,
                             _ inEventList: UnsafePointer<MIDIEventList>?) -> OSStatus {
    guard let component = component(from: impl), let list = inEventList else {
        return kAudio_ParamError
    }
    return component.midiEventList(offset: inOffsetSampleFrame, events: list)
}
