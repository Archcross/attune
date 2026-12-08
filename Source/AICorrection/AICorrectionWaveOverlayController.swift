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

/// 計算 AI 分析動態波浪底線的覆蓋矩形與版面配置。
enum AICorrectionWaveLayout {
    struct Placement: Equatable, Sendable {
        let frame: NSRect
        let usesVerticalText: Bool
        let isFallbackIndicator: Bool
    }

    static let bandThickness: CGFloat = 10.0
    static let minimumDirectSpan: CGFloat = 14.0
    static let fallbackLength: CGFloat = 36.0
    static let horizontalBottomOffset: CGFloat = 6.5
    static let verticalLeadingOffset: CGFloat = 1.5

    /// 依據待分析區段的 UTF-16 範圍與宿主回報的字元矩形計算波浪覆蓋層座標。
    static func resolvePlacement(
        utf16Range: NSRange,
        bufferUTF16Length: Int,
        usesVerticalText: Bool,
        screenVisibleFrame: NSRect?,
        frameProvider: (Int) -> NSRect?
    ) -> Placement? {
        guard bufferUTF16Length > 0, utf16Range.location != NSNotFound else {
            return nil
        }

        let startIndex = max(0, min(utf16Range.location, bufferUTF16Length - 1))
        let rawEndIndex =
            utf16Range.length > 0
            ? min(bufferUTF16Length - 1, max(startIndex, utf16Range.location + utf16Range.length - 1))
            : startIndex

        guard let (resolvedEndIndex, endRect) = resolveValidFrameBackward(
            from: rawEndIndex, lowerBound: 0, frameProvider: frameProvider)
        else {
            return nil
        }

        let clampedStartIndex = min(startIndex, resolvedEndIndex)
        let startRect = resolvedValidFrame(at: clampedStartIndex, frameProvider: frameProvider) ?? endRect

        var frame: NSRect
        let isFallbackIndicator: Bool

        if usesVerticalText {
            let colStartRect: NSRect
            if isSameColumn(startRect, endRect) || clampedStartIndex >= resolvedEndIndex {
                colStartRect = startRect
            } else {
                colStartRect = findSegmentBoundaryRect(
                    lowStart: clampedStartIndex,
                    highEnd: resolvedEndIndex,
                    referenceRect: endRect,
                    matchesLineOrColumn: isSameColumn,
                    frameProvider: frameProvider)
            }

            let minY = min(colStartRect.minY, endRect.minY)
            let maxY = max(colStartRect.maxY, endRect.maxY)
            let span = maxY - minY
            let sideX = max(colStartRect.maxX, endRect.maxX)

            if span >= minimumDirectSpan {
                frame = NSRect(
                    x: sideX - verticalLeadingOffset,
                    y: minY,
                    width: bandThickness,
                    height: span)
                isFallbackIndicator = false
            } else {
                frame = NSRect(
                    x: sideX - verticalLeadingOffset,
                    y: minY - 6.0,
                    width: bandThickness,
                    height: fallbackLength)
                isFallbackIndicator = true
            }
        } else {
            let lineStartRect: NSRect
            if isSameRow(startRect, endRect) || clampedStartIndex >= resolvedEndIndex {
                lineStartRect = startRect
            } else {
                lineStartRect = findSegmentBoundaryRect(
                    lowStart: clampedStartIndex,
                    highEnd: resolvedEndIndex,
                    referenceRect: endRect,
                    matchesLineOrColumn: isSameRow,
                    frameProvider: frameProvider)
            }

            let minX = min(lineStartRect.minX, endRect.minX)
            let maxX = max(lineStartRect.maxX, endRect.maxX)
            let span = maxX - minX
            let baselineY = min(lineStartRect.minY, endRect.minY)

            if span >= minimumDirectSpan {
                frame = NSRect(
                    x: minX,
                    y: baselineY - horizontalBottomOffset,
                    width: span,
                    height: bandThickness)
                isFallbackIndicator = false
            } else {
                frame = NSRect(
                    x: minX - (fallbackLength - 6.0),
                    y: baselineY - horizontalBottomOffset,
                    width: fallbackLength,
                    height: bandThickness)
                isFallbackIndicator = true
            }
        }

        if let screenVisibleFrame, screenVisibleFrame.width > 0, screenVisibleFrame.height > 0 {
            frame = clamp(frame: frame, to: screenVisibleFrame)
        }

        return Placement(
            frame: frame,
            usesVerticalText: usesVerticalText,
            isFallbackIndicator: isFallbackIndicator)
    }

