// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// MiniChimeraViewSmokeTests — one physical-display smoke scenario for the
// AppKit host view: two NSWindows, each showing one 640x400 MiniChimeraView
// over a probe MiniChimeraViewModel (no engine, no AudioComponentInstance),
// must both render frames through their own permanently attached
// NSOpenGLContexts in one shared GL object group (the persistent primary
// context). Both contexts must stay attached and both frame streams must keep
// advancing while the other view renders. Removing the first-created view
// must detach only its own context while the second stays attached and keeps
// rendering; ordering out the remaining window must stop rendering.
//
// The head-build counter is the render signal: mcui_frame calls the host's
// build_head callback at a bounded rate, so a counter growing over time
// proves the frame protocol ran (per-view context current, snapshot imported,
// events drained, dt-driven UI frame, model driven through the C shims) for
// that view. Diagnostic context identity/attachment checks prove each view keeps
// its own drawable in the shared object group instead of one context being
// retargeted between views.
//
// This scenario needs a real display: run it alone, not in parallel with
// another UI test.

import AppKit
import ChimeraEngine
@testable import MiniChimeraAU
import XCTest

/// The probe view model: pure local state, no engine and no host instance.
/// Getters answer from the static parameter catalog defaults, pitch 112 Hz,
/// phoneme catalog index 0, never started. Setters only record local
/// mirrors (no notifications, no engine calls). uiBuildHead zeroes the
/// output struct, reports success and counts the call — the counter is the
/// smoke test's render signal.
@MainActor
private final class ProbeViewModel: MiniChimeraViewModel {
    /// Number of head builds the UI asked for (one per head rebuild frame).
    private(set) var headCallCount = 0

    // Setter mirrors: recorded, never forwarded.
    private(set) var lastSetParameter: (parameter: Int32, value: Float)?
    private(set) var lastBodyMix: (gender: Float, age: Float)?
    private(set) var lastPitch: Float = 112
    private(set) var selectedPhonemes: [String] = []
    private(set) var previewsStarted: [String] = []
    private(set) var previewStops = 0

    func uiGetParameter(_ parameter: Int32) -> Float {
        // Engine parameters keep their ChimeraParameter index as the AU
        // address, so the catalog's defaultValues table answers directly
        // (the table's key type is a UInt32 alias).
        MiniChimeraParameterCatalog.defaultValues[UInt32(bitPattern: parameter)] ?? 0
    }

    func uiSetParameter(_ parameter: Int32, _ value: Float) {
        lastSetParameter = (parameter, value)
    }

    func uiSetBodyMix(_ gender: Float, _ age: Float) {
        lastBodyMix = (gender, age)
    }

    func uiGetPitch() -> Float { 112 }

    func uiSetPitch(_ hz: Float) {
        lastPitch = hz
    }

    func uiGetPhoneme() -> Int32 { 0 }

    func uiSelectPhoneme(_ symbol: String) {
        selectedPhonemes.append(symbol)
    }

    func uiStartPreview(_ symbol: String, _ hz: Float) -> Int32 {
        previewsStarted.append(symbol)
        return 0
    }

    func uiStopPreview() {
        previewStops += 1
    }

    func uiIsStarted() -> Bool { false }

    func uiBuildHead(_ out: UnsafeMutablePointer<ChimeraHead>) -> Int32 {
        out.pointee = ChimeraHead()
        headCallCount += 1
        return 0
    }
}

@MainActor
final class MiniChimeraViewSmokeTests: XCTestCase {
    /// Pure mapping check (no display): Backspace's macOS virtual key code
    /// still maps to raylib's KEY_BACKSPACE, which key state injection keeps.
    func testBackspaceMacKeyCodeStillMapsToRaylibKeyBackspace() {
        XCTAssertEqual(MiniChimeraView.diagnosticRaylibKey(forMacKeyCode: 0x33), 259)
    }

