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
import QuartzCore

/// AI 校正後要標示的文字。只標真正改掉的字，後面繼續打字時仍可對回原位置。
struct AICorrectionHighlight: Equatable, Sendable {
    let utf16Ranges: [NSRange]
    /// 從組字區開頭到最後一個標示字為止的文字。這段變了就代表原位置不可靠。
    private let prefix: String

    /// 比對校正前後的組字區。沒有新增或替換任何字時回傳 nil。
    init?(from original: String, to corrected: String) {
        let characters = Array(corrected)
        let changed = characters.difference(from: Array(original)).insertions.compactMap { change -> Int? in
            guard case .insert(let offset, _, _) = change else { return nil }
            return offset
        }
        guard let last = changed.max() else { return nil }

        let changedOffsets = Set(changed)
        var ranges: [NSRange] = []
        var location = 0
        for (offset, character) in characters.enumerated() {
            let length = String(character).utf16.count
            if changedOffsets.contains(offset) {
                if let previous = ranges.last, NSMaxRange(previous) == location {
                    ranges[ranges.count - 1].length += length
                } else {
                    ranges.append(NSRange(location: location, length: length))
                }
            }
            location += length
        }
        utf16Ranges = ranges
        prefix = String(characters[...last])
    }

    func matches(_ composingBuffer: String) -> Bool {
        composingBuffer.utf16.starts(with: prefix.utf16)
    }
}

/// 由宿主回報的字元矩形計算黃底位置。位置無法確定時不顯示，避免標到別的字。
enum AICorrectionHighlightLayout {
    /// 比例文字的單字寬度不會超過行高的這個倍數，超過代表宿主回報的是整段或整行。
    private static let maximumAdvanceRatio: CGFloat = 2.0
    private static let minimumReportedRatio: CGFloat = 0.3

    static func rects(
        for highlight: AICorrectionHighlight,
        in composingBuffer: String,
        usesVerticalText: Bool,
        frameProvider: (Int) -> NSRect?
    ) -> [NSRect] {
        var starts: [Int] = []
        var location = 0
        for character in composingBuffer {
            starts.append(location)
            location += String(character).utf16.count
        }
        let end = location

        var cache: [Int: NSRect?] = [:]
        func frame(_ index: Int) -> NSRect? {
            if let cached = cache[index] { return cached }
            let candidate = frameProvider(index)
            let value = AICorrectionWaveLayout.isValidFrame(candidate) ? candidate : nil
            cache[index] = .some(value)
            return value
        }

        var result: [NSRect] = []
        for range in highlight.utf16Ranges {
            var line: NSRect?
            for (offset, start) in starts.enumerated() where NSLocationInRange(start, range) {
                let next = offset + 1 < starts.count ? starts[offset + 1] : end
                guard let rect = characterRect(
                    current: frame(start),
                    previous: offset > 0 ? frame(starts[offset - 1]) : nil,
                    next: frame(next),
                    isLast: next == end,
                    usesVerticalText: usesVerticalText)
                else { continue }
                if let current = line, isSameLine(current, rect, usesVerticalText) {
                    line = current.union(rect)
                } else {
                    if let line { result.append(line) }
                    line = rect
                }
            }
            if let line { result.append(line) }
        }
        return result
    }