    /// 在指定的文字矩形旁畫一段波浪，標出等待採納的建議要改哪裡。
    static func markPlacement(textRect: NSRect, usesVerticalText: Bool) -> Placement {
        Placement(
            frame: usesVerticalText
                ? NSRect(
                    x: textRect.maxX - verticalLeadingOffset, y: textRect.minY,
                    width: bandThickness, height: textRect.height)
                : NSRect(
                    x: textRect.minX, y: textRect.minY - horizontalBottomOffset,
                    width: textRect.width, height: bandThickness),
            usesVerticalText: usesVerticalText,
            isFallbackIndicator: false)
    }

    static func isValidFrame(_ rect: NSRect?) -> Bool {
        guard let rect else { return false }
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
            rect.size.width.isFinite, rect.size.height.isFinite
        else { return false }
        return rect != .zero && rect.origin != .zero && rect.size.width >= 0 && rect.size.height >= 0
    }

    private static func resolvedValidFrame(
        at index: Int,
        frameProvider: (Int) -> NSRect?
    ) -> NSRect? {
        let candidate = frameProvider(index)
        return isValidFrame(candidate) ? candidate : nil
    }

    private static func resolveValidFrameBackward(
        from startIndex: Int,
        lowerBound: Int,
        frameProvider: (Int) -> NSRect?
    ) -> (Int, NSRect)? {
        guard startIndex >= lowerBound else { return nil }
        for index in stride(from: startIndex, through: lowerBound, by: -1) {
            if let rect = resolvedValidFrame(at: index, frameProvider: frameProvider) {
                return (index, rect)
            }
        }
        return nil
    }

    static func isSameRow(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minY - b.minY) <= max(4.0, max(a.height, b.height) * 0.6)
    }

    static func isSameColumn(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minX - b.minX) <= max(4.0, max(a.width, b.width) * 0.6)
    }

    /// 以二分搜尋在跨行或跨欄區段內找出與尾端字元同一行／欄的最前緣字元矩形。
    private static func findSegmentBoundaryRect(
        lowStart: Int,
        highEnd: Int,
        referenceRect: NSRect,
        matchesLineOrColumn: (NSRect, NSRect) -> Bool,
        frameProvider: (Int) -> NSRect?
    ) -> NSRect {
        var low = lowStart
        var high = highEnd
        var bestRect = referenceRect

        while low <= high {
            let mid = low + (high - low) / 2
            guard let midRect = resolveValidFrameNearest(
                around: mid, minBound: low, maxBound: high, frameProvider: frameProvider)
            else {
                break
            }
            if matchesLineOrColumn(midRect.1, referenceRect) {
                bestRect = midRect.1
                high = midRect.0 - 1
            } else {
                low = max(mid + 1, midRect.0 + 1)
            }
        }
        return bestRect
    }

    private static func resolveValidFrameNearest(
        around target: Int,
        minBound: Int,
        maxBound: Int,
        frameProvider: (Int) -> NSRect?
    ) -> (Int, NSRect)? {
        if let direct = resolvedValidFrame(at: target, frameProvider: frameProvider) {
            return (target, direct)
        }
        let maxRadius = max(target - minBound, maxBound - target)
        guard maxRadius > 0 else { return nil }
        for offset in 1...maxRadius {
            let right = target + offset
            if right <= maxBound, let rect = resolvedValidFrame(at: right, frameProvider: frameProvider) {
                return (right, rect)
            }
            let left = target - offset
            if left >= minBound, let rect = resolvedValidFrame(at: left, frameProvider: frameProvider) {
                return (left, rect)
            }
        }
        return nil
    }

    private static func clamp(frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        var adjusted = frame
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - adjusted.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - adjusted.height)
        adjusted.origin.x = min(max(adjusted.origin.x, visibleFrame.minX), maxX)
        adjusted.origin.y = min(max(adjusted.origin.y, visibleFrame.minY), maxY)
        return adjusted
    }
}

