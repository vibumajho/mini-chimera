// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// MiniChimeraView — the production AppKit host for the shared Zig/raylib UI
// (ChimeraUI: Sources/ChimeraUI/include/ChimeraUI.h, backed by the custom
// macOS raylib backend plugin/raylib/rcore_auhost.c).
//
// One AppKit NSView per AU view. Every view owns its MCUI instance, its
// CoreData + raygui-cursor snapshot, its own NSOpenGLContext permanently
// attached to the view, and its pending-input queue; everything else is
// process-shared through the MCUIRenderer singleton below:
//
//   - A persistent primary NSOpenGLContext for the whole process, created
//     lazily on the first visible draw. It owns the one-time raylib
//     initialization and the shared GL object group; each view's own
//     NSOpenGLContext is created with the same pixel format and share:
//     primary, and stays attached to that view for its lifetime. Frames
//     only make the drawing view's own context current — no shared context
//     is retargeted between views. A view's context is detached only when
//     that view tears down; the primary context stays alive until the last
//     view tears down.
//   - The one-time mcui_platform_init / baseline CoreData snapshot / shared
//     view count / mcui_platform_close after the last view tears down.
//   - The process-global @convention(c) swap callback, which presents by
//     flushing whatever context is current (the drawing view's own context).
//
// Frame protocol per visible view (all on the main thread, matching
// ChimeraUI.h "AU per-view frame protocol"): make this view's own context
// current; import this view's snapshot and raygui cursor state; set the
// viewport to the fixed logical 640x400 (mcui_set_viewport reapplies the
// required non-shared GL state for the current view context); drain this
// view's pending input; mcui_frame(dt); mcui_platform_finish_frame (swap +
// input latch); export snapshot and cursor state back.
//
// Drawing is skipped unless the view is on screen: not hidden (nor under a
// hidden ancestor), attached to a superview and window, the window visible
// and not miniaturized, and the bounds exactly the fixed logical size with a
// non-empty visibleRect. Nothing of raylib is
// initialized while invisible: the primary context, mcui_platform_init and
// the per-view MCUI all come into existence on the first visible draw.
//
// While visible, a main-runloop repeating Timer (added in the .common mode,
// block-based, weakly capturing the view — no retain cycle) marks the view
// for display at 60 Hz. On becoming hidden the timer is invalidated and
// mcui_cancel runs (stopping the UI's own preview; the host's MIDI/audio
// keeps flowing), tracked buttons/keys are released and stale pending
// positions are dropped; on becoming visible again the view resumes from its
// snapshots — same parameters, same editors, same popups.
//
// Input mirrors raylib's GLFW callback semantics (the mcui_inject_* events
// in ChimeraUI.h): the view queues AppKit mouse move/button/wheel, key
// down/up/repeat, typed Unicode characters, and first-responder/cursor
// focus transitions in flipped view coordinates, and the frame drains them
// right before mcui_frame. Mouse moves coalesce (latest position wins) and
// the wheel accumulates; button and key transitions are never dropped.
// macOS virtual key codes map onto raylib's KeyboardKey constants (the
// numeric editors' digits, minus, period, %, Enter, Backspace, arrows, tab,
// Shift and the other text-editing keys), and the event's printable text
// characters (C0 controls, DEL and AppKit's function-key range excluded)
// are injected as Unicode codepoints so layout-dependent glyphs reach raygui.
//
// The frame's requested raylib cursor is read back after mcui_frame
// (mcui_platform_mouse_cursor; the request rides each view's CORE
// snapshot) and stored per view. The native NSCursor — .operationNotAllowed
// over the dormant body-mix controls, .arrow otherwise — is mirrored only
// by the view currently containing the pointer, reasserted on AppKit
// cursorUpdate even when the request and owner are unchanged, and restored
// to .arrow on exit/teardown when that view had actually applied the
// not-allowed cursor.

import AppKit
import ChimeraEngine
import ChimeraUI

// ---------------------------------------------------------------------------
// Fixed logical size
// ---------------------------------------------------------------------------

/// The UI's fixed logical size (gui/src/ui.zig window_w/window_h = 640x400,
/// exported through mcui_preferred_width/height). Queried from the library
/// once, on the main thread, with the documented size as the fallback so the
/// view still lays out correctly if the library reports nothing.
@MainActor
private enum MCUIFixedSize {
    static let size: NSSize = {
        let width = mcui_preferred_width()
        let height = mcui_preferred_height()
        if width > 0, height > 0 {
            return NSSize(width: CGFloat(width), height: CGFloat(height))
        }
        return NSSize(width: 640, height: 400)
    }()
}

// ---------------------------------------------------------------------------
// MCUIHost C shims
// ---------------------------------------------------------------------------

/// A value carried across an assumeIsolated boundary (raw C pointers, the
/// untyped host context's object, notification objects). @unchecked Sendable
/// is honest here: the ChimeraUI threading model guarantees the host
/// callbacks run on the process main thread only, and the NotificationCenter
/// observers below are registered with queue: .main, so every boxed value is
/// created and consumed on the main thread alone.
private struct MainThreadBox<Value>: @unchecked Sendable {
    let value: Value?
}

