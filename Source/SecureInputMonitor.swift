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
import IOKit
import TooltipUI

/// 目前開著「安全輸入」的程式。安全輸入是 macOS 保護密碼欄位的機制，開啟時系統不會把按鍵交給第三方輸入法。
struct SecureInputHolder: Equatable {
    let processIdentifier: pid_t
    /// 一般 App 的名稱。系統元件或查不到名稱時為 nil。
    let appName: String?
}

/// 判斷安全輸入是否卡在別的程式，讓使用者在目前的 App 打不出中文。
struct SecureInputBlockDetector {
    /// 離開密碼欄位時，App 可能稍後才關閉安全輸入，先等一下再提示。
    static let appDelay: TimeInterval = 3
    /// 系統密碼視窗與常駐小工具不會成為最前面的 App，給足輸入密碼的時間。
    static let systemDelay: TimeInterval = 20

    private var holder: SecureInputHolder?
    private var heldSince: TimeInterval = 0

    /// 需要提示時回傳占用安全輸入的程式，否則回傳 nil。
    mutating func update(
        holder newHolder: SecureInputHolder?,
        frontmostProcessIdentifier: pid_t?,
        isAttuneSelected: Bool,
        isScreenLocked: Bool,
        now: TimeInterval
    ) -> SecureInputHolder? {
        guard let newHolder, isAttuneSelected, !isScreenLocked,
            // 最前面的 App 自己開著，通常就是使用者正在輸入密碼。
            newHolder.processIdentifier != frontmostProcessIdentifier
        else {
            holder = nil
            return nil
        }
        if holder != newHolder {
            holder = newHolder
            heldSince = now
        }
        let delay = newHolder.appName == nil ? Self.systemDelay : Self.appDelay
        return now - heldSince >= delay ? newHolder : nil
    }
}

/// 安全輸入卡住時提示使用者：右上角顯示原因與處理方式，選單列保留項目直到恢復。
@MainActor
final class SecureInputMonitor: NSObject {
    private static let checkInterval: TimeInterval = 2
    private static let tooltipDuration: TimeInterval = 10

    private var timer: Timer?
    private var detector = SecureInputBlockDetector()
    private var isAttuneSelected: Bool?
    private var blockingHolder: SecureInputHolder?
    private var statusItem: NSStatusItem?
    private let tooltipController = TooltipController()

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = Self.checkInterval / 2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func check() {
        let isSecureInputEnabled = IsSecureEventInputEnabled()
        // 安全輸入開啟時系統可能暫時換掉輸入法，所以沿用開啟前的選擇。
        if !isSecureInputEnabled || isAttuneSelected == nil {
            isAttuneSelected = Self.isAttuneCurrentInputSource()
        }

        let blocking = detector.update(
            holder: isSecureInputEnabled ? Self.currentHolder() : nil,
            frontmostProcessIdentifier: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            isAttuneSelected: isAttuneSelected == true,
            isScreenLocked: isSecureInputEnabled && Self.isScreenLocked(),
            now: ProcessInfo.processInfo.systemUptime)

        // 使用者回到占用的 App 處理時，提示留到時間到，方便照著做。
        if !isSecureInputEnabled {
            tooltipController.hide()
        }
        guard blocking != blockingHolder else { return }
        blockingHolder = blocking
        if let blocking {
            showStatusItem(for: blocking)
            showTooltip()
        } else {
            removeStatusItem()
        }
    }

    // MARK: - 顯示

    static func message(for holder: SecureInputHolder) -> String {
        guard let appName = holder.appName else {
            return NSLocalizedString(
                "Chinese input is paused because macOS password protection is still on.\nClose any open password window. If there is none, lock the screen and log in again.",
                comment: "")
        }
        return String(
            format: NSLocalizedString(
                "Chinese input is paused because “%1$@” still has password protection on.\nGo back to “%1$@” and click outside the password field. If that does not help, quit and reopen it.",
                comment: ""), appName)
    }

    @objc private func showTooltip() {
        guard let blockingHolder, let frame = NSScreen.main?.visibleFrame else { return }
        tooltipController.show(
            tooltip: Self.message(for: blockingHolder),
            at: NSPoint(x: frame.maxX, y: frame.maxY), autoHideAfter: Self.tooltipDuration)
    }

    private func showStatusItem(for holder: SecureInputHolder) {
        removeStatusItem()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = NSLocalizedString("Attune Paused", comment: "")
        item.button?.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        item.button?.imagePosition = .imageLeading
        item.button?.toolTip = Self.message(for: holder)

        let menu = NSMenu()
        if let appName = holder.appName {
            let title = String(
                format: NSLocalizedString("Switch to “%@”", comment: ""), appName)
            menu.addItem(
                withTitle: title, action: #selector(switchToHolder), keyEquivalent: ""
            ).target = self
        }
        menu.addItem(
            withTitle: NSLocalizedString("Show What to Do", comment: ""),
            action: #selector(showTooltip), keyEquivalent: ""
        ).target = self
        item.menu = menu
        statusItem = item
    }

    private func removeStatusItem() {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
    }

    @objc private func switchToHolder() {
        guard let blockingHolder,
            let url = NSRunningApplication(
                processIdentifier: blockingHolder.processIdentifier)?.bundleURL
        else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    // MARK: - 系統狀態

    private static func currentHolder() -> SecureInputHolder? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        let sessions = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]]
        guard let processIdentifier = holderProcessIdentifier(in: sessions ?? []) else {
            return nil
        }
        let app = NSRunningApplication(processIdentifier: processIdentifier)
        return SecureInputHolder(
            processIdentifier: processIdentifier,
            appName: app?.activationPolicy == .regular ? app?.localizedName : nil)
    }

    /// 同時登入多位使用者時，只看正在使用螢幕的那一位。
    nonisolated static func holderProcessIdentifier(in sessions: [[String: Any]]) -> pid_t? {
        let session = sessions.first { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
        return (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }

    private static func isScreenLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private static func isAttuneCurrentInputSource() -> Bool {
        InputModeStateManager.currentInputSourceBundleIdentifier() == Bundle.main.bundleIdentifier
    }
}
