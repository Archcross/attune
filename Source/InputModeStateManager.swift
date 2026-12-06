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

private final class InputSourceNotificationObserver {
    private let callback: () -> Void

    init(callback: @escaping () -> Void) {
        self.callback = callback
        let center = CFNotificationCenterGetDistributedCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let instance = Unmanaged<InputSourceNotificationObserver>.fromOpaque(observer)
                    .takeUnretainedValue()
                instance.callback()
            },
            kTISNotifySelectedKeyboardInputSourceChanged,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        let center = CFNotificationCenterGetDistributedCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveObserver(center, observer, nil, nil)
    }
}

/// Manages internal Chinese/English input mode state and resets back to Chinese
/// mode whenever the user switches to another system input source (e.g. via Caps Lock).
@MainActor
final class InputModeStateManager {
    static let shared = InputModeStateManager()

    private(set) var isEnglishMode: Bool = false
    private let ownBundleIdentifier: String
    private let isFeatureEnabled: () -> Bool
    private var notificationObserver: InputSourceNotificationObserver?

    var effectiveEnglishMode: Bool {
        isFeatureEnabled() && isEnglishMode
    }

    init(
        ownBundleIdentifier: String? = nil,
        observeSystemNotifications: Bool = true,
        isFeatureEnabled: @escaping () -> Bool = { Preferences.shiftKeyToggleChineseEnglishEnabled }
    ) {
        self.ownBundleIdentifier =
            ownBundleIdentifier
            ?? Bundle.main.bundleIdentifier
            ?? "com.archcross.inputmethod.Attune"
        self.isFeatureEnabled = isFeatureEnabled

        if observeSystemNotifications {
            notificationObserver = InputSourceNotificationObserver { [weak self] in
                Task { @MainActor [weak self] in
                    let currentBundleID = Self.currentInputSourceBundleIdentifier()
                    self?.handleSelectedInputSourceChanged(bundleID: currentBundleID)
                }
            }
        }
    }

    @discardableResult
    func toggleEnglishMode() -> Bool {
        guard isFeatureEnabled() else {
            isEnglishMode = false
            return false
        }
        isEnglishMode.toggle()
        return isEnglishMode
    }

    func setEnglishMode(_ enabled: Bool) {
        isEnglishMode = isFeatureEnabled() ? enabled : false
    }

    func resetToChineseMode() {
        isEnglishMode = false
    }

    func handleSelectedInputSourceChanged(bundleID: String?) {
        guard bundleID != ownBundleIdentifier else {
            return
        }
        resetToChineseMode()
    }

    private static func currentInputSourceBundleIdentifier() -> String? {
        let currentSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let ptr = TISGetInputSourceProperty(currentSource, kTISPropertyBundleID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}