/// 以純 GPU Core Animation 繪製持續蠕動的正弦波底線視圖。
final class AICorrectionWaveView: NSView {
    static let wavelength: CGFloat = 12.0
    static let amplitude: CGFloat = 2.0
    static let strokeWidth: CGFloat = 2.2
    private static let phaseAnimationKey = "AICorrectionWavePhaseAnimation"
    private static let shimmerAnimationKey = "AICorrectionWaveShimmerAnimation"

    private let gradientLayer = CAGradientLayer()
    private let waveMaskContainer = CALayer()
    private let waveShapeLayer = CAShapeLayer()
    private var currentUsesVerticalText = false
    private var isAnimating = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setupLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let backing = CALayer()
        backing.masksToBounds = true
        return backing
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyGradientColors()
    }

    /// 建立長度為可視區間加上一個波長的連續正弦波路徑，供無縫循環平移。
    static func makeWavePath(
        size: CGSize,
        usesVerticalText: Bool,
        wavelength: CGFloat = AICorrectionWaveView.wavelength,
        amplitude: CGFloat = AICorrectionWaveView.amplitude
    ) -> CGPath {
        let path = CGMutablePath()
        let mainLength = usesVerticalText ? size.height : size.width
        guard mainLength > 0, size.width > 0, size.height > 0, wavelength > 0 else {
            return path
        }

        let totalLength = mainLength + wavelength
        let step: CGFloat = 1.5
        let twoPiOverWavelength = (2.0 * CGFloat.pi) / wavelength

        if usesVerticalText {
            let midX = size.width / 2.0
            path.move(to: CGPoint(x: midX, y: 0))
            var y: CGFloat = step
            while y < totalLength {
                let x = midX + amplitude * sin(y * twoPiOverWavelength)
                path.addLine(to: CGPoint(x: x, y: y))
                y += step
            }
            let endX = midX + amplitude * sin(totalLength * twoPiOverWavelength)
            path.addLine(to: CGPoint(x: endX, y: totalLength))
        } else {
            let midY = size.height / 2.0
            path.move(to: CGPoint(x: 0, y: midY))
            var x: CGFloat = step
            while x < totalLength {
                let y = midY + amplitude * sin(x * twoPiOverWavelength)
                path.addLine(to: CGPoint(x: x, y: y))
                x += step
            }
            let endY = midY + amplitude * sin(totalLength * twoPiOverWavelength)
            path.addLine(to: CGPoint(x: totalLength, y: endY))
        }

        return path
    }

    func configure(usesVerticalText: Bool, animate: Bool) {
        currentUsesVerticalText = usesVerticalText
        let localBounds = CGRect(origin: .zero, size: bounds.size)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = localBounds
        waveMaskContainer.frame = localBounds
        waveShapeLayer.frame = localBounds
        waveShapeLayer.transform = CATransform3DIdentity
        waveShapeLayer.path = Self.makeWavePath(size: bounds.size, usesVerticalText: usesVerticalText)
        if usesVerticalText {
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
            gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        } else {
            gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        }
        applyGradientColors()
        CATransaction.commit()

        let shouldAnimate = animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            startAnimations(usesVerticalText: usesVerticalText)
        } else {
            stopAnimation()
        }
    }

    func stopAnimation() {
        isAnimating = false
        waveShapeLayer.removeAllAnimations()
        gradientLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waveShapeLayer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    private func setupLayers() {
        waveShapeLayer.fillColor = nil
        waveShapeLayer.strokeColor = NSColor.white.cgColor
        waveShapeLayer.lineWidth = Self.strokeWidth
        waveShapeLayer.lineCap = .round
        waveShapeLayer.lineJoin = .round

        waveMaskContainer.masksToBounds = true
        waveMaskContainer.addSublayer(waveShapeLayer)

        gradientLayer.locations = [0.0, 0.08, 0.28, 0.42, 0.56, 0.92, 1.0]
        gradientLayer.mask = waveMaskContainer
        layer?.addSublayer(gradientLayer)
        applyGradientColors()
    }

    private func applyGradientColors() {
        // ArchCross 品牌色，與選單列圖示相同。深藍在深色背景上看不見，改用同色系的淺藍。
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let baseColor =
            isDark
            ? NSColor(srgbRed: 0x7F / 255, green: 0xB2 / 255, blue: 0xDC / 255, alpha: 1)
            : NSColor(srgbRed: 0x15 / 255, green: 0x3B / 255, blue: 0x5B / 255, alpha: 1)
        let highlightColor = NSColor(
            srgbRed: 0xFF / 255, green: 0xC1 / 255, blue: 0x48 / 255, alpha: 1)

        let clear = baseColor.withAlphaComponent(0.0).cgColor
        let colors: [CGColor] = [
            clear,
            baseColor.withAlphaComponent(0.92).cgColor,
            baseColor.cgColor,
            highlightColor.cgColor,
            baseColor.cgColor,
            baseColor.withAlphaComponent(0.92).cgColor,
            clear,
        ]

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = colors
        CATransaction.commit()
    }

    private func startAnimations(usesVerticalText: Bool) {
        waveShapeLayer.removeAllAnimations()
        gradientLayer.removeAllAnimations()
        isAnimating = true

        let phase = CABasicAnimation(
            keyPath: usesVerticalText ? "transform.translation.y" : "transform.translation.x")
        if usesVerticalText {
            phase.fromValue = 0.0
            phase.toValue = -Self.wavelength
        } else {
            phase.fromValue = -Self.wavelength
            phase.toValue = 0.0
        }
        phase.duration = 0.52
        phase.repeatCount = .infinity
        phase.isRemovedOnCompletion = false
        phase.timingFunction = CAMediaTimingFunction(name: .linear)
        waveShapeLayer.add(phase, forKey: Self.phaseAnimationKey)

        let shimmer = CABasicAnimation(keyPath: "locations")
        shimmer.fromValue = [0.0, 0.08, 0.24, 0.38, 0.52, 0.92, 1.0]
        shimmer.toValue = [0.0, 0.08, 0.48, 0.62, 0.76, 0.92, 1.0]
        shimmer.duration = 1.1
        shimmer.autoreverses = true
        shimmer.repeatCount = .infinity
        shimmer.isRemovedOnCompletion = false
        shimmer.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        gradientLayer.add(shimmer, forKey: Self.shimmerAnimationKey)
    }
}

