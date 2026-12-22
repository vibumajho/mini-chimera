// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// MiniChimeraParameterGesturePhase — the editing-gesture phase the shared
// ChimeraUI reports through MCUIHost.parameter_gesture (Sources/ChimeraUI)
// and the AU implementation turns into host automation events
// (MiniChimeraComponent.uiParameterGesture).
//
// The AUv2 automation contract behind the type: a host in Touch or Latch
// mode records UI automation only between a
// kAudioUnitEvent_BeginParameterChangeGesture and an
// kAudioUnitEvent_EndParameterChangeGesture event for exactly that
// parameter, with kAudioUnitEvent_ParameterValueChange events in between
// carrying the values. The value events always travel through
// uiSetParameter / uiSetBodyMix / uiSelectPhoneme alone; a gesture
// notification itself writes no state and no mirror — the parameter value
// never rides a gesture.

/// The phase of one editing gesture on a single parameter, mirroring
/// `MCUIHost.parameter_gesture` (the C ABI passes 0 for `.begin`, 1 for
/// `.end`).
public enum MiniChimeraParameterGesturePhase {
    /// The user started editing the parameter (e.g. mouse-down on the
    /// control): the AU notifies
    /// `kAudioUnitEvent_BeginParameterChangeGesture`.
    case begin
    /// The user stopped editing the parameter (e.g. mouse-up): the AU
    /// notifies `kAudioUnitEvent_EndParameterChangeGesture`.
    case end
}

extension MiniChimeraViewModel {
    /// Conformers that do not bridge UI gestures into a host's automation
    /// system (the smoke tests' probe model, a standalone host) ignore
    /// gestures by default; the AU implementation overrides this with the
    /// real gesture notifications.
    @MainActor
    public func uiParameterGesture(_ parameter: Int32, _ phase: MiniChimeraParameterGesturePhase) {}
}