/// @convention(c) shims from MCUIHost's C ABI to MiniChimeraViewModel.
///
/// The context pointer is the view's model, passed with Unmanaged passRetained
/// (the +1 is released by MiniChimeraView.teardown right after mcui_destroy,
/// the last moment the C-side host copy can still call it). There is no
/// retain cycle: the model never references the view or the C host copy.
///
/// Every callback runs on the process main thread only (the ChimeraUI
/// threading model), so each enters the model's MainActor isolation through
/// MainActor.assumeIsolated.
///
/// These are static let closure literals with explicit @convention(c)
/// signatures (noncapturing): Swift forms C function pointers only from
/// funcs or literal closures, and the explicit type documents exactly which
/// imported MCUIHost field signature each shim must match. If the C header
/// changes a field signature, adjust the shim — the assignments in
/// MiniChimeraView.createUI fail to compile otherwise, by design.
private enum MCUIHostCallbacks {
    /// MCUIHost.get_parameter.
    static let getParameter: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Float = {
        context, parameter in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        return MainActor.assumeIsolated { () -> Float in
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return 0 }
            return model.uiGetParameter(parameter)
        }
    }

    /// MCUIHost.set_parameter.
    static let setParameter: @convention(c) (UnsafeMutableRawPointer?, Int32, Float) -> Void = {
        context, parameter, value in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiSetParameter(parameter, value)
        }
    }

    /// MCUIHost.parameter_gesture (phase 0 = begin, 1 = end).
    static let parameterGesture: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Void = {
        context, parameter, phase in
        // Map the C phase onto the Swift enum before the isolation
        // boundary (0 = .begin, 1 = .end); unknown values are ignored.
        var mapped: MiniChimeraParameterGesturePhase?
        switch phase {
        case 0: mapped = .begin
        case 1: mapped = .end
        default: break
        }
        guard let gesturePhase = mapped else { return }
        // The public enum carries no Sendable guarantee, so it crosses the
        // isolation boundary boxed like the other non-Sendable values.
        let boxedPhase = MainThreadBox(value: gesturePhase)
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let phase = boxedPhase.value else { return }
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiParameterGesture(parameter, phase)
        }
    }

    /// MCUIHost.set_body_mix.
    static let setBodyMix: @convention(c) (UnsafeMutableRawPointer?, Float, Float) -> Void = {
        context, gender, age in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiSetBodyMix(gender, age)
        }
    }

    /// MCUIHost.get_pitch.
    static let getPitch: @convention(c) (UnsafeMutableRawPointer?) -> Float = { context in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        return MainActor.assumeIsolated { () -> Float in
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return 440 } // finite, > 0: keep the pitch contract intact
            return model.uiGetPitch()
        }
    }

    /// MCUIHost.set_pitch.
    static let setPitch: @convention(c) (UnsafeMutableRawPointer?, Float) -> Void = { context, hz in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiSetPitch(hz)
        }
    }

    /// MCUIHost.get_phoneme (engine phoneme catalog index).
    static let getPhoneme: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        return MainActor.assumeIsolated { () -> Int32 in
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return -1 } // out of range: the UI ignores it
            return model.uiGetPhoneme()
        }
    }

    /// MCUIHost.select_phoneme.
    static let selectPhoneme: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = {
        context, symbol in
        // The C string converts to a Sendable String before the isolation
        // boundary.
        guard let symbol else { return }
        let symbolString = String(cString: symbol)
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiSelectPhoneme(symbolString)
        }
    }

    /// MCUIHost.start_preview.
    static let startPreview: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Float) -> Int32 = {
        context, symbol, hz in
        guard let symbol else { return -1 } // rejected: chimera_start semantics
        let symbolString = String(cString: symbol)
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        return MainActor.assumeIsolated { () -> Int32 in
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return -1 }
            return model.uiStartPreview(symbolString, hz)
        }
    }

    /// MCUIHost.stop_preview.
    static let stopPreview: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        MainActor.assumeIsolated {
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return }
            model.uiStopPreview()
        }
    }

    /// MCUIHost.is_started.
    static let isStarted: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        return MainActor.assumeIsolated { () -> Int32 in
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return 0 }
            return model.uiIsStarted() ? 1 : 0
        }
    }

    /// MCUIHost.build_head.
    static let buildHead: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<ChimeraHead>?) -> Int32 = {
        context, out in
        let boxedModel = MainThreadBox<AnyObject>(
            value: context.map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() })
        let outPointer = MainThreadBox<UnsafeMutablePointer<ChimeraHead>>(value: out)
        return MainActor.assumeIsolated { () -> Int32 in
            guard let out = outPointer.value else { return -1 } // CHIMERA_ERR_INVALID
            guard let model = boxedModel.value as? MiniChimeraViewModel else { return -1 }
            return model.uiBuildHead(out)
        }
    }
}

// ---------------------------------------------------------------------------
// Keyboard mapping
// ---------------------------------------------------------------------------

/// macOS virtual key codes (HIToolbox kVK_* values) mapped onto raylib's
/// KeyboardKey constants (vendor/raylib/src/raylib.h), for the keys the
/// shared UI's numeric and text editors consume: digits and keypad, minus,
/// period and the other punctuation, Enter/Tab/Backspace/Delete, the arrow
/// and navigation keys, Escape, space, the letters (raygui edits text
/// through characters, but control keys come in as key states), and the
/// modifier keys (ui.zig fine-adjust uses Shift; raygui paste and word-wise
/// editing use Control).
private enum MCUIKeyMap {
    static let macKeyCodeToRaylibKey: [UInt16: Int32] = [
        // Letters
        0x00: 65, // A      KEY_A
        0x0B: 66, // B      KEY_B
        0x08: 67, // C      KEY_C
        0x02: 68, // D      KEY_D
        0x0E: 69, // E      KEY_E
        0x03: 70, // F      KEY_F
        0x05: 71, // G      KEY_G
        0x04: 72, // H      KEY_H
        0x22: 73, // I      KEY_I
        0x26: 74, // J      KEY_J
        0x28: 75, // K      KEY_K
        0x25: 76, // L      KEY_L
        0x2E: 77, // M      KEY_M
        0x2D: 78, // N      KEY_N
        0x1F: 79, // O      KEY_O
        0x23: 80, // P      KEY_P
        0x0C: 81, // Q      KEY_Q
        0x0F: 82, // R      KEY_R
        0x01: 83, // S      KEY_S
        0x11: 84, // T      KEY_T
        0x20: 85, // U      KEY_U
        0x09: 86, // V      KEY_V
        0x0D: 87, // W      KEY_W
        0x07: 88, // X      KEY_X
        0x10: 89, // Y      KEY_Y
        0x06: 90, // Z      KEY_Z

        // Digits (numbers row; note the macOS codes are not sequential)
        0x1D: 48, // 0      KEY_ZERO
        0x12: 49, // 1      KEY_ONE
        0x13: 50, // 2      KEY_TWO
        0x14: 51, // 3      KEY_THREE
        0x15: 52, // 4      KEY_FOUR
        0x17: 53, // 5      KEY_FIVE (% arrives as a character via Shift)
        0x16: 54, // 6      KEY_SIX
        0x1A: 55, // 7      KEY_SEVEN
        0x1C: 56, // 8      KEY_EIGHT
        0x19: 57, // 9      KEY_NINE

        // Punctuation the value/number editors need
        0x1B: 45, // -      KEY_MINUS
        0x2F: 46, // .      KEY_PERIOD
        0x2B: 44, // ,      KEY_COMMA
        0x2C: 47, // /      KEY_SLASH
        0x18: 61, // =      KEY_EQUAL
        0x29: 59, // ;      KEY_SEMICOLON
        0x27: 39, // '      KEY_APOSTROPHE
        0x21: 91, // [      KEY_LEFT_BRACKET
        0x1E: 93, // ]      KEY_RIGHT_BRACKET
        0x2A: 92, // \      KEY_BACKSLASH
        0x32: 96, // `      KEY_GRAVE

        // Editing / navigation keys
        0x24: 257, // Return          KEY_ENTER
        0x30: 258, // Tab             KEY_TAB
        0x31: 32, // Space           KEY_SPACE
        0x33: 259, // Delete          KEY_BACKSPACE
        0x75: 261, // Forward delete  KEY_DELETE
        0x35: 256, // Escape          KEY_ESCAPE
        0x7B: 263, // Left arrow      KEY_LEFT
        0x7C: 262, // Right arrow     KEY_RIGHT
        0x7D: 264, // Down arrow      KEY_DOWN
        0x7E: 265, // Up arrow        KEY_UP
        0x73: 268, // Home    KEY_HOME
        0x77: 269, // End     KEY_END
        0x74: 266, // Page up KEY_PAGE_UP
        0x79: 267, // Page dn KEY_PAGE_DOWN

        // Keypad
        0x52: 320, // 0      KEY_KP_0
        0x53: 321, // 1      KEY_KP_1
        0x54: 322, // 2      KEY_KP_2
        0x55: 323, // 3      KEY_KP_3
        0x56: 324, // 4      KEY_KP_4
        0x57: 325, // 5      KEY_KP_5
        0x58: 326, // 6      KEY_KP_6
        0x59: 327, // 7      KEY_KP_7
        0x5B: 328, // 8      KEY_KP_8
        0x5C: 329, // 9      KEY_KP_9
        0x41: 330, // .      KEY_KP_DECIMAL
        0x4B: 331, // /      KEY_KP_DIVIDE
        0x43: 332, // *      KEY_KP_MULTIPLY
        0x4E: 333, // -      KEY_KP_SUBTRACT
        0x45: 334, // +      KEY_KP_ADD
        0x4C: 335, // Enter  KEY_KP_ENTER
        0x51: 336, // =      KEY_KP_EQUAL
    ]

