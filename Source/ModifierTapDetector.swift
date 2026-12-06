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
import CoreGraphics

/// 偵測同一顆修飾鍵的短按與放開，並排除組合鍵與滑鼠操作。
final class ModifierTapDetector {
    enum Modifier {
        case shift, option

        var flag: NSEvent.ModifierFlags {
            self == .shift ? .shift : .option
        }

        func matches(keyCode: UInt16) -> Bool {
            switch self {
            case .shift:
                return [kVK_Shift, kVK_RightShift, 0].contains(Int(keyCode))
            case .option:
                return [kVK_Option, kVK_RightOption].contains(Int(keyCode))
            }
        }

        func matchesPress(_ downKeyCode: UInt16, release upKeyCode: UInt16) -> Bool {
            downKeyCode == upKeyCode || (self == .shift && (downKeyCode == 0 || upKeyCode == 0))
        }
    }

    static let defaultMaxTapDuration: TimeInterval = 0.5

    private static let monitoredPointerEvents: [CGEventType] = [
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .scrollWheel,
    ]

    private static let pointerDragEvents: [CGEventType] = [
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged,
    ]

    private static let shortcutModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
        .function,
    ]

    private let modifier: Modifier
    private let maxTapDuration: TimeInterval
    private let secondsSinceLastPointerEvent: () -> TimeInterval?

    private struct Press {
        let keyCode: UInt16
        let timestamp: TimeInterval
        let pointerAge: TimeInterval?
        let capsLock: Bool
    }

    private var press: Press?
    private var modifierIsDown = false

    init(
        modifier: Modifier,
        maxTapDuration: TimeInterval = ModifierTapDetector.defaultMaxTapDuration,
        secondsSinceLastPointerEvent: (() -> TimeInterval?)? = nil
    ) {
        self.modifier = modifier
        self.maxTapDuration = maxTapDuration
        self.secondsSinceLastPointerEvent =
            secondsSinceLastPointerEvent ?? {
                Self.defaultSecondsSinceLastPointerEvent(for: modifier)
            }
    }

    private static func defaultSecondsSinceLastPointerEvent(for modifier: Modifier) -> TimeInterval?
    {
        let events =
            modifier == .option
            ? monitoredPointerEvents + pointerDragEvents : monitoredPointerEvents
        var minimumAge: TimeInterval?
        for eventType in events {
            let age = CGEventSource.secondsSinceLastEventType(
                .combinedSessionState, eventType: eventType)
            guard age.isFinite, age >= 0 else {
                continue
            }
            if let currentMin = minimumAge {
                minimumAge = min(currentMin, age)
            } else {
                minimumAge = age
            }
        }
        return minimumAge
    }

    /// 只在完整短按放開時回傳 `true`，是否可開始則於按下時判斷。
    func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval,
        canBeginTap: @autoclosure () -> Bool = true
    ) -> Bool {
        let wasDown = modifierIsDown
        modifierIsDown = modifierFlags.contains(modifier.flag)
        guard modifier.matches(keyCode: keyCode) else {
            cancel()
            return false
        }

        let otherModifiers = Self.shortcutModifiers.subtracting(modifier.flag)
        let hasOtherModifiers = !modifierFlags.intersection(otherModifiers).isEmpty
        let hasCapsLock = modifierFlags.contains(.capsLock)

        if modifierIsDown {
            guard !hasOtherModifiers else {
                cancel()
                return false
            }

            if let press {
                if press.keyCode != keyCode || press.capsLock != hasCapsLock { cancel() }
            } else if modifier == .shift || !wasDown, canBeginTap() {
                // Option 維持按住時，即使建議出現或換新也不能開始另一次單擊。
                press = Press(
                    keyCode: keyCode, timestamp: timestamp,
                    pointerAge: secondsSinceLastPointerEvent(), capsLock: hasCapsLock)
            }
            return false
        }

        defer { cancel() }
        guard let press, modifier.matchesPress(press.keyCode, release: keyCode),
            !hasOtherModifiers, hasCapsLock == press.capsLock
        else { return false }

        let heldDuration = timestamp - press.timestamp
        guard heldDuration >= 0, heldDuration <= maxTapDuration else { return false }

        // 以同源兩次取樣比對滑鼠事件時間差，避免跨時鐘基準相減誤擋正常單擊。
        if let upAge = secondsSinceLastPointerEvent() {
            if let downAge = press.pointerAge, upAge < downAge {
                return false
            }
            if press.pointerAge == nil && upAge <= maxTapDuration {
                return false
            }
            if heldDuration > 0 && upAge <= heldDuration {
                return false
            }
        }

        return true
    }

    func cancel() {
        press = nil
    }

    func reset(modifierIsDown: Bool = false) {
        cancel()
        self.modifierIsDown = modifierIsDown
    }
}
