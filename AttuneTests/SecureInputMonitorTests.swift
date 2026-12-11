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

import Cocoa
import Testing

@testable import Attune

@Suite("Secure Input Monitor Tests")
struct SecureInputMonitorTests {
    private let chrome = SecureInputHolder(processIdentifier: 100, appName: "Chrome")
    private let system = SecureInputHolder(processIdentifier: 200, appName: nil)

    private func update(
        _ detector: inout SecureInputBlockDetector, _ holder: SecureInputHolder?, front: pid_t = 1,
        selected: Bool = true, locked: Bool = false, at now: TimeInterval
    ) -> SecureInputHolder? {
        detector.update(
            holder: holder, frontmostProcessIdentifier: front, isAttuneSelected: selected,
            isScreenLocked: locked, now: now)
    }

    @Test("背景 App 占用超過 3 秒才提示，放開後立即收起")
    func testBackgroundAppBlocks() {
        var detector = SecureInputBlockDetector()
        #expect(update(&detector, chrome, at: 10) == nil)
        #expect(update(&detector, chrome, at: 12) == nil)
        #expect(update(&detector, chrome, at: 13) == chrome)
        #expect(update(&detector, nil, at: 14) == nil)
        #expect(update(&detector, chrome, at: 15) == nil)
    }

    @Test("在最前面的 App 輸入密碼時不提示，離開後重新計時")
    func testFrontmostAppDoesNotBlock() {
        var detector = SecureInputBlockDetector()
        #expect(update(&detector, chrome, front: 100, at: 0) == nil)
        #expect(update(&detector, chrome, front: 100, at: 60) == nil)
        #expect(update(&detector, chrome, at: 61) == nil)
        #expect(update(&detector, chrome, at: 64) == chrome)
    }

    @Test("沒有選用知音或螢幕鎖定時不提示")
    func testIrrelevantSituations() {
        var detector = SecureInputBlockDetector()
        _ = update(&detector, chrome, selected: false, at: 0)
        #expect(update(&detector, chrome, selected: false, at: 60) == nil)
        _ = update(&detector, system, locked: true, at: 61)
        #expect(update(&detector, system, locked: true, at: 120) == nil)
    }

    @Test("系統密碼視窗等 20 秒才提示")
    func testSystemHolderWaitsLonger() {
        var detector = SecureInputBlockDetector()
        #expect(update(&detector, system, at: 0) == nil)
        #expect(update(&detector, system, at: 19) == nil)
        #expect(update(&detector, system, at: 20) == system)
    }

    @Test("占用的程式換人時重新計時")
    func testHolderChangeRestartsDelay() {
        var detector = SecureInputBlockDetector()
        _ = update(&detector, chrome, at: 0)
        let other = SecureInputHolder(processIdentifier: 101, appName: "Safari")
        #expect(update(&detector, other, at: 5) == nil)
        #expect(update(&detector, other, at: 8) == other)
    }

    @Test("只讀正在使用螢幕的那個登入階段")
    func testHolderProcessIdentifier() {
        let background: [String: Any] = [
            "kCGSSessionOnConsoleKey": false, "kCGSSessionSecureInputPID": 5,
        ]
        let active: [String: Any] = [
            "kCGSSessionOnConsoleKey": true, "kCGSSessionSecureInputPID": 2418,
        ]
        let idle: [String: Any] = ["kCGSSessionOnConsoleKey": true]
        #expect(SecureInputMonitor.holderProcessIdentifier(in: [background, active]) == 2418)
        #expect(SecureInputMonitor.holderProcessIdentifier(in: [background, idle]) == nil)
        #expect(SecureInputMonitor.holderProcessIdentifier(in: []) == nil)
    }

    @MainActor
    @Test("提示寫出是哪個 App")
    func testMessageNamesApp() {
        let message = SecureInputMonitor.message(for: chrome)
        #expect(message.components(separatedBy: "Chrome").count == 3)
        #expect(!message.contains("%"))
        #expect(SecureInputMonitor.message(for: system) != message)
    }
}
