// Copyright (c) 2026 and onwards The ArchCross Attune Authors.
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
// OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.

import Carbon
import Cocoa
import Testing
import TooltipUI

@testable import McBopomofo

@Suite("Shift Mode Toggle Tests", .serialized)
final class ShiftModeToggleTests {

    private let leftShiftKeyCode = UInt16(kVK_Shift)
    private let rightShiftKeyCode = UInt16(kVK_RightShift)

    private func makeDetector(
        maxTapDuration: TimeInterval = 0.5,
        pointerAge: TimeInterval? = 10.0,
        uptime: TimeInterval = 100.2
    ) -> ShiftModeToggleDetector {
        ShiftModeToggleDetector(
            maxTapDuration: maxTapDuration,
            secondsSinceLastPointerEvent: { pointerAge },
            currentSystemUptime: { uptime }
        )
    }

    @Test("Left Shift tap toggles mode")
    func testLeftShiftTap() {
        let detector = makeDetector(uptime: 100.15)
        let down = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        #expect(!down)

        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.15)
        #expect(up)
    }

    @Test("Right Shift tap toggles mode")
    func testRightShiftTap() {
        let detector = makeDetector(uptime: 100.2)
        let down = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        #expect(!down)

        let up = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [], timestamp: 100.2)
        #expect(up)
    }

    @Test("Holding Shift longer than 0.5 seconds does not toggle")
    func testLongHoldDoesNotToggle() {
        let detector = makeDetector(uptime: 100.51)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.51)
        #expect(!up)
    }

    @Test("Exact 0.5 second boundary still toggles")
    func testExactBoundaryToggles() {
        let detector = makeDetector(uptime: 100.5)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.5)
        #expect(up)
    }

    @Test("Shift plus another key cancels toggle")
    func testShiftWithOtherKeyCancelsToggle() {
        let detector = makeDetector(uptime: 100.1)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        detector.cancel()
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.1)
        #expect(!up)
    }

    @Test("Shift with Command, Option, Control, or Fn cancels toggle")
    func testShiftWithOtherModifiersCancelsToggle() {
        let extraModifiers: [NSEvent.ModifierFlags] = [.command, .option, .control, .function]
        for extra in extraModifiers {
            let detector = makeDetector(uptime: 100.1)
            _ = detector.handleFlagsChanged(
                keyCode: leftShiftKeyCode, modifierFlags: [.shift, extra], timestamp: 100.0)
            let up = detector.handleFlagsChanged(
                keyCode: leftShiftKeyCode, modifierFlags: [extra], timestamp: 100.1)
            #expect(!up)
        }
    }

    @Test("CapsLock or non-Shift flagsChanged during Shift hold cancels toggle")
    func testNonShiftFlagsChangedDuringHoldCancelsToggle() {
        let detector = makeDetector(uptime: 100.1)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let capsChanged = detector.handleFlagsChanged(
            keyCode: UInt16(kVK_CapsLock),
            modifierFlags: [.shift, .capsLock],
            timestamp: 100.05)
        #expect(!capsChanged)
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.capsLock], timestamp: 100.1)
        #expect(!up)
    }

    @Test("Pressing both Left and Right Shift together does not toggle")
    func testBothShiftsPressedDoesNotToggle() {
        let detector = makeDetector(uptime: 100.2)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        _ = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [.shift], timestamp: 100.05)
        let upRight = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [.shift], timestamp: 100.15)
        let upLeft = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.2)
        #expect(!upRight)
        #expect(!upLeft)
    }

    @Test("Reset clears pending Shift state")
    func testResetClearsPendingState() {
        let detector = makeDetector(uptime: 100.1)
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        detector.reset()
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.1)
        #expect(!up)
    }

    @Test("Pointer event during Shift hold cancels toggle (Shift+click or Shift+scroll)")
    func testPointerEventDuringShiftHoldCancelsToggle() {
        var currentPointerAge: TimeInterval? = 0.1
        var currentUptime: TimeInterval = 100.3
        let detector = ShiftModeToggleDetector(
            secondsSinceLastPointerEvent: { currentPointerAge },
            currentSystemUptime: { currentUptime }
        )

        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let upDuringClick = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.3)
        #expect(!upDuringClick)

        // Dispatch delay edge case: pointer occurred right after Shift down.
        currentPointerAge = 0.21
        currentUptime = 100.22
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let upDelayed = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.2)
        #expect(!upDelayed)

        // Pointer event happened before Shift was pressed -> should toggle normally.
        currentPointerAge = 0.5
        currentUptime = 100.15
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let upBeforeShift = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.15)
        #expect(upBeforeShift)
    }

    @Test("Preferences shiftKeyToggleChineseEnglishEnabled defaults to true and persists")
    func testPreferenceDefaultAndPersistence() {
        let key = "ShiftKeyToggleChineseEnglishEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        #expect(Preferences.shiftKeyToggleChineseEnglishEnabled == true)
        Preferences.populateDefaults()
        #expect(Preferences.shiftKeyToggleChineseEnglishEnabled == true)
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == true)

        Preferences.shiftKeyToggleChineseEnglishEnabled = false
        #expect(Preferences.shiftKeyToggleChineseEnglishEnabled == false)
    }

    @MainActor
    @Test("InputModeStateManager toggles and resets on external input source switch")
    func testInputModeStateManagerAndExternalSwitchReset() {
        let key = "ShiftKeyToggleChineseEnglishEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        Preferences.shiftKeyToggleChineseEnglishEnabled = true
        let manager = InputModeStateManager(
            ownBundleIdentifier: "com.archcross.inputmethod.Attune",
            observeSystemNotifications: false
        )
        #expect(manager.effectiveEnglishMode == false)

        let turnedEnglish = manager.toggleEnglishMode()
        #expect(turnedEnglish == true)
        #expect(manager.effectiveEnglishMode == true)

        // Same bundle ID does not reset.
        manager.handleSelectedInputSourceChanged(bundleID: "com.archcross.inputmethod.Attune")
        #expect(manager.effectiveEnglishMode == true)

        // Switching to ABC (e.g. Caps Lock) resets back to Chinese mode.
        manager.handleSelectedInputSourceChanged(bundleID: "com.apple.keylayout.ABC")
        #expect(manager.effectiveEnglishMode == false)

        // Turning off preference disables effective English mode.
        _ = manager.toggleEnglishMode()
        #expect(manager.effectiveEnglishMode == true)
        Preferences.shiftKeyToggleChineseEnglishEnabled = false
        #expect(manager.effectiveEnglishMode == false)
        #expect(manager.toggleEnglishMode() == false)
    }

    @MainActor
    @Test("TooltipController auto-hides after configured duration")
    func testTooltipControllerAutoHide() async throws {
        let controller = TooltipController()
        controller.show(tooltip: "英", at: NSPoint(x: 100, y: 100), autoHideAfter: 0.05)
        #expect(controller.window?.isVisible == true)

        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(controller.window?.isVisible == false)
    }
}
