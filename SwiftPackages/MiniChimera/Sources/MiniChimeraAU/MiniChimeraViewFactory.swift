/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * MiniChimeraViewFactory — the Cocoa view factory a host instantiates
 * through kAudioUnitProperty_CocoaUI's
 * `mCocoaAUViewClass = "MiniChimeraViewFactory"`. Hosts create the class
 * by name from the component bundle and message it with the
 * AUCocoaUIBase/AUCocoaUIView selectors on the main thread.
 *
 * The AUCocoaUIBase ObjC protocol itself is not importable into Swift on
 * this SDK (it is not exposed through any Swift module), so the factory
 * implements its contract by selector: interfaceVersion, description,
 * and uiViewForAudioUnit:withSize: — the shape hosts call through the
 * ObjC runtime after resolving the class by name.
 */

import AppKit
import AudioToolbox
import ChimeraComponent

/// The Cocoa view factory: one unique view per call, each holding its
/// model (the component) strongly; the returned view carries a +1
/// autorelease reference, per the AUCocoaUIBase contract.
@objc(MiniChimeraViewFactory)
public final class MiniChimeraViewFactory: NSObject {

    /// AUCocoaUIBase interfaceVersion: 0 for macOS 10.3 and later.
    @objc
    public func interfaceVersion() -> UInt32 {
        0
    }

    /// The factory name hosts display (AUCocoaUIBase asks implementers to
    /// override description).
    public override var description: String {
        "Mini Chimera"
    }

    /// AUCocoaUIView uiViewForAudioUnit:withSize: creates one unique view
    /// for `inAudioUnit`: resolves the host's AudioComponentInstance back
    /// to the component implementation and builds a MiniChimeraView on
    /// it. A foreign or closed unit yields nil (the host falls back to
    /// its generic view). Whether a view ever initializes GL is the
    /// view's own gating: it does not while hidden.
    @objc
    public func uiViewForAudioUnit(_ inAudioUnit: AudioUnit,
                                   withSize inPreferredSize: NSSize) -> NSView? {
        // Snapshot the non-Sendable handle as its integer bits for the
        // main-actor hop, then rebuild the handle inside.
        let instanceBits = UInt(bitPattern: inAudioUnit)
        return MainActor.assumeIsolated {
            let handle = AudioComponentInstance(bitPattern: instanceBits)
            guard let raw = ChimeraComponentGetImplementation(handle) else { return nil }
            let component = Unmanaged<MiniChimeraComponent>.fromOpaque(raw).takeUnretainedValue()
            return MiniChimeraView(model: component)
        }
    }
}
