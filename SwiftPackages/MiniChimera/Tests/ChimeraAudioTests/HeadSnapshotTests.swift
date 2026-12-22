/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors */

import AVFoundation
import AudioToolbox
@testable import ChimeraAudio
import ChimeraAudio
import ChimeraCore
import ChimeraEngine
import XCTest

/// Head publication through the two-slot seqlock: the initial publish,
/// the UI-side copy, the render-thread cadence, and the lifetime.
final class HeadSnapshotTests: XCTestCase {
    private func makeEngine(rate: Double = 44100) -> ChimeraRenderEngine {
        let engine = ChimeraRenderEngine()
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: rate, maximumFrames: 4096))
        return engine
    }

    /// Structural sanity of one copied head: the paths the engine always
    /// fills, and a few finite points.
    private func assertValidHead(_ head: ChimeraHead, _ label: String) {
        XCTAssertGreaterThan(head.skin.count, 0, "\(label): skin")
        XCTAssertGreaterThan(head.airway.count, 0, "\(label): airway")
        XCTAssertGreaterThan(head.tongue.count, 0, "\(label): tongue")
        XCTAssertGreaterThan(head.nasal.count, 0, "\(label): nasal")
        XCTAssertGreaterThan(head.skull.count, 0, "\(label): skull")
        XCTAssertGreaterThan(head.brain.count, 0, "\(label): brain")
        XCTAssertLessThanOrEqual(head.skin.count, Int32(CHIMERA_HEAD_POINTS))
        XCTAssertTrue(head.skin.points.0.x.isFinite && head.skin.points.0.y.isFinite, "\(label): first point")
        XCTAssertTrue(head.eye_rx > 0 && head.eye_rx.isFinite, "\(label): eye")
    }

    private func copyHead(_ engine: ChimeraRenderEngine) -> ChimeraHead? {
        var head = ChimeraHead()
        guard engine.copyHead(into: &head) else { return nil }
        return head
    }

    func testInitialHeadCopiesAndIsValidImmediately() {
        let engine = makeEngine()
        let head = copyHead(engine)
        XCTAssertNotNil(head, "the initial head is published at allocation")
        assertValidHead(head!, "initial")
    }

    func testUnallocatedCopyFailsAndLeavesOutUntouched() {
        let engine = ChimeraRenderEngine() // never allocated
        var head = ChimeraHead()
        withUnsafeMutableBytes(of: &head) { raw in
            memset(raw.baseAddress!, 0x5A, raw.count)
        }
        let before = withUnsafeBytes(of: head) { Data($0) }
        XCTAssertFalse(engine.copyHead(into: &head))
        let after = withUnsafeBytes(of: head) { Data($0) }
        XCTAssertEqual(before, after, "a failed copy leaves out untouched")
    }

    func testHeadRepublishesOnlyAfterTheCadence() {
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        _ = Driver.render(engine, frames: 128, timestamp: &time) // start the preview

        // The engine re-publishes at most once per 1470 rendered frames.
        // The preview-start block already rendered 128; 1000 more keep
        // the total (1128) below the cadence, so the published frame is
        // still the initial one.
        XCTAssertEqual(engine.headFramesSincePublish, 128, "the preview-start block rendered 128 frames")
        _ = Driver.render(engine, frames: 1000, timestamp: &time)
        XCTAssertEqual(engine.headFramesSincePublish, 1128)
        let beforePublish = copyHead(engine)
        XCTAssertNotNil(beforePublish)

        // Crossing the cadence re-publishes: the counter resets and the
        // copy still succeeds with a valid head.
        _ = Driver.render(engine, frames: 600, timestamp: &time)
        XCTAssertEqual(engine.headFramesSincePublish, 0, "the publish consumed the cadence budget")
        let afterPublish = copyHead(engine)
        XCTAssertNotNil(afterPublish)
        assertValidHead(afterPublish!, "after cadence")
    }

    func testPublishedHeadIsValidAfterSustainedRendering() {
        let engine = makeEngine(rate: 48000)
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.iy, hz: 200))
        // A few thousand frames at 48k through the resampled path: the
        // head keeps publishing a valid midsagittal profile.
        for _ in 0..<8 {
            let result = Driver.render(engine, frames: 512, timestamp: &time)
            XCTAssertEqual(result.status, noErr)
        }
        let head = copyHead(engine)
        XCTAssertNotNil(head)
        assertValidHead(head!, "48k sustained")
    }

    func testHeadCopyIsSafeWhileRendering() {
        // The UI thread copies while the render thread publishes: every
        // copy either succeeds or fails cleanly, never torn.
        let engine = makeEngine()
        var time: AUEventSampleTime = 0
        XCTAssertTrue(engine.enqueuePreviewStart(.aa, hz: 220))
        let copies = Copies()
        let uiThread = Thread {
            var head = ChimeraHead()
            for _ in 0..<200 {
                if engine.copyHead(into: &head) {
                    copies.record(head)
                }
            }
        }
        uiThread.start()
        for _ in 0..<40 {
            _ = Driver.render(engine, frames: 256, timestamp: &time)
        }
        while uiThread.isFinished == false {
            Thread.sleep(forTimeInterval: 0.002)
        }
        XCTAssertGreaterThan(copies.validCount, 0, "the UI copied heads while rendering")
        XCTAssertEqual(copies.invalidCount, 0, "every copied head was structurally valid")
    }

    /// Thread-safe collection of copied heads' validity.
    private final class Copies: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var validCount = 0
        private(set) var invalidCount = 0

        func record(_ head: ChimeraHead) {
            lock.lock()
            // Structural check without assertions (off the main thread):
            // a copied head must carry the filled paths.
            let valid = head.skin.count > 0 && head.airway.count > 0 && head.tongue.count > 0
                && head.skin.count <= Int32(CHIMERA_HEAD_POINTS)
                && head.skin.points.0.x.isFinite
            if valid {
                validCount += 1
            } else {
                invalidCount += 1
            }
            lock.unlock()
        }
    }

    func testHeadSnapshotLifecycle() {
        // Deallocate destroys the snapshot; a copy fails afterwards, and
        // a re-allocation brings a fresh initial head back.
        let engine = makeEngine()
        XCTAssertNotNil(copyHead(engine))
        engine.deallocateRenderResources()
        XCTAssertNil(copyHead(engine), "no snapshot while unallocated")
        XCTAssertTrue(engine.allocateRenderResources(sampleRate: 44100, maximumFrames: 1024))
        XCTAssertNotNil(copyHead(engine), "a fresh initial head after re-allocation")
        assertValidHead(copyHead(engine)!, "reallocated")
    }
}
