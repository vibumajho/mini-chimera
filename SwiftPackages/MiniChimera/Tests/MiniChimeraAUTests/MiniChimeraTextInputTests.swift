// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// Pure unit coverage for the AppKit key-event character filter used by
// MiniChimeraView.recordKeyEvent: printable text scalars only, so Backspace
// (event.characters U+007F), other controls, and AppKit function keys never
// enter the shared UI's char queue while their raylib key states still do.

import XCTest
@testable import MiniChimeraAU

final class MiniChimeraTextInputTests: XCTestCase {
    func testPrintableCharactersArePreservedInOrder() {
        let characters = "0123.%-\u{00E9} Z"
        XCTAssertEqual(
            MCUITextInput.enqueuedCodepoints(from: characters),
            [0x30, 0x31, 0x32, 0x33, 0x2E, 0x25, 0x2D, 0xE9, 0x20, 0x5A])
    }

    func testBackspaceDeleteEventInjectsNoCharacter() {
        // AppKit Backspace keyDown carries NSDeleteCharacter (U+007F).
        XCTAssertTrue(MCUITextInput.enqueuedCodepoints(from: "\u{7F}").isEmpty)
        XCTAssertFalse(MCUITextInput.isEnqueuedTextScalar("\u{7F}".unicodeScalars.first!))
    }

    func testControlsAndAppKitFunctionKeysAreExcluded() {
        // C0 controls U+0000...U+001F, DEL U+007F, and AppKit's private-use
        // function-key range U+F700...U+F7FF (arrows, forward delete, etc.).
        let excluded = "\u{0}\u{9}\u{D}\u{1B}\u{1F}\u{7F}\u{F700}\u{F703}\u{F728}\u{F7FF}"
        for scalar in excluded.unicodeScalars {
            XCTAssertFalse(
                MCUITextInput.isEnqueuedTextScalar(scalar),
                "U+\(String(scalar.value, radix: 16, uppercase: true)) must not be injected")
        }

        let mixed = "\u{7F}\r\t\u{1B}\u{F700}\u{F703}\u{F728}9\u{2E}"
        XCTAssertEqual(MCUITextInput.enqueuedCodepoints(from: mixed), [0x39, 0x2E])
    }

    func testPrintablesAdjacentToFunctionKeyRangeAreAllowed() {
        // The exclusion is exactly 0xF700...0xF7FF; adjacent scalars are
        // governed only by the >= U+0020 and != DEL rules.
        let before = "\u{F6FF}".unicodeScalars.first!
        let after = "\u{F800}".unicodeScalars.first!
        XCTAssertTrue(MCUITextInput.isEnqueuedTextScalar(before))
        XCTAssertTrue(MCUITextInput.isEnqueuedTextScalar(after))
        XCTAssertEqual(
            MCUITextInput.enqueuedCodepoints(from: "\u{F6FF}\u{F800}"),
            [0xF6FF, 0xF800])
    }
}
