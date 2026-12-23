// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// MiniChimeraViewModel — the engine bridge the shared ChimeraUI drives
// through its MCUIHost callbacks (Sources/ChimeraUI/include/ChimeraUI.h).
//
// MiniChimeraView fills an MCUIHost with @convention(c) shims that forward
// every callback to a conformer of this protocol, so a conformer is exactly
// "the host side of the AU": parameter / pitch / body-mix access to the
// render-thread engine (or its NRPN command stream), the selected-phoneme
// mirror, the phoneme preview holds and the bounded-rate head build.
//
// Threading: every method is called on the process main thread only (the
// ChimeraUI threading model — the UI never touches the render thread; the
// render-thread engine is driven only by the conformer's own command
// stream). The protocol is @MainActor; MiniChimeraView's C shims enter it
// through MainActor.assumeIsolated.
//
// Mirror contract (ChimeraUI.h "automatic sync" + "Queued commands"): every
// mcui_frame first re-reads this protocol's getters into the view's mirrors,
// and the sync never writes back, so it cannot loop. A conformer updates its
// mirrors OPTIMISTICALLY ON ENQUEUE: when uiSetParameter / uiSetBodyMix /
// uiSetPitch / uiSelectPhoneme / uiStartPreview / uiStopPreview runs, the
// conformer immediately records what its uiGetParameter / uiGetPitch /
// uiGetPhoneme will return — before the command reaches the render thread —
// so a UI-originated control never snaps back while its command is in
// flight.

import ChimeraEngine

/// The AU-side engine access behind one ChimeraUI view.
///
/// Conformed to by the plugin's engine bridge; held strongly by
/// `MiniChimeraView`. Method names mirror the MCUIHost fields one to one
/// (minus the leading `ui`), with the engine's public semantics:
/// parameter indices are ChimeraParameter values, gender/age and all
/// parameter values arrive engine-range-clamped, pitch is Hz (> 0,
/// finite).
@MainActor
public protocol MiniChimeraViewModel: AnyObject {
    /// Current value of the engine parameter `parameter` (a ChimeraParameter
    /// index). Read at UI init and after the host applies changes. Mirrors
    /// `MCUIHost.get_parameter`.
    func uiGetParameter(_ parameter: Int32) -> Float

    /// Apply a parameter change. The engine range-clamps; the conformer
    /// forwards the value to the render-thread engine / NRPN stream and
    /// updates its `uiGetParameter` mirror optimistically on enqueue.
    /// Mirrors `MCUIHost.set_parameter`.
    func uiSetParameter(_ parameter: Int32, _ value: Float)

    /// An exact AU automation gesture was observed in the UI for
    /// `parameter`: `.begin` when a UI gesture starts editing it, `.end`
    /// when the gesture stops. The conformer notifies the AU host's
    /// automation system (begin/end gesture events) for exactly this
    /// parameter and phase — and writes to no mirror: the parameter value
    /// itself always travels through uiSetParameter alone, so a gesture
    /// notification never optimistically records state. Mirrors
    /// `MCUIHost.parameter_gesture`.
    func uiParameterGesture(_ parameter: Int32, _ phase: MiniChimeraParameterGesturePhase)

    /// Set both blend controls atomically: gender 0 male -> 1 female, age
    /// 0 adult -> 1 child (chimera_set_body_mix semantics). Mirrors
    /// `MCUIHost.set_body_mix`.
    func uiSetBodyMix(_ gender: Float, _ age: Float)

    /// Current fundamental frequency in Hz (finite, > 0). Mirrors
    /// `MCUIHost.get_pitch`.
    func uiGetPitch() -> Float

    /// Set the fundamental frequency in Hz (finite, > 0); updates the
    /// `uiGetPitch` mirror optimistically on enqueue. Mirrors
    /// `MCUIHost.set_pitch`.
    func uiSetPitch(_ hz: Float)

    /// The engine phoneme catalog index (0 ..< chimera_phoneme_count(),
    /// raw `Pronunciation` index) of the currently selected phoneme: the
    /// conformer's mirror of what uiSelectPhoneme delivered and of
    /// incoming pronunciation NRPNs. The per-frame sync adopts it into
    /// the view without emitting uiSelectPhoneme; out-of-range values
    /// are ignored by the UI. Mirrors `MCUIHost.get_phoneme`.
    func uiGetPhoneme() -> Int32

    /// A phoneme was selected in the UI: `symbol` is the phoneme's
    /// canonical IPA (e.g. "tʃ", "ɝ", "aʊ"), NUL-terminated UTF-8 from
    /// the C host callback. The conformer emits the pronunciation NRPN
    /// (the standalone host no-ops) and updates its uiGetPhoneme mirror
    /// optimistically on enqueue. Mirrors `MCUIHost.select_phoneme`.
    func uiSelectPhoneme(_ symbol: String)

    /// Begin sounding the phoneme `symbol` (canonical IPA) at `hz`.
    /// Returns 0 when accepted (the UI then shows the hold as active),
    /// non-zero on rejection (chimera_start semantics). Mirrors
    /// `MCUIHost.start_preview`.
    func uiStartPreview(_ symbol: String, _ hz: Float) -> Int32

    /// Stop the current phoneme (adds the release behaviour). Mirrors
    /// `MCUIHost.stop_preview`.
    func uiStopPreview()

    /// True while a phoneme is sounding (held or within a tap's intrinsic
    /// span). Mirrors `MCUIHost.is_started`.
    func uiIsStarted() -> Bool

    /// Build the 2D midsagittal head for the current articulation into `out`
    /// (chimera_build_head semantics: 0 on success; the buffer holds
    /// CHIMERA_HEAD_POINTS points). Called at a bounded rate from the UI
    /// frame, on the main thread. Mirrors `MCUIHost.build_head`.
    ///
    /// `ChimeraHead` is the engine's public C API struct (chimera.h),
    /// imported through the ChimeraEngine module.
    func uiBuildHead(_ out: UnsafeMutablePointer<ChimeraHead>) -> Int32
}
