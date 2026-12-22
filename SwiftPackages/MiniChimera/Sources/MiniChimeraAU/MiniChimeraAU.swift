/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * MiniChimeraAU — the AUv2 component target.
 *
 * Pieces (all in this target):
 *   - MiniChimeraComponent: the AudioUnit implementation class behind the
 *     ChimeraComponent.c dispatch shim — properties, parameters,
 *     MusicDevice events, the render path, listener registration and the
 *     MiniChimeraViewModel surface the Cocoa view drives.
 *   - MiniChimeraComponentCallbacks: the 19 @_cdecl mc_* callbacks the
 *     C shim forwards to (see Sources/ChimeraComponent/include/
 *     ChimeraComponent.h for the ABI contract).
 *   - MiniChimeraViewFactory: the AUCocoaUIBase view factory published
 *     through kAudioUnitProperty_CocoaUI.
 *   - MiniChimeraParameters / MiniChimeraSavedState: the stable
 *     parameter catalog and the validated saved-state format.
 *   - MiniChimeraViewModel: the main-thread model protocol the shared
 *     ChimeraUI view drives; MiniChimeraComponent conforms to it.
 *   - MiniChimeraView: the AppKit host view.
 */

import ChimeraAudio
import ChimeraComponent
import ChimeraCore
import ChimeraEngine