    /// 宿主回報的矩形常只有插入點寬度，因此優先用下一個字的起點推算這個字佔的範圍。
    private static func characterRect(
        current: NSRect?, previous: NSRect?, next: NSRect?, isLast: Bool, usesVerticalText: Bool
    ) -> NSRect? {
        guard let current else { return nil }
        let thickness = usesVerticalText ? current.width : current.height
        guard thickness > 0 else { return nil }

        func advance(from a: NSRect, to b: NSRect) -> CGFloat? {
            guard isSameLine(a, b, usesVerticalText) else { return nil }
            return usesVerticalText ? a.maxY - b.maxY : b.minX - a.minX
        }
        let previousAdvance = previous.flatMap { advance(from: $0, to: current) }
        let nextAdvance = next.flatMap { advance(from: current, to: $0) }
        // 終端機等宿主對每個位置都回報同一個游標，無法得知字在哪裡。
        if let previousAdvance, previousAdvance < 1 { return nil }
        if !isLast, let nextAdvance, nextAdvance < 1 { return nil }

        let reported = usesVerticalText ? current.height : current.width
        let length: CGFloat
        if let nextAdvance, nextAdvance >= 1 {
            length = nextAdvance
        } else if reported >= thickness * minimumReportedRatio {
            length = reported
        } else if let previousAdvance {
            length = previousAdvance
        } else {
            return nil
        }
        guard length <= thickness * maximumAdvanceRatio else { return nil }

        return usesVerticalText
            ? NSRect(x: current.minX, y: current.maxY - length, width: current.width, height: length)
            : NSRect(x: current.minX, y: current.minY, width: length, height: current.height)
    }

    private static func isSameLine(_ a: NSRect, _ b: NSRect, _ usesVerticalText: Bool) -> Bool {
        usesVerticalText
            ? AICorrectionWaveLayout.isSameColumn(a, b) : AICorrectionWaveLayout.isSameRow(a, b)
    }
}

/// 在校正後的文字上疊一層半透明黃底，停留 2 秒後淡出。
///
/// 組字中的文字由宿主 App 繪製，多數宿主會忽略底色屬性，因此和波浪底線一樣使用透明視窗。
@MainActor
final class AICorrectionHighlightController: NSWindowController {
    static let holdDuration: TimeInterval = 2.0
    static let fadeDuration: TimeInterval = 0.5
    private static let cornerRadius: CGFloat = 4.0
    /// 黃底蓋在字的上方，透明度要讓深色與淺色文字都維持清楚。
    private static let color = NSColor(
        srgbRed: 0xFF / 255, green: 0xC1 / 255, blue: 0x48 / 255, alpha: 0.36)

    private let shapeLayer = CAShapeLayer()
    private var fadeTask: Task<Void, Never>?

    var isVisible: Bool { window?.isVisible == true }

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 20, height: 20),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(Int(kCGPopUpMenuWindowLevel) - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        view.wantsLayer = true
        shapeLayer.fillColor = Self.color.cgColor
        view.layer?.addSublayer(shapeLayer)
        panel.contentView = view
        super.init(window: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 顯示黃底並開始計時。
    func show(rects: [NSRect]) {
        hide()
        guard place(rects: rects) else { return }
        window?.orderFront(nil)
        fadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.holdDuration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(Self.fadeDuration)
            self.shapeLayer.opacity = 0
            CATransaction.commit()
            try? await Task.sleep(nanoseconds: UInt64(Self.fadeDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.hide()
        }
    }

    /// 文字位置改變時跟著移動，不重新計時。
    func move(to rects: [NSRect]) {
        guard isVisible else { return }
        if !place(rects: rects) { hide() }
    }

    func hide() {
        fadeTask?.cancel()
        fadeTask = nil
        window?.orderOut(nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.removeAllAnimations()
        shapeLayer.opacity = 1
        CATransaction.commit()
    }

    private func place(rects: [NSRect]) -> Bool {
        guard let window, let first = rects.first else { return false }
        let frame = rects.dropFirst().reduce(first) { $0.union($1) }.integral
        guard frame.width > 0, frame.height > 0 else { return false }

        let path = CGMutablePath()
        for rect in rects {
            let local = rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let radius = min(Self.cornerRadius, local.width / 2, local.height / 2)
            path.addRoundedRect(in: local, cornerWidth: radius, cornerHeight: radius)
        }
        window.setFrame(frame, display: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.frame = CGRect(origin: .zero, size: frame.size)
        shapeLayer.path = path
        CATransaction.commit()
        return true
    }
}
