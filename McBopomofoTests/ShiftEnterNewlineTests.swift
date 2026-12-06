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

@testable import McBopomofo

@Suite("Shift+Enter 組字換行測試", .serialized)
final class ShiftEnterNewlineTests {

    private let returnKeyCode = UInt16(kVK_Return)
    private let keypadEnterKeyCode = UInt16(kVK_ANSI_KeypadEnter)

    @Test("組字中按 Shift+Return 應回傳組字區文字以便先送出再換行")
    func testComposingShiftReturnCommitsText() {
        let state = InputState.Inputting(composingBuffer: "你好", cursorIndex: 2)
        let result = ShiftEnterNewlineHandler.composingTextToCommit(
            eventType: .keyDown,
            keyCode: returnKeyCode,
            charCode: 13,
            modifierFlags: [.shift],
            state: state,
            featureEnabled: true,
            isEnglishMode: false
        )
        #expect(result == "你好")
    }

    @Test("組字中按數字鍵盤 Shift+Enter 應回傳組字區文字")
    func testComposingShiftKeypadEnterCommitsText() {
        let state = InputState.Inputting(composingBuffer: "早安", cursorIndex: 2)
        let result = ShiftEnterNewlineHandler.composingTextToCommit(
            eventType: .keyDown,
            keyCode: keypadEnterKeyCode,
            charCode: 3,
            modifierFlags: [.shift, .numericPad],
            state: state,
            featureEnabled: true,
            isEnglishMode: false
        )
        #expect(result == "早安")
    }

    @Test("組字中開啟 Caps Lock 時按 Shift+Enter 仍應回傳組字區文字")
    func testComposingShiftEnterWithCapsLockCommitsText() {
        let state = InputState.Inputting(composingBuffer: "測試", cursorIndex: 2)
        let result = ShiftEnterNewlineHandler.composingTextToCommit(
            eventType: .keyDown,
            keyCode: returnKeyCode,
            charCode: 13,
            modifierFlags: [.shift, .capsLock],
            state: state,
            featureEnabled: true,
            isEnglishMode: false
        )
        #expect(result == "測試")
    }

    @Test("透過 NSEvent 物件呼叫組字中 Shift+Enter 判斷")
    func testNSEventShiftEnterCommitsText() throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.shift],
                timestamp: 100.0,
                windowNumber: 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: returnKeyCode
            )
        )
        let state = InputState.Inputting(composingBuffer: "第一行", cursorIndex: 3)
        let result = ShiftEnterNewlineHandler.composingTextToCommit(
            event: event,
            state: state,
            featureEnabled: true,
            isEnglishMode: false
        )
        #expect(result == "第一行")
    }

    @Test("組字區為空時按 Shift+Enter 不介入")
    func testEmptyStateDoesNotInterceptShiftEnter() {
        let emptyState = InputState.Empty()
        #expect(
            ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: emptyState,
                featureEnabled: true,
                isEnglishMode: false
            ) == nil
        )

        let emptyInputting = InputState.Inputting(composingBuffer: "", cursorIndex: 0)
        #expect(
            ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: emptyInputting,
                featureEnabled: true,
                isEnglishMode: false
            ) == nil
        )
    }

    @Test("未按 Shift 的純 Enter 不觸發換行提前送出")
    func testPlainEnterDoesNotIntercept() {
        let state = InputState.Inputting(composingBuffer: "你好", cursorIndex: 2)
        let result = ShiftEnterNewlineHandler.composingTextToCommit(
            eventType: .keyDown,
            keyCode: returnKeyCode,
            charCode: 13,
            modifierFlags: [],
            state: state,
            featureEnabled: true,
            isEnglishMode: false
        )
        #expect(result == nil)
    }

    @Test("搭配 Command、Control、Option 或 Fn 的 Shift+Enter 不介入")
    func testOtherModifiersWithShiftEnterDoNotIntercept() {
        let state = InputState.Inputting(composingBuffer: "你好", cursorIndex: 2)
        let extraModifiers: [NSEvent.ModifierFlags] = [.command, .control, .option, .function]
        for extra in extraModifiers {
            let result = ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift, extra],
                state: state,
                featureEnabled: true,
                isEnglishMode: false
            )
            #expect(result == nil)
        }
    }

    @Test("非 keyDown 事件（如 keyUp 或 flagsChanged）不介入")
    func testNonKeyDownEventsDoNotIntercept() {
        let state = InputState.Inputting(composingBuffer: "你好", cursorIndex: 2)
        for eventType in [NSEvent.EventType.keyUp, .flagsChanged] {
            let result = ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: eventType,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: state,
                featureEnabled: true,
                isEnglishMode: false
            )
            #expect(result == nil)
        }
    }

    @Test("選字窗開啟與標記狀態時按 Shift+Enter 維持原行為不介入")
    func testCandidateAndMarkingStatesDoNotIntercept() {
        let candidate = InputState.Candidate(
            reading: "ㄋㄧˇ", value: "你", displayText: "你", rawValue: "你")
        let baseInputting = InputState.Inputting(composingBuffer: "你", cursorIndex: 1)

        let states: [InputState] = [
            InputState.ChoosingCandidate(
                composingBuffer: "你",
                cursorIndex: 1,
                candidates: [candidate],
                useVerticalMode: false
            ),
            InputState.AssociatedPhrases(
                previousState: baseInputting,
                prefixCursorIndex: 1,
                prefixReading: "ㄋㄧˇ",
                prefixValue: "你",
                selectedIndex: 0,
                candidates: [candidate],
                useVerticalMode: false,
                autoTriggered: false
            ),
            InputState.AssociatedPhrasesPlain(
                candidates: [candidate],
                useVerticalMode: false
            ),
            InputState.Number(number: "12", candidates: ["十二"]),
            InputState.SelectingFeature(),
            InputState.SelectingDateMacro(),
            InputState.Marking(
                composingBuffer: "你好",
                cursorIndex: 2,
                markerIndex: 0,
                readings: ["ㄋㄧˇ", "ㄏㄠˇ"]
            ),
        ]

        for state in states {
            let result = ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: state,
                featureEnabled: true,
                isEnglishMode: false
            )
            #expect(result == nil)
        }
    }

    @Test("偏好設定關閉或英文模式下不介入")
    func testDisabledOrEnglishModeDoesNotIntercept() {
        let state = InputState.Inputting(composingBuffer: "你好", cursorIndex: 2)
        #expect(
            ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: state,
                featureEnabled: false,
                isEnglishMode: false
            ) == nil
        )
        #expect(
            ShiftEnterNewlineHandler.composingTextToCommit(
                eventType: .keyDown,
                keyCode: returnKeyCode,
                charCode: 13,
                modifierFlags: [.shift],
                state: state,
                featureEnabled: true,
                isEnglishMode: true
            ) == nil
        )
    }

    @Test("空狀態時 KeyHandler 收到 Shift+Enter 會直接放行給應用程式")
    func testKeyHandlerPassesThroughShiftEnterWhenEmpty() {
        let handler = KeyHandler()
        var currentState: InputState = InputState.Empty()
        let input = KeyHandlerInput(
            inputText: "\r",
            keyCode: returnKeyCode,
            charCode: 13,
            flags: [.shift],
            isVerticalMode: false
        )
        let handled = handler.handle(input: input, state: currentState) { newState in
            currentState = newState
        } errorCallback: {
        }
        #expect(handled == false)
        #expect(currentState is InputState.Empty)
    }
}
