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

/// Detects standalone Shift key taps (left or right Shift pressed and released
/// without other keys, other modifiers, pointer actions, or long hold).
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
    private let currentSystemUptime: () -> TimeInterval

    private var pendingShiftDownTimestamp: TimeInterval?
    private var activeShiftKeyCode: UInt16?

    init(
        maxTapDuration: TimeInterval = ShiftModeToggleDetector.defaultMaxTapDuration,
        secondsSinceLastPointerEvent: @escaping () -> TimeInterval? =
            ShiftModeToggleDetector.defaultSecondsSinceLastPointerEvent,
        currentSystemUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.maxTapDuration = maxTapDuration
        self.secondsSinceLastPointerEvent = secondsSinceLastPointerEvent
        self.currentSystemUptime = currentSystemUptime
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

    /// Processes a `flagsChanged` event and returns `true` when a clean
    /// standalone Shift tap has completed on release.
    func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        timestamp: TimeInterval
    ) -> Bool {
        let isLeftShift = keyCode == UInt16(kVK_Shift)
        let isRightShift = keyCode == UInt16(kVK_RightShift)
        guard isLeftShift || isRightShift else {
            cancel()
            return false
        }

        let hasDisallowedModifiers = !modifierFlags.intersection(Self.disallowedModifiers).isEmpty
        if modifierFlags.contains(.shift) {
            if !hasDisallowedModifiers && pendingShiftDownTimestamp == nil {
                pendingShiftDownTimestamp = timestamp
                activeShiftKeyCode = keyCode
            } else {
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
        cancel()

        guard downKeyCode == keyCode, !hasDisallowedModifiers else {
            return false
        }

        let heldDuration = timestamp - downTimestamp
        guard heldDuration >= 0, heldDuration <= maxTapDuration else {
            return false
        }

        if let pointerAge = secondsSinceLastPointerEvent() {
            let elapsedSinceShiftDown = max(heldDuration, currentSystemUptime() - downTimestamp)
            if pointerAge <= elapsedSinceShiftDown {
                return false
            }
        }

        return true
    }

    func cancel() {
        pendingShiftDownTimestamp = nil
        activeShiftKeyCode = nil
    }

    func reset() {
        cancel()
    }
}