/// 顯示於組字區下方的透明波浪底線視窗。檢查中會動，標示建議時靜止。
@MainActor
final class AICorrectionWaveOverlayController: NSWindowController {
    private let waveView: AICorrectionWaveView
    private let animates: Bool
    private var currentPlacement: AICorrectionWaveLayout.Placement?

    var isVisible: Bool {
        window?.isVisible == true
    }

    init(animates: Bool = true) {
        self.animates = animates
        let initialFrame = NSRect(x: 0.0, y: 0.0, width: 36.0, height: AICorrectionWaveLayout.bandThickness)
        let panel = NSPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(Int(kCGPopUpMenuWindowLevel))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let view = AICorrectionWaveView(frame: NSRect(origin: .zero, size: initialFrame.size))
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        self.waveView = view

        super.init(window: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(placement: AICorrectionWaveLayout.Placement) {
        guard let window,
            placement.frame.width > 0, placement.frame.height > 0,
            placement.frame.origin.x.isFinite, placement.frame.origin.y.isFinite,
            placement.frame.size.width.isFinite, placement.frame.size.height.isFinite
        else {
            hide()
            return
        }

        if window.isVisible,
            let currentPlacement,
            currentPlacement.frame.size == placement.frame.size,
            currentPlacement.usesVerticalText == placement.usesVerticalText
        {
            window.setFrameOrigin(placement.frame.origin)
            self.currentPlacement = placement
            return
        }

        window.setFrame(placement.frame, display: false)
        waveView.frame = NSRect(origin: .zero, size: placement.frame.size)
        waveView.configure(usesVerticalText: placement.usesVerticalText, animate: animates)
        window.orderFront(nil)
        currentPlacement = placement
    }

    func hide() {
        currentPlacement = nil
        waveView.stopAnimation()
        window?.orderOut(nil)
    }
}