    /// Two windows, one view each: both render through their own contexts in
    /// one shared object group, both keep advancing, removing view A first
    /// detaches only A while B keeps rendering, and ordering out B stops it.
    func testTwoViewsRenderThroughPerViewContextsAndStopWhenOrderedOut() throws {
        // A test runner is not a foreground app; windows only reach the
        // screen (and gain occlusionState .visible) once the app is active.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)

        let probeA = ProbeViewModel()
        let probeB = ProbeViewModel()
        let viewA = MiniChimeraView(model: probeA)
        let viewB = MiniChimeraView(model: probeB)

        let windowA = NSWindow(
            contentRect: NSRect(x: 30, y: 40, width: 640, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        windowA.title = "MiniChimeraView smoke A"
        windowA.isReleasedWhenClosed = false
        windowA.collectionBehavior = [.moveToActiveSpace]
        windowA.contentView = viewA

        let windowB = NSWindow(
            contentRect: NSRect(x: 690, y: 40, width: 640, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        windowB.title = "MiniChimeraView smoke B"
        windowB.isReleasedWhenClosed = false
        windowB.collectionBehavior = [.moveToActiveSpace]
        windowB.contentView = viewB

        defer {
            // Idempotent cleanup: removing the views triggers deterministic
            // teardown (detach that view's own context -> viewDidMoveToWindow
            // (nil) -> mcui_destroy, view unregistered); the last view also
            // closes the primary/platform. Then close both windows.
            viewA.removeFromSuperview()
            viewB.removeFromSuperview()
            windowA.orderOut(nil)
            windowB.orderOut(nil)
            windowA.close()
            windowB.close()
        }

        windowA.orderFrontRegardless()
        windowB.orderFrontRegardless()

        /// Pump the main runloop in short steps until `condition` holds or the
        /// bounded timeout expires. No fixed long sleeps.
        func pump(_ timeout: TimeInterval, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition(), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func renderDiagnostics(_ window: NSWindow, _ view: MiniChimeraView) -> String {
            let bounds = view.bounds
            let occlusion = window.occlusionState.rawValue
            let context = view.diagnosticGLContextIdentity.map { String(describing: $0) } ?? "nil"
            let attached = view.diagnosticGLContextIsAttached ? 1 : 0
            return String(
                format: "occlusion=0x%x windowVisible=%d windowMiniaturized=%d bounds=%.1fx%.1f",
                occlusion, window.isVisible ? 1 : 0, window.isMiniaturized ? 1 : 0,
                bounds.width, bounds.height)
                + " context=\(context) attached=\(attached)"
        }

        // Both views must render at least one frame through their own
        // permanently attached context in the shared GL object group.
        pump(2.0) { probeA.headCallCount > 0 && probeB.headCallCount > 0 }

        XCTAssertGreaterThan(
            probeA.headCallCount, 0,
            "view A never rendered: \(renderDiagnostics(windowA, viewA))")
        XCTAssertGreaterThan(
            probeB.headCallCount, 0,
            "view B never rendered: \(renderDiagnostics(windowB, viewB))")

        let contextA = viewA.diagnosticGLContextIdentity
        let contextB = viewB.diagnosticGLContextIdentity
        XCTAssertNotNil(
            contextA,
            "view A has no attached GL context after rendering: \(renderDiagnostics(windowA, viewA))")
        XCTAssertNotNil(
            contextB,
            "view B has no attached GL context after rendering: \(renderDiagnostics(windowB, viewB))")
        if let contextA = contextA, let contextB = contextB {
            XCTAssertNotEqual(
                contextA, contextB,
                "views share one GL context identity instead of each owning its own context")
        }
        XCTAssertTrue(
            viewA.diagnosticGLContextIsAttached,
            "view A's GL context is not attached after rendering: \(renderDiagnostics(windowA, viewA))")
        XCTAssertTrue(
            viewB.diagnosticGLContextIsAttached,
            "view B's GL context is not attached after rendering: \(renderDiagnostics(windowB, viewB))")

        // Both frame streams must keep advancing while both windows render;
        // the old single retargeted context froze dt across alternating views.
        let countABeforeAdvance = probeA.headCallCount
        let countBBeforeAdvance = probeB.headCallCount
        pump(1.5) {
            probeA.headCallCount >= countABeforeAdvance + 2
                && probeB.headCallCount >= countBBeforeAdvance + 2
        }
        XCTAssertGreaterThanOrEqual(
            probeA.headCallCount, countABeforeAdvance + 2,
            "view A stopped advancing while view B rendered (\(probeA.headCallCount) vs \(countABeforeAdvance)): \(renderDiagnostics(windowA, viewA))")
        XCTAssertGreaterThanOrEqual(
            probeB.headCallCount, countBBeforeAdvance + 2,
            "view B stopped advancing while view A rendered (\(probeB.headCallCount) vs \(countBBeforeAdvance)): \(renderDiagnostics(windowB, viewB))")
        XCTAssertEqual(
            viewA.diagnosticGLContextIdentity, contextA,
            "view A's GL context identity changed while view B rendered")
        XCTAssertEqual(
            viewB.diagnosticGLContextIdentity, contextB,
            "view B's GL context identity changed while view A rendered")
        XCTAssertTrue(
            viewA.diagnosticGLContextIsAttached,
            "view A's GL context detached while view B rendered: \(renderDiagnostics(windowA, viewA))")
        XCTAssertTrue(
            viewB.diagnosticGLContextIsAttached,
            "view B's GL context detached while view A rendered: \(renderDiagnostics(windowB, viewB))")

        // Tear down the first-created view while B stays visible: only A's
        // own context detaches; the persistent primary/share object group and
        // B's attached context survive, and B keeps advancing.
        viewA.removeFromSuperview()
        pump(1.0) {
            viewA.diagnosticGLContextIdentity == nil && !viewA.diagnosticGLContextIsAttached
        }
        XCTAssertNil(
            viewA.diagnosticGLContextIdentity,
            "view A's GL context was not detached during teardown")
        XCTAssertFalse(
            viewA.diagnosticGLContextIsAttached,
            "view A still reports an attached GL context after teardown")
        XCTAssertEqual(
            viewB.diagnosticGLContextIdentity, contextB,
            "view B's GL context identity changed when view A tore down")
        XCTAssertTrue(
            viewB.diagnosticGLContextIsAttached,
            "view B lost its attached GL context when view A tore down: \(renderDiagnostics(windowB, viewB))")

        let countAAfterDetach = probeA.headCallCount
        let countBAfterADetach = probeB.headCallCount
        pump(1.5) { probeB.headCallCount >= countBAfterADetach + 2 }
        XCTAssertGreaterThanOrEqual(
            probeB.headCallCount, countBAfterADetach + 2,
            "view B stopped advancing after view A tore down (\(probeB.headCallCount) vs \(countBAfterADetach)): \(renderDiagnostics(windowB, viewB))")

        // Order B's window out (A was already torn down above): rendering must
        // stop. The hidden edge cancels the UI, invalidates the display timer
        // and releases tracked input; one frame already in flight is tolerated.
        windowB.orderOut(nil)
        let countBAfterOut = probeB.headCallCount
        let settleDeadline = Date().addingTimeInterval(0.3)
        while Date() < settleDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertLessThanOrEqual(
            probeB.headCallCount, countBAfterOut + 1,
            "view B kept rendering after orderOut (\(probeB.headCallCount) vs \(countBAfterOut))")
        // A was already torn down before B's orderOut phase; its counter must
        // have stayed frozen through B's continued rendering and settle.
        XCTAssertEqual(
            probeA.headCallCount, countAAfterDetach,
            "view A kept advancing after its teardown (\(probeA.headCallCount) vs \(countAAfterDetach))")
    }
}
