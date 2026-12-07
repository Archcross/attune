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
import TooltipUI

private protocol NotifierWindowDelegate: AnyObject {
    func windowDidBecomeClicked(_ window: NotifierWindow)
}

private class NotifierWindow: NSWindow {
    weak var clickDelegate: NotifierWindowDelegate?

    override func mouseDown(with event: NSEvent) {
        clickDelegate?.windowDidBecomeClicked(self)
    }
}

public class NotifierController: NSWindowController, NotifierWindowDelegate {
    private static let padding = NSSize(width: 18, height: 14)
    private static let minimumSize = NSSize(width: 160, height: 44)
    private static let maximumTextWidth: CGFloat = 300
    private static let cornerRadius: CGFloat = 16
    private static let screenMargin: CGFloat = 10

    private let messageTextField: NSTextField
    private let backdropView: GlassBackdropView

    private var message: String = "" {
        didSet {
            messageTextField.stringValue = message
            adjustSize()
        }
    }
    private var shouldStay: Bool = false
    private var waitTimer: Timer?
    private var fadeTimer: Timer?

    private static var instanceCount = 0
    private static var lastLocation = NSPoint.zero

    @objc public static func notify(message: String, stay: Bool = false) {
        let controller = NotifierController()
        controller.message = message
        controller.shouldStay = stay
        controller.show()
    }

    private static func increaseInstanceCount() {
        instanceCount += 1
    }

    private static func decreaseInstanceCount() {
        instanceCount -= 1
        if instanceCount < 0 {
            instanceCount = 0
        }
    }

    private init() {
        let panel = NotifierWindow(
            contentRect: NSRect(origin: .zero, size: Self.minimumSize),
            styleMask: [.borderless], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(Int(kCGPopUpMenuWindowLevel))
        panel.hasShadow = GlassBackdropView.needsWindowShadow
        panel.isOpaque = false
        panel.backgroundColor = .clear

        messageTextField = NSTextField(wrappingLabelWithString: "")
        messageTextField.isSelectable = false
        messageTextField.alignment = .center
        messageTextField.textColor = GlassContentView.textColor
        messageTextField.font = .systemFont(ofSize: 14)

        let container = GlassContentView()
        container.addSubview(messageTextField)
        backdropView = GlassBackdropView(contentView: container)
        backdropView.cornerRadius = Self.cornerRadius
        panel.contentView = backdropView

        super.init(window: panel)

        panel.clickDelegate = self
    }

    /// Fits the window to the message, anchored to the top right of the screen.
    private func adjustSize() {
        let limit = NSRect(
            x: 0, y: 0, width: Self.maximumTextWidth, height: .greatestFiniteMagnitude)
        let fitting = messageTextField.cell?.cellSize(forBounds: limit) ?? .zero
        let textSize = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
        let size = NSSize(
            width: max(textSize.width + Self.padding.width * 2, Self.minimumSize.width),
            height: max(textSize.height + Self.padding.height * 2, Self.minimumSize.height))
        let screenRect = NSScreen.main?.visibleFrame ?? .zero
        let inset = GlassBackdropView.borderInset

        window?.setFrame(
            NSRect(
                x: screenRect.maxX - size.width - Self.screenMargin,
                y: screenRect.maxY - size.height - Self.screenMargin,
                width: size.width, height: size.height
            ).insetBy(dx: -inset, dy: -inset),
            display: false)
        messageTextField.frame = NSRect(
            x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2,
            width: textSize.width, height: textSize.height)
        backdropView.layoutSubtreeIfNeeded()
        window?.invalidateShadow()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func show() {
        func setStartLocation() {
            if NotifierController.instanceCount == 0 {
                return
            }
            let lastLocation = NotifierController.lastLocation
            let screenRect = NSScreen.main?.visibleFrame ?? NSRect.zero
            var windowRect = self.window?.frame ?? NSRect.zero
            windowRect.origin.y = lastLocation.y - 10 - windowRect.height

            if windowRect.origin.y < screenRect.minY {
                return
            }

            self.window?.setFrame(windowRect, display: true)
        }

        func moveIn() {
            let afterRect = self.window?.frame ?? NSRect.zero
            NotifierController.lastLocation = afterRect.origin
            var beforeRect = afterRect
            beforeRect.origin.y += 10
            window?.setFrame(beforeRect, display: true)
            window?.orderFront(self)
            window?.setFrame(afterRect, display: true, animate: true)
        }

        setStartLocation()
        moveIn()
        NotifierController.increaseInstanceCount()
        waitTimer = Timer.scheduledTimer(timeInterval: shouldStay ? 5 : 1, target: self, selector: #selector(fadeOut), userInfo: nil, repeats: false)
    }

    @objc private func doFadeOut(_ timer: Timer) {
        let opacity = self.window?.alphaValue ?? 0
        if opacity <= 0 {
            self.close()
        } else {
            self.window?.alphaValue = opacity - 0.2
        }
    }

    @objc private func fadeOut() {
        waitTimer?.invalidate()
        waitTimer = nil
        NotifierController.decreaseInstanceCount()
        fadeTimer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(doFadeOut(_:)), userInfo: nil, repeats: true)
    }

    public override func close() {
        waitTimer?.invalidate()
        waitTimer = nil
        fadeTimer?.invalidate()
        fadeTimer = nil
        super.close()
    }

    fileprivate func windowDidBecomeClicked(_ window: NotifierWindow) {
        self.fadeOut()
    }
}
