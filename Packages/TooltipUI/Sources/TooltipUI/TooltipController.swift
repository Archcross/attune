// Copyright (c) 2022 and onwards The McBopomofo Authors.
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

/// The window controller for showing tooltops.
public class TooltipController: NSWindowController {
    private static let padding = NSSize(width: 13, height: 5)
    private static let maximumTextWidth: CGFloat = 440
    private static let maximumCornerRadius: CGFloat = 14

    private let messageTextField: NSTextField
    private let backdropView: GlassBackdropView
    private var autoHideTimer: Timer?
    private var tooltip: String = "" {
        didSet {
            messageTextField.stringValue = tooltip
            adjustSize()
        }
    }

    /// Creates a new instance.
    public init() {
        let contentRect = NSRect(x: 128.0, y: 128.0, width: 300.0, height: 20.0)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        let panel = NSPanel(
            contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
        panel.level = NSWindow.Level(Int(kCGPopUpMenuWindowLevel) + 1)
        panel.hasShadow = GlassBackdropView.needsWindowShadow

        panel.isOpaque = false
        panel.backgroundColor = .clear

        messageTextField = NSTextField(wrappingLabelWithString: "")
        messageTextField.isSelectable = false
        messageTextField.textColor = GlassContentView.textColor
        messageTextField.font = .systemFont(ofSize: 14)

        let container = GlassContentView()
        container.addSubview(messageTextField)
        backdropView = GlassBackdropView(contentView: container)
        panel.contentView = backdropView

        super.init(window: panel)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Present the tooltip window with a given text and a location.
    ///
    /// - Parameters:
    ///   - tooltip: The text to display.
    ///   - point: The origin of the window.
    @objc(showTooltip:atPoint:)
    public func show(tooltip: String, at point: NSPoint) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        self.tooltip = tooltip
        window?.orderFront(nil)
        set(windowLocation: point)
    }

    /// Present the tooltip window with a given text at a location and auto-hide it after a delay.
    ///
    /// - Parameters:
    ///   - tooltip: The text to display.
    ///   - point: The origin of the window.
    ///   - duration: Seconds before automatically hiding the tooltip.
    @objc(showTooltip:atPoint:autoHideAfter:)
    public func show(tooltip: String, at point: NSPoint, autoHideAfter duration: TimeInterval) {
        show(tooltip: tooltip, at: point)
        guard duration > 0 else {
            return
        }
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.hide()
        }
    }

    /// Hide the tooltip window.
    @objc
    public func hide() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        window?.orderOut(nil)
    }

    /// Set the location of the tooltip window.
    ///
    /// - Parameter windowTopLeftPoint: The givin origin.
    private func set(windowLocation windowTopLeftPoint: NSPoint) {

        var adjustedPoint = windowTopLeftPoint
        adjustedPoint.y -= 5

        var screenFrame = NSScreen.main?.visibleFrame ?? NSRect.zero
        for screen in NSScreen.screens {
            let frame = screen.visibleFrame
            if windowTopLeftPoint.x >= frame.minX && windowTopLeftPoint.x <= frame.maxX
                && windowTopLeftPoint.y >= frame.minY && windowTopLeftPoint.y <= frame.maxY
            {
                screenFrame = frame
                break
            }
        }

        let windowSize = window?.frame.size ?? NSSize.zero

        // bottom beneath the screen?
        if adjustedPoint.y - windowSize.height < screenFrame.minY {
            adjustedPoint.y = screenFrame.minY + windowSize.height
        }

        // top over the screen?
        if adjustedPoint.y >= screenFrame.maxY {
            adjustedPoint.y = screenFrame.maxY - 1.0
        }

        // right
        if adjustedPoint.x + windowSize.width >= screenFrame.maxX {
            adjustedPoint.x = screenFrame.maxX - windowSize.width
        }

        // left
        if adjustedPoint.x < screenFrame.minX {
            adjustedPoint.x = screenFrame.minX
        }

        window?.setFrameTopLeftPoint(adjustedPoint)

    }

    private func adjustSize() {
        let limit = NSRect(
            x: 0, y: 0, width: Self.maximumTextWidth, height: .greatestFiniteMagnitude)
        let fitting = messageTextField.cell?.cellSize(forBounds: limit) ?? .zero
        let textSize = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
        let height = textSize.height + Self.padding.height * 2
        let width = textSize.width + Self.padding.width * 2
        let inset = GlassBackdropView.borderInset

        window?.setContentSize(NSSize(width: width + inset * 2, height: height + inset * 2))
        backdropView.cornerRadius = min(height / 2, Self.maximumCornerRadius)
        messageTextField.frame = NSRect(
            x: Self.padding.width, y: Self.padding.height,
            width: textSize.width, height: textSize.height)
        backdropView.layoutSubtreeIfNeeded()
        window?.invalidateShadow()
    }

}
