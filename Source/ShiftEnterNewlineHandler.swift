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

/// 處理組字中按下 Shift+Enter 的判斷邏輯，讓第一行組字先送出再交給應用程式換行。
enum ShiftEnterNewlineHandler {
    private static let disallowedModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .function,
    ]

    /// 判斷事件參數是否為單純搭配 Shift 的 Enter / Return 按下事件。
    static func isShiftEnterKeyDown(
        eventType: NSEvent.EventType,
        keyCode: UInt16,
        charCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard eventType == .keyDown else {
            return false
        }

        let isReturnOrEnter =
            keyCode == UInt16(kVK_Return)
            || keyCode == UInt16(kVK_ANSI_KeypadEnter)
            || charCode == 13
        guard isReturnOrEnter else {
            return false
        }

        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.shift) else {
            return false
        }

        return flags.intersection(disallowedModifiers).isEmpty
    }

    /// 若目前處於一般組字狀態且滿足條件，回傳應先送出的組字區文字；否則回傳 `nil`。
    static func composingTextToCommit(
        eventType: NSEvent.EventType,
        keyCode: UInt16,
        charCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        state: InputState,
        featureEnabled: Bool,
        isEnglishMode: Bool
    ) -> String? {
        guard featureEnabled, !isEnglishMode else {
            return nil
        }

        guard isShiftEnterKeyDown(
            eventType: eventType,
            keyCode: keyCode,
            charCode: charCode,
            modifierFlags: modifierFlags
        ) else {
            return nil
        }

        // 僅於一般組字狀態（且組字區非空）介入；選字窗開啟、標記狀態與空緩衝皆維持原行為。
        guard let inputting = state as? InputState.Inputting,
            !inputting.composingBuffer.isEmpty
        else {
            return nil
        }

        return inputting.composingBuffer
    }

    /// 依 `NSEvent` 與目前輸入狀態判斷是否要先送出組字區文字。
    static func composingTextToCommit(
        event: NSEvent,
        state: InputState,
        featureEnabled: Bool,
        isEnglishMode: Bool
    ) -> String? {
        guard event.type == .keyDown else {
            return nil
        }

        let charCode: UInt16
        if let characters = event.characters, let firstUTF16 = characters.utf16.first {
            charCode = firstUTF16
        } else {
            charCode = 0
        }

        return composingTextToCommit(
            eventType: event.type,
            keyCode: event.keyCode,
            charCode: charCode,
            modifierFlags: event.modifierFlags,
            state: state,
            featureEnabled: featureEnabled,
            isEnglishMode: isEnglishMode
        )
    }
}
