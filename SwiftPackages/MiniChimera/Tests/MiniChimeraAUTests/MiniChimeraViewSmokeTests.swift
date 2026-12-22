// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// MiniChimeraViewSmokeTests — one physical-display smoke scenario for the
// AppKit host view: two NSWindows, each showing one 640x400 MiniChimeraView
// over a probe MiniChimeraViewModel (no engine, no AudioComponentInstance),
// must both render frames through the process-shared NSOpenGLContext and
// stop rendering when their windows are ordered out.
//
// The head-build counter is the render signal: mcui_frame calls the host's
// build_head callback at a bounded rate, so a counter > 0 proves the frame
// protocol ran (context bound, snapshot imported, events drained, UI frame
// drawn, model driven through the C shims) for that view.
//
// This scenario needs a real display: run it alone, not in parallel with
// another UI test.

import AppKit
import ChimeraEngine
import MiniChimeraAU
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
    /// Two windows, one view each: both render through the shared context,
    /// and both stop after their windows are ordered out.
    func testTwoViewsRenderThroughSharedContextAndStopWhenOrderedOut() throws {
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
            // Removing the views first triggers their deterministic teardown
            // (detach -> viewDidMoveToWindow(nil) -> mcui_destroy, view
            // unregistered); the last view closing also closes the shared
            // platform. Then close the windows themselves.
            viewA.removeFromSuperview()
            viewB.removeFromSuperview()
            windowA.orderOut(nil)
            windowB.orderOut(nil)
            windowA.close()
            windowB.close()
        }

        windowA.orderFrontRegardless()
        windowB.orderFrontRegardless()

        // Pump the main runloop up to 2 s until both views have rendered at
        // least one frame. One runloop pump covers the timer tick, the
        // display cycle and the async occlusion update.
        let renderDeadline = Date().addingTimeInterval(2)
        while (probeA.headCallCount == 0 || probeB.headCallCount == 0), Date() < renderDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        func renderDiagnostics(_ window: NSWindow, _ view: NSView) -> String {
            let bounds = view.bounds
            let occlusion = window.occlusionState.rawValue
            return String(
                format: "occlusion=0x%x windowVisible=%d windowMiniaturized=%d bounds=%.1fx%.1f",
                occlusion, window.isVisible ? 1 : 0, window.isMiniaturized ? 1 : 0,
                bounds.width, bounds.height)
        }

        XCTAssertGreaterThan(
            probeA.headCallCount, 0,
            "view A never rendered: \(renderDiagnostics(windowA, viewA))")
        XCTAssertGreaterThan(
            probeB.headCallCount, 0,
            "view B never rendered: \(renderDiagnostics(windowB, viewB))")

        // Order both windows out: rendering must stop. The hidden edge
        // cancels the UI, invalidates the display timer and releases tracked
        // input; one frame may already be in flight at the orderOut, so a
        // single extra head build per view is tolerated.
        windowA.orderOut(nil)
        windowB.orderOut(nil)
        let countAAfterOut = probeA.headCallCount
        let countBAfterOut = probeB.headCallCount

        let settleDeadline = Date().addingTimeInterval(0.3)
        while Date() < settleDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertLessThanOrEqual(
            probeA.headCallCount, countAAfterOut + 1,
            "view A kept rendering after orderOut (\(probeA.headCallCount) vs \(countAAfterOut))")
        XCTAssertLessThanOrEqual(
            probeB.headCallCount, countBAfterOut + 1,
            "view B kept rendering after orderOut (\(probeB.headCallCount) vs \(countBAfterOut))")
    }
}