    /// Modifier key codes with the flag they report and their raylib key.
    /// flagsChanged delivers these (modifiers never arrive as keyDown).
    static let modifierKeys: [(keyCode: UInt16, flag: NSEvent.ModifierFlags, raylibKey: Int32)] = [
        (0x38, .shift, 340), // left Shift      KEY_LEFT_SHIFT
        (0x3C, .shift, 344), // right Shift     KEY_RIGHT_SHIFT
        (0x3B, .control, 341), // left Control  KEY_LEFT_CONTROL
        (0x3E, .control, 345), // right Control KEY_RIGHT_CONTROL
        (0x3A, .option, 342), // left Option    KEY_LEFT_ALT
        (0x3D, .option, 346), // right Option   KEY_RIGHT_ALT
        (0x37, .command, 343), // left Command  KEY_LEFT_SUPER
        (0x36, .command, 347), // right Command KEY_RIGHT_SUPER
    ]

    static func raylibKey(forMacKeyCode keyCode: UInt16) -> Int32? {
        macKeyCodeToRaylibKey[keyCode]
    }
}

/// Text codepoints admitted to the shared UI's character queue, mirroring
/// the standalone GLFW/Cocoa text-input path: only printable text scalars
/// reach the queue; C0 controls, DEL, and AppKit's function-key range
/// (NSUpArrowFunctionKey...NSModeSwitchFunctionKey, 0xF700...0xF7FF) do not.
/// Control keys (Backspace, Delete, Enter, arrows, …) are still delivered
/// separately as raylib key states through MCUIKeyMap.
enum MCUITextInput {
    static func isEnqueuedTextScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return value >= 0x20 && value != 0x7F && (value < 0xF700 || value > 0xF7FF)
    }

    static func enqueuedCodepoints(from characters: String) -> [UInt32] {
        characters.unicodeScalars.compactMap { scalar in
            isEnqueuedTextScalar(scalar) ? scalar.value : nil
        }
    }
}

// ---------------------------------------------------------------------------
// Pending input events
// ---------------------------------------------------------------------------

/// One chronological input transition queued for the next frame's drain.
/// Order within this queue is preserved exactly as AppKit delivered the
/// events (mouse drags interleaved with key presses keep their order).
/// Hashable: the compaction pass keeps only the last occurrence of each
/// exact payload when the pathological capacity overflow ever runs.
private enum MCUIPendingInput: Hashable {
    /// Mouse button state change (raylib MouseButton index, down).
    case mouseButton(Int32, Bool)
    /// Keyboard key state change (raylib KeyboardKey, down).
    case key(Int32, Bool)
    /// Key auto-repeat tick (marks the key repeated for the drained frame).
    case keyRepeat(Int32)
    /// Unicode character input (one codepoint of event.characters).
    case character(UInt32)
}

// ---------------------------------------------------------------------------
// Renderer singleton
// ---------------------------------------------------------------------------

/// MainActor singleton owning everything process-shared between the views:
/// the persistent primary/share NSOpenGLContext, the one-time raylib platform
/// init, the baseline CoreData snapshot new views seed from, the per-view
/// permanently attached contexts, and the live view count (with
/// mcui_platform_close after the last view tears down).
@MainActor
private final class MCUIRenderer {
    static let shared = MCUIRenderer()

    private var pixelFormat: NSOpenGLPixelFormat?
    /// The primary/share context: current for the one-time raylib init and
    /// kept alive until the last view tears down so every per-view context can
    /// share the raylib GL objects. It is never attached to a view and never
    /// used to draw a frame.
    private var primaryContext: NSOpenGLContext?
    /// One permanently view-attached context per live UI view, created with
    /// the primary's pixel format and share: primary. A view's context is
    /// never retargeted to another view; it is detached only when that view
    /// tears down.
    private var viewContexts: [ObjectIdentifier: NSOpenGLContext] = [:]
    private var platformReady = false
    private var platformFailed = false
    private var loggedContextFailure = false
    private var baseline: UnsafeMutableRawPointer?
    private var baselineSize = 0
    private var liveViewCount = 0

    /// The process-global swap callback (registered once per platform init,
    /// re-registered on every re-init): presents by flushing whatever context
    /// is current — the drawing view's own context. No per-view state, so it
    /// survives view switches without re-registration (ChimeraUI.h allows
    /// either that or re-registering per view frame).
    private static let swapPresentsCurrentContext: MCUISwapFn = { _ in
        MainActor.assumeIsolated {
            if let current = NSOpenGLContext.current {
                current.makeCurrentContext()
                current.flushBuffer()
            }
        }
    }

    /// mcui_core_state_size(): the per-view snapshot buffer size.
    var coreDataSize: Int { mcui_core_state_size() }

    /// Read-only diagnostic for MiniChimeraView's test seam: the identity of
    /// this view's own attached GL context, or nil when it has no live
    /// context. Never returns the context itself.
    func contextIdentity(for view: NSView) -> ObjectIdentifier? {
        viewContexts[ObjectIdentifier(view)].map { ObjectIdentifier($0) }
    }

    /// Read-only diagnostic for MiniChimeraView's test seam: true while this
    /// view's own context exists and remains attached to its drawable.
    func isContextAttached(to view: NSView) -> Bool {
        viewContexts[ObjectIdentifier(view)]?.view === view
    }

    /// Seed a new view's snapshot buffer from the platform's baseline.
    func copyBaseline(into destination: UnsafeMutableRawPointer, byteCount: Int) {
        guard let baseline, byteCount > 0 else { return }
        let count = min(baselineSize, byteCount)
        destination.copyMemory(from: baseline, byteCount: count)
    }

    /// Lazily create the primary/share context and run the one-time raylib
    /// platform init. Called only from a visible view's frame path — never
    /// while invisible. Per-view contexts are created later by bind(view:).
    func ensurePlatform() -> Bool {
        if platformReady { return true }
        if platformFailed { return false }

        let format = makePixelFormat()
        guard let format else {
            platformFailed = true
            NSLog("MiniChimeraView: NSOpenGLPixelFormat creation failed")
            return false
        }
        guard let primary = NSOpenGLContext(format: format, share: nil) else {
            platformFailed = true
            NSLog("MiniChimeraView: primary NSOpenGLContext creation failed")
            return false
        }
        pixelFormat = format
        primaryContext = primary

        // The backend adopts this already-current primary context in
        // mcui_platform_init, and its GL proc loader resolves against it.
        // The primary has no drawable; it only initializes raylib's shared
        // GL objects and stays alive as their share-group owner.
        primary.makeCurrentContext()

        mcui_platform_register_swap(Unmanaged.passUnretained(self).toOpaque(), Self.swapPresentsCurrentContext)

        let size = MCUIFixedSize.size
        let result = mcui_platform_init(Int32(size.width), Int32(size.height), "MiniChimera")
        guard result == 0 else {
            platformFailed = true
            NSLog("MiniChimeraView: mcui_platform_init failed (graphics device)")
            NSOpenGLContext.clearCurrentContext()
            primaryContext = nil
            pixelFormat = nil
            return false
        }

        // Capture the pristine CORE state (post InitWindow) as the baseline
        // every new view seeds its per-view snapshot from.
        baselineSize = mcui_core_state_size()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: baselineSize, alignment: 16)
        _ = mcui_core_state_export(buffer, baselineSize)
        baseline = buffer

