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

/// 偵測單獨按下並放開左右 Shift 鍵的行為（期間無其他按鍵、修飾鍵、滑鼠點擊或滾輪操作，且按住未超時）。
final class ShiftModeToggleDetector {
    static let defaultMaxTapDuration: TimeInterval = 0.5

    private static let monitoredPointerEvents: [CGEventType] = [
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .scrollWheel,
    ]

    private static let disallowedModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .function,
    ]

    let maxTapDuration: TimeInterval
    private let secondsSinceLastPointerEvent: () -> TimeInterval?

    private var pendingShiftDownTimestamp: TimeInterval?
    private var activeShiftKeyCode: UInt16?
    private var pointerAgeAtShiftDown: TimeInterval?
    private var capsLockAtShiftDown: Bool = false

    init(
        maxTapDuration: TimeInterval = ShiftModeToggleDetector.defaultMaxTapDuration,
        secondsSinceLastPointerEvent: @escaping () -> TimeInterval? =
            ShiftModeToggleDetector.defaultSecondsSinceLastPointerEvent
    ) {
        self.maxTapDuration = maxTapDuration
        self.secondsSinceLastPointerEvent = secondsSinceLastPointerEvent
    }

    static func defaultSecondsSinceLastPointerEvent() -> TimeInterval? {
        var minimumAge: TimeInterval?
        for eventType in monitoredPointerEvents {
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

    /// 處理 `flagsChanged` 事件，當完成一次乾淨的 Shift 單擊放開時回傳 `true`。
    func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval
    ) -> Bool {
        let isLeftShift = keyCode == UInt16(kVK_Shift)
        let isRightShift = keyCode == UInt16(kVK_RightShift)
        let isSyntheticKeyCode = keyCode == 0
        guard isLeftShift || isRightShift || isSyntheticKeyCode else {
            cancel()
            return false
        }

        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasDisallowedModifiers = !flags.intersection(Self.disallowedModifiers).isEmpty
        let hasCapsLock = flags.contains(.capsLock)

        if flags.contains(.shift) {
            guard !hasDisallowedModifiers else {
                cancel()
                return false
            }

            if pendingShiftDownTimestamp == nil {
                pendingShiftDownTimestamp = timestamp
                activeShiftKeyCode = keyCode
                pointerAgeAtShiftDown = secondsSinceLastPointerEvent()
                capsLockAtShiftDown = hasCapsLock
            } else if activeShiftKeyCode != keyCode || capsLockAtShiftDown != hasCapsLock {
                // 切換成另一顆 Shift 或 Caps Lock 狀態改變時，視為組合操作並取消等待。
                cancel()
            }
            return false
        }

        guard let downTimestamp = pendingShiftDownTimestamp,
            let downKeyCode = activeShiftKeyCode
        else {
            cancel()
            return false
        }
        let downPointerAge = pointerAgeAtShiftDown
        let downCapsLock = capsLockAtShiftDown
        cancel()

        let keyCodeMatches = downKeyCode == keyCode || downKeyCode == 0 || keyCode == 0
        guard keyCodeMatches, !hasDisallowedModifiers, hasCapsLock == downCapsLock else {
            return false
        }

        let heldDuration = timestamp - downTimestamp
        guard heldDuration >= 0, heldDuration <= maxTapDuration else {
            return false
        }

        // 以同源兩次取樣比對滑鼠點擊與滾輪事件時間差，避免跨時鐘基準相減誤擋正常單擊。
        let pointerAgeAtUp = secondsSinceLastPointerEvent()
        if let upAge = pointerAgeAtUp {
            if let downAge = downPointerAge, upAge < downAge {
                return false
            }
            if downPointerAge == nil && upAge <= maxTapDuration {
                return false
            }
            if heldDuration > 0 && upAge <= heldDuration {
                return false
            }
        }

        return true
    }

    func cancel() {
        pendingShiftDownTimestamp = nil
        activeShiftKeyCode = nil
        pointerAgeAtShiftDown = nil
        capsLockAtShiftDown = false
    }

    func reset() {
        cancel()
    }
}
