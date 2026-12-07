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

@testable import Attune

@Suite("Shift Mode Toggle Tests", .serialized)
final class ShiftModeToggleTests {

    private let leftShiftKeyCode = UInt16(kVK_Shift)
    private let rightShiftKeyCode = UInt16(kVK_RightShift)

    private func makeDetector(
        maxTapDuration: TimeInterval = 0.5,
        pointerAge: TimeInterval? = 10.0
    ) -> ModifierTapDetector {
        ModifierTapDetector(
            modifier: .shift,
            maxTapDuration: maxTapDuration,
            secondsSinceLastPointerEvent: { pointerAge }
        )
    }

    @Test("左 Shift 單擊切換模式")
    func testLeftShiftTap() {
        let detector = makeDetector()
        let down = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        #expect(!down)

        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.15)
        #expect(up)
    }

    @Test("右 Shift 單擊切換模式")
    func testRightShiftTap() {
        let detector = makeDetector()
        let down = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        #expect(!down)

        let up = detector.handleFlagsChanged(
            keyCode: rightShiftKeyCode, modifierFlags: [], timestamp: 100.2)
        #expect(up)
    }

    @Test("按住 Shift 超過 0.5 秒不切換")
    func testLongHoldDoesNotToggle() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.51)
        #expect(!up)
    }

    @Test("剛好 0.5 秒邊界仍可切換")
    func testExactBoundaryToggles() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.5)
        #expect(up)
    }

    @Test("Shift 搭配其他按鍵時取消切換")
    func testShiftWithOtherKeyCancelsToggle() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        detector.cancel()
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.1)
        #expect(!up)
    }

    @Test("Shift 搭配 Command、Option、Control 或 Fn 時取消切換")
    func testShiftWithOtherModifiersCancelsToggle() {
        let extraModifiers: [NSEvent.ModifierFlags] = [.command, .option, .control, .function]
        for extra in extraModifiers {
            let detector = makeDetector()
            _ = detector.handleFlagsChanged(
                keyCode: leftShiftKeyCode, modifierFlags: [.shift, extra], timestamp: 100.0)
            let up = detector.handleFlagsChanged(
                keyCode: leftShiftKeyCode, modifierFlags: [extra], timestamp: 100.1)
            #expect(!up)
        }
    }

    @Test("按住 Shift 期間按下 Caps Lock 或其他修飾鍵時取消切換")
    func testNonShiftFlagsChangedDuringHoldCancelsToggle() {
        let detector = makeDetector()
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

    @Test("同時按下左右 Shift 不觸發切換")
    func testBothShiftsPressedDoesNotToggle() {
        let detector = makeDetector()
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

    @Test("呼叫 reset 清除等待中的 Shift 狀態")
    func testResetClearsPendingState() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        detector.reset()
        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.1)
        #expect(!up)
    }

    @Test("按住 Shift 期間發生滑鼠點擊或滾輪時取消切換，先前點擊不誤擋")
    func testPointerEventDuringShiftHoldCancelsToggle() {
        var currentPointerAge: TimeInterval? = 0.8
        let detector = ModifierTapDetector(
            modifier: .shift,
            secondsSinceLastPointerEvent: { currentPointerAge }
        )

        // 情況 1：按住 Shift 期間發生新滑鼠操作，放開時指標事件距今時間變短，應取消切換。
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        currentPointerAge = 0.1
        let upDuringClick = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.3)
        #expect(!upDuringClick)

        // 情況 2：按下前原本無滑鼠紀錄，按住期間發生滑鼠操作，應取消切換。
        currentPointerAge = nil
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        currentPointerAge = 0.15
        let upAfterNilDown = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.2)
        #expect(!upAfterNilDown)

        // 情況 3：Shift 按下前剛點過滑鼠（0.05 秒前），按住 0.15 秒放開（距今 0.20 秒），未再點擊應正常切換。
        currentPointerAge = 0.05
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        currentPointerAge = 0.20
        let upAfterPriorClick = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.15)
        #expect(upAfterPriorClick)

        // 情況 4：Shift 按下前剛點過滑鼠（0.02 秒前），按住 0.30 秒期間又點擊一次（放開前 0.25 秒），應取消切換。
        currentPointerAge = 0.02
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        currentPointerAge = 0.25
        let upWithClickInsideLongerHold = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.30)
        #expect(!upWithClickInsideLongerHold)
    }

    @Test("timestamp 為 0 時仍正常判斷切換與滑鼠防誤觸")
    func testZeroTimestampShiftTapAndPointerCancellation() {
        var currentPointerAge: TimeInterval? = 5.0
        let detector = ModifierTapDetector(
            modifier: .shift,
            secondsSinceLastPointerEvent: { currentPointerAge }
        )

        // 無滑鼠操作且 timestamp 均為 0，放開時應正常切換。
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 0.0)
        currentPointerAge = 5.2
        let upClean = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 0.0)
        #expect(upClean)

        // 按住期間發生滑鼠操作，即使 timestamp 為 0 仍應取消切換。
        currentPointerAge = 0.8
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 0.0)
        currentPointerAge = 0.1
        let upWithPointer = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 0.0)
        #expect(!upWithPointer)
    }

    @Test("Shift 按住期間收到同一顆 Shift 的重複 flagsChanged 仍可切換")
    func testDuplicateFlagsChangedDuringShiftHold() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.0)
        let duplicate = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [.shift], timestamp: 100.05)
        #expect(!duplicate)

        let up = detector.handleFlagsChanged(
            keyCode: leftShiftKeyCode, modifierFlags: [], timestamp: 100.15)
        #expect(up)
    }

    @Test("相容 keyCode 為 0 的 Shift 事件並擋掉組合修飾鍵")
    func testZeroKeyCodeShiftCompatibilityAndModifierGuard() {
        let detector = makeDetector()
        _ = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [.shift], timestamp: 100.0)
        let upClean = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [], timestamp: 100.15)
        #expect(upClean)

        // 搭配 Command 鍵時不可觸發切換。
        _ = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [.shift, .command], timestamp: 101.0)
        let upWithCommand = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [.command], timestamp: 101.1)
        #expect(!upWithCommand)

        // 按住期間切換 Caps Lock 狀態不可觸發切換。
        _ = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [.shift], timestamp: 102.0)
        let upWithCapsChanged = detector.handleFlagsChanged(
            keyCode: 0, modifierFlags: [.capsLock], timestamp: 102.1)
        #expect(!upWithCapsChanged)
    }

    @MainActor
    @Test("InputModeStateManager toggles and resets on external input source switch")
    func testInputModeStateManagerAndExternalSwitchReset() {
        var featureEnabled = true
        let manager = InputModeStateManager(
            ownBundleIdentifier: "com.archcross.inputmethod.Attune",
            observeSystemNotifications: false,
            isFeatureEnabled: { featureEnabled }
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
        featureEnabled = false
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

    @MainActor
    @Test("提示框依文字調整大小，過長的建議換行")
    func testTooltipControllerSize() throws {
        let controller = TooltipController()
        let window = try #require(controller.window)
        defer { controller.hide() }
        func size(_ text: String) -> NSSize {
            controller.show(tooltip: text, at: NSPoint(x: 100, y: 400))
            return window.frame.size
        }
        let mode = size("英")
        let suggestion = size("建議：這杯咖啡實在太苦了。（單按 ⌥ 採納）")
        let long = size("建議：" + String(repeating: "這杯咖啡實在太苦了，", count: 12))
        #expect(mode.width > mode.height)
        #expect(suggestion.height == mode.height)
        #expect(suggestion.width > mode.width)
        #expect(long.width < 480)
        #expect(long.height > mode.height * 2)
        #expect(size("英") == mode)
        #expect(!window.isOpaque)
    }
}

@Suite("Option 單擊採納")
struct OptionTapTests {
    private let left = UInt16(kVK_Option)
    private let right = UInt16(kVK_RightOption)

    @Test("左右 Option 均在同一顆鍵放開時觸發", arguments: [kVK_Option, kVK_RightOption])
    func testOptionTap(keyCode: Int) {
        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })
        let key = UInt16(keyCode)

        #expect(!detector.handleFlagsChanged(keyCode: key, modifierFlags: [], timestamp: 1))
        #expect(!detector.handleFlagsChanged(keyCode: key, modifierFlags: .option, timestamp: 2))
        #expect(!detector.handleFlagsChanged(keyCode: key, modifierFlags: .option, timestamp: 2.1))
        #expect(detector.handleFlagsChanged(keyCode: key, modifierFlags: [], timestamp: 2.2))
        #expect(!detector.handleFlagsChanged(keyCode: key, modifierFlags: [], timestamp: 2.3))
    }

    @Test("長按、換手放開或同時按左右 Option 均不觸發")
    func testLongHoldAndOtherOptionKey() {
        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 1)
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.51))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 2)
        #expect(!detector.handleFlagsChanged(keyCode: right, modifierFlags: [], timestamp: 2.1))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 3)
        _ = detector.handleFlagsChanged(keyCode: right, modifierFlags: .option, timestamp: 3.1)
        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 3.2)
        #expect(!detector.handleFlagsChanged(keyCode: right, modifierFlags: [], timestamp: 3.3))
    }

    @Test("其他按鍵、修飾鍵及滑鼠操作都會取消 Option 單擊")
    func testChordAndPointerCancellation() {
        var pointerAge: TimeInterval = 10
        let detector = ModifierTapDetector(
            modifier: .option, secondsSinceLastPointerEvent: { pointerAge })

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 1)
        detector.cancel()
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.2))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 2)
        _ = detector.handleFlagsChanged(
            keyCode: UInt16(kVK_Shift), modifierFlags: [.option, .shift], timestamp: 2.1)
        _ = detector.handleFlagsChanged(
            keyCode: UInt16(kVK_Shift), modifierFlags: .option, timestamp: 2.2)
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 2.3))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 3)
        pointerAge = 0.05
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 3.2))
    }

    @Test("按下時尚無建議，或按住期間建議更換，都須再次短按")
    func testSuggestionAppearanceAndReplacement() {
        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })

        _ = detector.handleFlagsChanged(
            keyCode: left, modifierFlags: .option, timestamp: 1, canBeginTap: false)
        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 1.1)
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.2))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 2)
        detector.cancel()
        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 2.1)
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 2.2))

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 3)
        #expect(detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 3.2))
    }

    @Test("切換欄位時已按住 Option 不會在新欄位觸發")
    func testActivationWithOptionAlreadyHeld() {
        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })

        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 1)
        detector.reset(modifierIsDown: true)
        _ = detector.handleFlagsChanged(keyCode: left, modifierFlags: .option, timestamp: 1.1)
        #expect(!detector.handleFlagsChanged(keyCode: left, modifierFlags: [], timestamp: 1.2))
    }
}