        platformReady = true
        return true
    }

    /// Make `view`'s own permanently attached context current for this frame.
    /// The context is created on its first visible frame with the primary's
    /// pixel format and share: primary, then reused without retargeting until
    /// the view tears down.
    func bind(view: NSView) -> Bool {
        guard platformReady, let primary = primaryContext, let pixelFormat else { return false }
        let identity = ObjectIdentifier(view)
        let context: NSOpenGLContext
        if let existing = viewContexts[identity] {
            context = existing
        } else {
            guard let created = NSOpenGLContext(format: pixelFormat, share: primary) else {
                if !loggedContextFailure {
                    loggedContextFailure = true
                    NSLog("MiniChimeraView: per-view NSOpenGLContext creation failed")
                }
                return false
            }
            created.view = view
            created.update()
            viewContexts[identity] = created
            context = created
        }
        context.update()
        context.makeCurrentContext()
        return true
    }

    /// Detach the dying view's own context only; the primary/share context
    /// and every other view's context stay untouched. When this was the last
    /// live view, the caller follows with unregisterView, which shuts the
    /// primary/platform down only after this detach has completed.
    func detachView(_ view: NSView) {
        let identity = ObjectIdentifier(view)
        guard let context = viewContexts.removeValue(forKey: identity) else { return }
        if context.view === view {
            context.clearDrawable()
        }
        context.view = nil
        if let current = NSOpenGLContext.current, current === context {
            NSOpenGLContext.clearCurrentContext()
        }
    }

    /// One more MCUI instance came into existence.
    func registerView() {
        liveViewCount += 1
    }

    /// An MCUI instance was destroyed: detach this view's own GL context
    /// first, then close the primary/platform after the last one. Detaching
    /// before the count can reach zero guarantees the dying view's context is
    /// gone before shutdown makes the primary current and tears raylib down.
    func unregisterView(_ view: NSView) {
        detachView(view)
        if liveViewCount > 0 {
            liveViewCount -= 1
        }
        if liveViewCount <= 0 {
            shutdown()
        }
    }

    private func shutdown() {
        guard platformReady else { return }
        // All views should already have detached their contexts via
        // unregisterView(_:); clear any stragglers before closing raylib so no
        // view keeps a drawable into the shared objects' teardown.
        for (_, context) in viewContexts {
            context.clearDrawable()
            context.view = nil
        }
        viewContexts.removeAll()
        // rlgl's teardown deletes the shared GL objects: the primary/share
        // context must be current when mcui_platform_close runs.
        primaryContext?.makeCurrentContext()
        mcui_platform_close()
        NSOpenGLContext.clearCurrentContext()
        primaryContext = nil
        pixelFormat = nil
        loggedContextFailure = false
        if let baseline {
            baseline.deallocate()
            self.baseline = nil
        }
        baselineSize = 0
        platformReady = false
    }

    /// Pixel format for the fixed-logical-size view: OpenGL 4.1 core (the
    /// core profile macOS offers; rlgl 3.3 runs on it), double-buffered
    /// 24-bit color + alpha, 24/8 depth/stencil, no recovery (an AU host
    /// context must not VM-exchange), offline renderers allowed (battery
    /// GPUs), no MSAA (raylib standalone requests 4x via its window hints;
    /// a control UI draws flat shapes and rlgl's batch pipeline is simpler
    /// and faster without a multisample surface).
    ///
    /// NOTE: NSOpenGL* is AppKit-deprecated but is the only NSOpenGLContext
    /// hosting path; expect deprecation warnings, not errors.
    private func makePixelFormat() -> NSOpenGLPixelFormat? {
        // Every constant and size is explicitly converted: the attributes
        // are C ints, not literals Swift can infer in this context.
        let attributes: [NSOpenGLPixelFormatAttribute] = [
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAOpenGLProfile),
            NSOpenGLPixelFormatAttribute(NSOpenGLProfileVersion4_1Core),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAColorSize),
            NSOpenGLPixelFormatAttribute(24),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAlphaSize),
            NSOpenGLPixelFormatAttribute(8),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFADepthSize),
            NSOpenGLPixelFormatAttribute(24),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAStencilSize),
            NSOpenGLPixelFormatAttribute(8),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAClosestPolicy),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFANoRecovery),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAllowOfflineRenderers),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFASampleBuffers),
            NSOpenGLPixelFormatAttribute(0),
            NSOpenGLPixelFormatAttribute(0),
        ]
        return NSOpenGLPixelFormat(attributes: attributes)
    }
}

// ---------------------------------------------------------------------------
// The view
// ---------------------------------------------------------------------------

/// The AppKit host view for one ChimeraUI AU view (fixed 640x400 logical,
/// flipped top-left coordinates). Construct programmatically with its view
/// model; the AU host adds it to its view hierarchy at the preferred size
/// (the view draws only at exactly that size) and removes it when the editor
/// closes — removal tears the MCUI down and closes the shared platform after
/// the last view.
public final class MiniChimeraView: NSView {
    /// The engine bridge behind this view's MCUIHost. Strongly held: the
    /// C-side host copy keeps a passRetained reference on top of this one,
    /// released in teardown after mcui_destroy.
    public let model: MiniChimeraViewModel

    // ---- per-view ChimeraUI state ----

    /// This view's MCUI instance; created on the first visible draw (never
    /// while invisible) and destroyed in teardown.
    private var ui: OpaquePointer?
    /// The Unmanaged passRetained reference handed to MCUIHost.context.
    private var hostContext: UnsafeMutableRawPointer?
    /// This view's CoreData snapshot buffer (mcui_core_state_size bytes).
    private var coreSnapshot: UnsafeMutableRawPointer?
    private var coreSnapshotSize = 0
    /// This view's raygui text-editor counters (saved/restored per frame).
    private var cursorState = MCUICursorState()

    // ---- per-view pending input ----

    /// Latest mouse position since the last drain, in flipped view
    /// coordinates (moves coalesce: the latest wins).
    private var pendingMousePosition: SIMD2<Float>?
    /// Accumulated wheel deltas since the last drain.
    private var pendingWheel = SIMD2<Float>.zero
    /// Chronological button/key/repeat/character transitions.
    private var pendingTransitions: [MCUIPendingInput] = []
    /// Focus (window-key / first-responder) and cursor-on-screen transitions.
    private var pendingFocusTransitions: [Bool] = []
    private var pendingCursorTransitions: [Bool] = []
    /// Button/key numbers this view has told the UI are down (release them
    /// when the view is interrupted so nothing sticks down).
    private var trackedButtonsDown: Set<Int32> = []
    private var trackedKeysDown: Set<Int32> = []
    /// The first drain adopts the view's real focus state (a restored
    /// snapshot must not keep the UI hot-keyed).
    private var didPrimeFocus = false

    // ---- display cadence ----

    /// The main-runloop display timer; exists only while the view is visible
    /// (block-based + weak capture: no target retain cycle).
    private var frameTimer: Timer?
    /// This view's last frame timestamp (per-view dt across view switches).
    private var lastFrameTime: Double?
    /// Renderability transition tracking (cancel only on a real false edge).
    private var wasRenderable = false
    private var loggedSizeMismatch = false
    private var loggedUICreateFailure = false

    // ---- teardown / observation ----

    private var notificationObservers: [NSObjectProtocol] = []
    private var trackingArea: NSTrackingArea?
    private var isTornDown = false

    /// Pending transition capacity: generous beyond anything a real frame
    /// gap can produce (mouse moves never land here — they coalesce into
    /// pendingMousePosition; the wheel accumulates into pendingWheel).
    private static let pendingTransitionsCapacity = 512
    private static let frameInterval = 1.0 / 60.0

    // ---- construction ----

    public init(model: MiniChimeraViewModel) {
        self.model = model
        super.init(frame: NSRect(origin: .zero, size: MCUIFixedSize.size))
        commonInit()
    }

    /// Programmatic construction only: the view cannot exist without its
    /// view model, so nib/storyboard decoding is not supported.
    public required init?(coder: NSCoder) {
        return nil
    }

    private func commonInit() {
        // 1x backing store: the GL drawable is exactly the logical 640x400
        // and the backend's identity DPI scale holds (GetWindowScaleDPI
        // reports 1.0; the standalone window is 1x too). Retina displays
        // upscale the presented buffer.
        wantsBestResolutionOpenGLSurface = false
        installWindowObservers()
        updateTrackingAreas()
    }

    // ---- NSView overrides ----

    public override var intrinsicContentSize: NSSize { MCUIFixedSize.size }
    public override var isFlipped: Bool { true } // raylib/raygui: top-left origin
    public override var isOpaque: Bool { true } // the GL context paints every pixel
    public override var acceptsFirstResponder: Bool { true }

    /// This view is its window's first responder. (NSView exposes no
    /// isFirstResponder on this deployment target; firstResponder is the
    /// window-level authority.)
    private var isViewFirstResponder: Bool {
        window?.firstResponder === self
    }

    public override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        // .cursorUpdate lets AppKit ask this view to install its requested
        // cursor instead of leaving the host/default arrow in place;
        // .enabledDuringMouseDrag keeps enter/exit/moved tracking live while a
        // button is held.
        let area = NSTrackingArea(
            rect: NSRect(origin: .zero, size: MCUIFixedSize.size),
            options: [
                .mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag,
                .cursorUpdate, .activeInActiveApp, .inVisibleRect,
            ],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    /// The frame: the whole per-view frame protocol runs here, guarded by
    /// full renderability.
    public override func draw(_ dirtyRect: NSRect) {
        if frameTimer == nil {
            syncVisibilityState()
        }
        frameTick()
    }

    // ---- visibility lifecycle ----

    /// Fully on screen and exactly the fixed logical size? Everything the
    /// frame path does is gated on this — including the lazy creation of the
    /// primary/share context, the platform init and the MCUI (nothing of
    /// raylib exists while invisible).
    private var isRenderable: Bool {
        guard !isTornDown else { return false }
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        guard superview != nil, !isHiddenOrHasHiddenAncestor else { return false }
        let bounds = self.bounds
        let target = MCUIFixedSize.size
        if abs(bounds.width - target.width) > 0.5 || abs(bounds.height - target.height) > 0.5 {
            if !loggedSizeMismatch {
                loggedSizeMismatch = true
                NSLog(
                    "MiniChimeraView: host gave %.1fx%.1f, expected %.0fx%.0f — skipping frames",
                    bounds.width, bounds.height, target.width, target.height)
            }
            return false
        }
        return !visibleRect.isEmpty
    }

    /// Re-evaluate visibility after any lifecycle event: start the display
    /// timer when the view became renderable; on the renderable -> hidden
    /// edge cancel the UI's transient interactions and stop the timer (the
    /// host's MIDI/audio keeps flowing; the view resumes from its snapshots).
    private func syncVisibilityState() {
        guard !isTornDown else { return }
        let renderable = isRenderable
        if renderable {
            if frameTimer == nil {
                startFrameTimer()
            }
        } else {
            if wasRenderable {
                suspendTransientState()
            }
            stopFrameTimer()
        }
        wasRenderable = renderable
    }

    private func suspendTransientState() {
        releaseTrackedInput()
        // The view left the screen: it can no longer be the hovered view,
        // and a cursor claim it still holds must not strand the
        // not-allowed cursor.
        pointerInside = false
        restoreCursorOnExit()
        pendingMousePosition = nil
        pendingWheel = .zero
        lastFrameTime = nil
        if let ui {
            mcui_cancel(ui) // stops the UI preview; popup and drags abort
        }
    }

    private func startFrameTimer() {
        guard frameTimer == nil else { return }
        let interval = Self.frameInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.requestFrame()
            }
        }
        timer.tolerance = interval / 2
        // .common: keep firing through AppKit's event-tracking run loop mode
        // so mouse drags animate.
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func requestFrame() {
        guard !isTornDown else {
            stopFrameTimer()
            return
        }
        if isRenderable {
            needsDisplay = true
        } else {
            syncVisibilityState()
        }
    }

    // ---- window observation ----

    private func installWindowObservers() {
        let center = NotificationCenter.default
        notificationObservers.append(
            center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
            ) { [weak self] notification in
                let boxedWindow = MainThreadBox<NSWindow>(value: notification.object as? NSWindow)
                MainActor.assumeIsolated {
                    guard let self, let window = boxedWindow.value,
                        window === self.window
                    else { return }
                    self.syncVisibilityState()
                }
            })
        notificationObservers.append(
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
            ) { [weak self] notification in
                let boxedWindow = MainThreadBox<NSWindow>(value: notification.object as? NSWindow)
                MainActor.assumeIsolated {
                    guard let self, let window = boxedWindow.value,
                        window === self.window
                    else { return }
                    if self.isViewFirstResponder {
                        self.enqueueFocusTransition(true)
                    }
                }
            })
        notificationObservers.append(
            center.addObserver(
                forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
            ) { [weak self] notification in
                let boxedWindow = MainThreadBox<NSWindow>(value: notification.object as? NSWindow)
                MainActor.assumeIsolated {
                    guard let self, let window = boxedWindow.value,
                        window === self.window
                    else { return }
                    if self.isViewFirstResponder {
                        // Focus loss is what stops holds and closes popups in
                        // the UI's own update (ChimeraUI.h); no mcui_cancel
                        // here — a drag that moves the key window mid-gesture
                        // must survive.
                        self.enqueueFocusTransition(false)
                    }
                }
            })
        notificationObservers.append(
            center.addObserver(
                forName: NSWindow.willCloseNotification, object: nil, queue: .main
            ) { [weak self] notification in
                let boxedWindow = MainThreadBox<NSWindow>(value: notification.object as? NSWindow)
                MainActor.assumeIsolated {
                    guard let self, let window = boxedWindow.value,
                        window === self.window
                    else { return }
                    self.teardown()
                }
            })
    }

    public override func viewDidMoveToWindow() {
        if window == nil {
            teardown()
        } else if !isTornDown {
            syncVisibilityState()
        }
    }

    public override func viewDidMoveToSuperview() {
        syncVisibilityState()
    }

    public override func viewDidHide() {
        syncVisibilityState()
    }

    public override func viewDidUnhide() {
        syncVisibilityState()
    }

    // ---- first responder / focus ----

    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            enqueueFocusTransition(true)
        }
        return accepted
    }

    public override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            enqueueFocusTransition(false)
        }
        return accepted
    }

    // ---- mouse input ----

    /// Mouse down makes this view the first responder; the click still acts
    /// in the UI (hosts expect a first click that works).
    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        recordMouseButtonEvent(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func mouseUp(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        recordMouseButtonEvent(event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        recordMouseButtonEvent(event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        recordMouseButtonEvent(event)
    }

    public override func mouseMoved(with event: NSEvent) {
        enqueueMousePosition(event)
    }

    public override func mouseEntered(with event: NSEvent) {
        enqueueCursorTransition(true)
        enqueueMousePosition(event)
    }

    public override func mouseExited(with event: NSEvent) {
        enqueueCursorTransition(false)
        // Leaving the view must not strand the not-allowed cursor: restore
        // the arrow exactly when this view had applied it.
        restoreCursorOnExit()
    }

    public override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        notePointerPosition(point)
        guard pointerInside else { return }
        // AppKit invokes cursorUpdate when it installs the cursor for this
        // tracking area and may already have reset it to the host/default
        // arrow. Reassert this view's stored request even when ownership and
        // value are unchanged (the steady per-frame path skips that set).
        applyNativeCursor(forRaylibCursor: requestedCursor, force: true)
    }

    private func recordMouseButtonEvent(_ event: NSEvent) {
        enqueueMousePosition(event)
        let buttonNumber = event.buttonNumber
        guard buttonNumber >= 0, buttonNumber < 8 else { return } // raylib MouseButton range
        let button = Int32(buttonNumber)
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            enqueueMouseButton(button, down: true)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            enqueueMouseButton(button, down: false)
        default:
            break
        }
    }

    private func enqueueMousePosition(_ event: NSEvent) {
        // The view is flipped, so convert() already yields top-left
        // coordinates; values may leave the bounds during drags, which is
        // exactly the GLFW behaviour the backend mirrors.
        let point = convert(event.locationInWindow, from: nil)
        notePointerPosition(point)
        pendingMousePosition = SIMD2(Float(point.x), Float(point.y))
    }

    /// Track pointer containment from actual flipped view coordinates rather
    /// than only tracking enter/exit: a host can insert the view under the
    /// pointer or miss an enter transition, and drags can leave and re-enter
    /// the bounds. Leaving by coordinates also gives up this view's cursor
    /// claim.
    private func notePointerPosition(_ point: NSPoint) {
        if bounds.contains(point) {
            pointerInside = true
        } else if pointerInside {
            pointerInside = false
            restoreCursorOnExit()
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        let deltaX: CGFloat
        let deltaY: CGFloat
        if event.hasPreciseScrollingDeltas {
            // Trackpad points -> raylib "clicks": one notch is about ten
            // precise points.
            deltaX = event.scrollingDeltaX / 10
            deltaY = event.scrollingDeltaY / 10
        } else {
            deltaX = event.deltaX
            deltaY = event.deltaY
        }
        // Deltas accumulate into one gesture for the drained frame; zero
        // deltas (phase changes) contribute nothing.
        if deltaX != 0 {
            pendingWheel.x += Float(deltaX)
        }
        if deltaY != 0 {
            pendingWheel.y += Float(deltaY)
        }
    }

    // ---- keyboard input ----

    public override func keyDown(with event: NSEvent) {
        recordKeyEvent(event, down: true)
    }

    public override func keyUp(with event: NSEvent) {
        recordKeyEvent(event, down: false)
    }

    private func recordKeyEvent(_ event: NSEvent, down: Bool) {
        let raylibKey = MCUIKeyMap.raylibKey(forMacKeyCode: event.keyCode)
        if down {
            if event.isARepeat {
                if let raylibKey {
                    enqueueKeyRepeat(raylibKey)
                }
            } else if let raylibKey {
                enqueueKey(raylibKey, down: true)
            }
            // Layout-correct glyphs (digits, '%', punctuation, letters) ride
            // the character queue; repeats type again. Only printable text
            // codepoints are injected, matching GLFW's Cocoa text path: C0
            // controls, DEL (Backspace's event.characters is U+007F), and
            // AppKit's function-key range are excluded so they cannot reach
            // raygui's character input alongside their key states.
            if let characters = event.characters {
                for codepoint in MCUITextInput.enqueuedCodepoints(from: characters) {
                    enqueueCharacter(codepoint)
                }
            }
        } else if let raylibKey {
            enqueueKey(raylibKey, down: false)
        }
    }

    /// Modifier keys arrive here, not as keyDown: report state changes for
    /// the pressed modifier (ui.zig reads Shift, raygui reads Control).
    public override func flagsChanged(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        for mapping in MCUIKeyMap.modifierKeys where mapping.keyCode == event.keyCode {
            let down = flags.contains(mapping.flag)
            if down {
                if !trackedKeysDown.contains(mapping.raylibKey) {
                    enqueueKey(mapping.raylibKey, down: true)
                }
            } else if trackedKeysDown.contains(mapping.raylibKey) {
                enqueueKey(mapping.raylibKey, down: false)
            }
        }
    }

    // ---- pending input bookkeeping ----

    private func enqueueMouseButton(_ button: Int32, down: Bool) {
        appendTransition(.mouseButton(button, down))
        if down {
            trackedButtonsDown.insert(button)
        } else {
            trackedButtonsDown.remove(button)
        }
    }

    private func enqueueKey(_ key: Int32, down: Bool) {
        appendTransition(.key(key, down))
        if down {
            trackedKeysDown.insert(key)
        } else {
            trackedKeysDown.remove(key)
        }
    }

    private func enqueueKeyRepeat(_ key: Int32) {
        appendTransition(.keyRepeat(key))
    }

    private func enqueueCharacter(_ codepoint: UInt32) {
        appendTransition(.character(codepoint))
    }

    private func enqueueFocusTransition(_ focused: Bool) {
        if pendingFocusTransitions.last != focused {
            pendingFocusTransitions.append(focused)
        }
        if pendingFocusTransitions.count > 8 {
            pendingFocusTransitions.removeFirst(pendingFocusTransitions.count - 8)
        }
    }

    private func enqueueCursorTransition(_ onScreen: Bool) {
        pointerInside = onScreen
        if pendingCursorTransitions.last != onScreen {
            pendingCursorTransitions.append(onScreen)
        }
        if pendingCursorTransitions.count > 8 {
            pendingCursorTransitions.removeFirst(pendingCursorTransitions.count - 8)
        }
    }

    /// Appends without ever losing a button/key transition: consecutive
    /// exact duplicates collapse (raylib latches previous-vs-current per
    /// poll, so a repeated identical payload is an observable no-op); if the
    /// capacity is still exceeded, characters go first, then payloads that
    /// recur later in the queue, then — unreachable in practice — the
    /// oldest entries.
    private func appendTransition(_ event: MCUIPendingInput) {
        // Characters are discrete queue entries and never collapse ("aa"
        // typed between two frames must stay two characters). State
        // transitions collapse when they repeat consecutively: raylib
        // latches previous-vs-current state per poll, so an identical
        // repeated payload is an observable no-op.
        var isStateTransition = true
        if case .character = event {
            isStateTransition = false
        }
        if isStateTransition, let last = pendingTransitions.last, last == event {
            return
        }
        pendingTransitions.append(event)
        if pendingTransitions.count > Self.pendingTransitionsCapacity {
            compactPendingTransitions()
        }
    }

    private func compactPendingTransitions() {
        var trimmed = pendingTransitions
        while trimmed.count > Self.pendingTransitionsCapacity {
            guard let index = trimmed.firstIndex(where: { event in
                if case .character = event { return true }
                return false
            }) else { break }
            trimmed.remove(at: index)
        }
        if trimmed.count > Self.pendingTransitionsCapacity {
            // Keep only the last occurrence of each exact payload: raylib's
            // latched state makes earlier duplicates observably redundant.
            var kept: [MCUIPendingInput] = []
            kept.reserveCapacity(trimmed.count)
            var seen = Set<MCUIPendingInput>()
            for event in trimmed.reversed() where seen.insert(event).inserted {
                kept.append(event)
            }
            kept.reverse()
            trimmed = kept
        }
        if trimmed.count > Self.pendingTransitionsCapacity {
            trimmed.removeFirst(trimmed.count - Self.pendingTransitionsCapacity)
        }
        pendingTransitions = trimmed
    }

    /// Release everything this view told the UI was down (an interruption
    /// must not leave a stuck button or key).
    private func releaseTrackedInput() {
        let buttons = trackedButtonsDown
        trackedButtonsDown.removeAll()
        for button in buttons {
            appendTransition(.mouseButton(button, false))
        }
        let keys = trackedKeysDown
        trackedKeysDown.removeAll()
        for key in keys {
            appendTransition(.key(key, false))
        }
    }

    // ---- native cursor mirroring ----

    /// raylib's MouseCursor.MOUSE_CURSOR_NOT_ALLOWED (raylib.h = 10): the
    /// only non-default cursor the shared UI ever requests, via
    /// SetMouseCursor while the pointer sits on a dormant body-mix control.
    private static let raylibCursorNotAllowed: Int32 = 10

    /// The native cursor the owner has applied.
    private enum AppliedCursor { case none, arrow, operationNotAllowed }

    /// The process-wide owner of the native cursor: the view that last
    /// applied it (weak, so a torn-down owner cannot linger), plus the
    /// cursor it applied. Ownership is per process, not per view: exit
    /// events can arrive after another view has already applied a cursor,
    /// and a stale view restoring — or skipping work against — its own
    /// memory would fight the new owner's cursor.
    private static weak var cursorOwner: MiniChimeraView?
    private static var ownedCursor: AppliedCursor = .none
    /// True while the pointer is inside this view (AppKit tracking area and
    /// event coordinates). Only a view containing the pointer may apply a
    /// cursor: with several views visible, a background view would fight the
    /// hovered view's request.
    private var pointerInside = false
    /// Latest raylib cursor request read back after this view's mcui_frame.
    /// Stored per view so cursorUpdate re-applies this view's request without
    /// reading the process-global CORE, which may hold another view's live
    /// state.
    private var requestedCursor: Int32 = 0 // raylib MOUSE_CURSOR_DEFAULT

    /// Map the frame's requested raylib cursor onto the native one:
    /// .operationNotAllowed for MOUSE_CURSOR_NOT_ALLOWED, .arrow for
    /// everything else (the request defaults to the arrow).
    private static func nativeCursor(forRaylibCursor cursor: Int32) -> NSCursor {
        cursor == Self.raylibCursorNotAllowed ? .operationNotAllowed : .arrow
    }

    /// Install the native cursor for this view and claim process-wide
    /// ownership. With `force` false the set is skipped while this view
    /// already owns the same value, so a steady hovered frame is a no-op and
    /// a takeover always re-applies. With `force` true (cursorUpdate) the set
    /// runs even when this view already owns that value, because AppKit may
    /// have reset the cursor itself before calling the view.
    private func applyNativeCursor(forRaylibCursor cursor: Int32, force: Bool) {
        let wanted: AppliedCursor =
            cursor == Self.raylibCursorNotAllowed ? .operationNotAllowed : .arrow
        if !force, Self.cursorOwner === self, Self.ownedCursor == wanted { return }
        Self.nativeCursor(forRaylibCursor: cursor).set()
        Self.cursorOwner = self
        Self.ownedCursor = wanted
    }

    /// Mirror the frame's requested raylib cursor — read back through
    /// mcui_platform_mouse_cursor() right after mcui_frame, while this
    /// view's CORE snapshot (which carries the cursor request) is live —
    /// onto the native cursor. The request is stored per view even while the
    /// pointer is outside so cursorUpdate always has this view's latest
    /// value. Only the view containing the pointer applies anything, and
    /// every application claims the process-wide ownership — even when it
    /// re-applies the exact value a stale owner left behind. On these frame
    /// calls the set() is skipped while this view still owns the cursor with
    /// the same request, so a steady hovered frame is a no-op while a
    /// takeover always re-applies; cursorUpdate uses force to reassert.
    private func applyRequestedCursor() {
        let requested = mcui_platform_mouse_cursor()
        requestedCursor = requested
        guard pointerInside else { return }
        applyNativeCursor(forRaylibCursor: requested, force: false)
    }

    /// The pointer left this view (or the view went away): undo this
    /// view's cursor claim — but only if this view STILL owns the native
    /// cursor. A stale owner's exit (another view applied since) must not
    /// clear the newer owner's cursor. The arrow is pushed only when the
    /// owned cursor is actually off the arrow (the not-allowed request);
    /// an owned arrow is already showing, so ownership is just dropped.
    private func restoreCursorOnExit() {
        guard Self.cursorOwner === self else { return }
        if Self.ownedCursor == .operationNotAllowed {
            NSCursor.arrow.set()
        }
        Self.cursorOwner = nil
        Self.ownedCursor = .none
    }

    // ---- per-view MCUI lifecycle ----

    /// Create this view's MCUI over the model. Called from the first visible
    /// draw, after ensurePlatform succeeded (raylib is initialized and the
    /// baseline snapshot exists). Fills MCUIHost field by field — never
    /// positionally — so adding fields (e.g. get_phoneme) cannot silently
    /// shift an argument.
    private func createUI() -> Bool {
        precondition(ui == nil)
        let retained = Unmanaged<AnyObject>.passRetained(model as AnyObject).toOpaque()

        var host = MCUIHost()
        host.context = retained
        host.get_parameter = MCUIHostCallbacks.getParameter
        host.set_parameter = MCUIHostCallbacks.setParameter
        host.parameter_gesture = MCUIHostCallbacks.parameterGesture
        host.set_body_mix = MCUIHostCallbacks.setBodyMix
        host.get_pitch = MCUIHostCallbacks.getPitch
        host.set_pitch = MCUIHostCallbacks.setPitch
        host.get_phoneme = MCUIHostCallbacks.getPhoneme
        host.select_phoneme = MCUIHostCallbacks.selectPhoneme
        host.start_preview = MCUIHostCallbacks.startPreview
        host.stop_preview = MCUIHostCallbacks.stopPreview
        host.is_started = MCUIHostCallbacks.isStarted
        host.build_head = MCUIHostCallbacks.buildHead

        guard let created = mcui_create(&host) else {
            // mcui_create copied (or never kept) the host struct and reports
            // failure: nothing on the C side can call the context anymore.
            Unmanaged<AnyObject>.fromOpaque(retained).release()
            if !loggedUICreateFailure {
                loggedUICreateFailure = true
                NSLog("MiniChimeraView: mcui_create failed (missing callback, allocation or catalog contract)")
            }
            return false
        }
        ui = created
        hostContext = retained

        MCUIRenderer.shared.registerView()
        allocateCoreSnapshot()
        return true
    }

    /// Allocate this view's CoreData snapshot buffer, seeded from the
    /// platform's baseline so the first import starts from pristine state.
    private func allocateCoreSnapshot() {
        let size = MCUIRenderer.shared.coreDataSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        MCUIRenderer.shared.copyBaseline(into: buffer, byteCount: size)
        coreSnapshot = buffer
        coreSnapshotSize = size
    }

    // ---- the frame ----

    private func frameTick() {
        guard !isTornDown, isRenderable else {
            syncVisibilityState()
            return
        }
        guard MCUIRenderer.shared.ensurePlatform() else {
            stopFrameTimer()
            return
        }
        if ui == nil, !createUI() {
            stopFrameTimer()
            return
        }
        guard let ui else { return }
        guard MCUIRenderer.shared.bind(view: self), let coreSnapshot else { return }

        // This view's snapshot becomes the live CORE state; the live title,
        // base path and drop-file pointers are preserved by the backend.
        if mcui_core_state_import(UnsafeRawPointer(coreSnapshot), coreSnapshotSize) != 0 {
            // Size mismatch: the process library changed under us. Skip
            // rather than corrupt state.
            NSLog("MiniChimeraView: core state import size mismatch — skipping frame")
            return
        }
        restoreCursorState()
        // Reset raylib's frame clock only when this view resumes (no previous
        // frame timestamp: first frame or after hide), never merely because
        // another view's frame interleaved with this view's own cadence.
        if lastFrameTime == nil {
            mcui_reset_frame_time()
        }
        mcui_set_viewport(Int32(MCUIFixedSize.size.width), Int32(MCUIFixedSize.size.height))

        primeAndDrainPendingInputEvents()

        let dt = frameDelta()
        _ = mcui_frame(ui, dt)
        // Mirror the frame's cursor request onto the native cursor while
        // this view's CORE snapshot (carrying it) is still live.
        applyRequestedCursor()
        mcui_platform_finish_frame() // SwapScreenBuffer (our swap) + PollInputEvents latch

        _ = mcui_core_state_export(coreSnapshot, coreSnapshotSize)
        saveCursorState()
    }

    private func primeAndDrainPendingInputEvents() {
        if !didPrimeFocus {
            didPrimeFocus = true
            let focused = (window?.isKeyWindow ?? false) && isViewFirstResponder
            mcui_inject_focus(focused ? 1 : 0)
        }
        // Position first (one coalesced move), then the chronological
        // transitions, then the wheel, then focus and cursor edges so the
        // frame's update sees the final focus state.
        if let position = pendingMousePosition {
            mcui_inject_mouse_move(position.x, position.y)
            pendingMousePosition = nil
        }
        for event in pendingTransitions {
            switch event {
            case .mouseButton(let button, let down):
                mcui_inject_mouse_button(button, down ? 1 : 0)
            case .key(let key, let down):
                mcui_inject_key(key, down ? 1 : 0)
            case .keyRepeat(let key):
                mcui_inject_key_repeat(key)
            case .character(let codepoint):
                mcui_inject_char(codepoint)
            }
        }
        pendingTransitions.removeAll(keepingCapacity: true)
        if pendingWheel.x != 0 || pendingWheel.y != 0 {
            mcui_inject_mouse_wheel(pendingWheel.x, pendingWheel.y)
            pendingWheel = .zero
        }
        for focused in pendingFocusTransitions {
            mcui_inject_focus(focused ? 1 : 0)
        }
        pendingFocusTransitions.removeAll(keepingCapacity: true)
        for onScreen in pendingCursorTransitions {
            mcui_inject_cursor_on_screen(onScreen ? 1 : 0)
        }
        pendingCursorTransitions.removeAll(keepingCapacity: true)
    }

    /// Seconds since this view's previous frame, clamped so a stall cannot
    /// hand the UI a huge dt (0 for the view's first frame).
    private func frameDelta() -> Float {
        let now = CFAbsoluteTimeGetCurrent()
        var dt = 0.0
        if let last = lastFrameTime {
            dt = now - last
        }
        lastFrameTime = now
        if dt < 0 {
            dt = 0
        }
        if dt > 0.1 {
            dt = 0.1
        }
        return Float(dt)
    }

    private func restoreCursorState() {
        withUnsafeMutablePointer(to: &cursorState) { pointer in
            mcui_raygui_cursor_state_restore(pointer)
        }
    }

    private func saveCursorState() {
        withUnsafeMutablePointer(to: &cursorState) { pointer in
            mcui_raygui_cursor_state_save(pointer)
        }
    }

    // ---- read-only test seams ----

    /// Identity of this view's own permanently attached GL context, or nil
    /// before its first frame / after teardown. Returns identity only, never
    /// the renderer or its mutable state.
    var diagnosticGLContextIdentity: ObjectIdentifier? {
        MCUIRenderer.shared.contextIdentity(for: self)
    }

    /// True while this view's own GL context exists and is still attached to
    /// this view's drawable.
    var diagnosticGLContextIsAttached: Bool {
        MCUIRenderer.shared.isContextAttached(to: self)
    }

    /// The raylib KeyboardKey mapped for a macOS virtual key code, or nil
    /// when unmapped. Pure read-only mapping diagnostic.
    static func diagnosticRaylibKey(forMacKeyCode keyCode: UInt16) -> Int32? {
        MCUIKeyMap.raylibKey(forMacKeyCode: keyCode)
    }

    // ---- teardown ----

    /// Tear the view's ChimeraUI state down: stop the timer, remove the
    /// window observers, cancel and destroy the MCUI, detach this view's own
    /// GL context, release the retained host context, free the snapshot, and
    /// close the primary/platform after the last view. Idempotent, and the
    /// view is single-use afterwards.
    private func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        stopFrameTimer()
        // A view going away must not strand the not-allowed cursor.
        pointerInside = false
        restoreCursorOnExit()
        let observers = notificationObservers
        notificationObservers.removeAll()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }

        if let ui {
            mcui_cancel(ui)
            mcui_destroy(ui)
            self.ui = nil
        }
        // Detach this view's own GL context before unregistering: if this is
        // the last live view, unregisterView calls shutdown() (which makes the
        // primary current and closes raylib) and must not run while the dying
        // view still owns a view-attached context. detachView is idempotent;
        // unregisterView(_:) also detaches first to preserve this invariant.
        MCUIRenderer.shared.detachView(self)
        if let hostContext {
            Unmanaged<AnyObject>.fromOpaque(hostContext).release()
            self.hostContext = nil
            MCUIRenderer.shared.unregisterView(self)
        }
        if let coreSnapshot {
            coreSnapshot.deallocate()
            self.coreSnapshot = nil
        }
        coreSnapshotSize = 0
        pendingTransitions.removeAll(keepingCapacity: true)
        pendingMousePosition = nil
        pendingWheel = .zero
        pendingFocusTransitions.removeAll(keepingCapacity: true)
        pendingCursorTransitions.removeAll(keepingCapacity: true)
        trackedButtonsDown.removeAll()
        trackedKeysDown.removeAll()
    }
}
