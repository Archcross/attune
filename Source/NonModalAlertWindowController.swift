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

@objc protocol NonModalAlertWindowControllerDelegate: AnyObject {
    func nonModalAlertWindowControllerDidConfirm(_ controller: NonModalAlertWindowController)
    func nonModalAlertWindowControllerDidCancel(_ controller: NonModalAlertWindowController)
}

/// Shows the system alert without running a modal session, which would block
/// the apps that are typing with the input method.
class NonModalAlertWindowController: NSObject {
    @objc(sharedInstance)
    static let shared = NonModalAlertWindowController()

    private weak var delegate: NonModalAlertWindowControllerDelegate?
    private var alert: NSAlert?

    func show(
        title: String, content: String, confirmButtonTitle: String, cancelButtonTitle: String?,
        delegate: NonModalAlertWindowControllerDelegate?, takesFocus: Bool = true
    ) {
        if alert != nil {
            cancel(nil)
        }

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = content

        let confirmButton = alert.addButton(withTitle: confirmButtonTitle)
        confirmButton.target = self
        confirmButton.action = #selector(confirm(_:))

        if let cancelButtonTitle {
            let cancelButton = alert.addButton(withTitle: cancelButtonTitle)
            cancelButton.target = self
            cancelButton.action = #selector(cancel(_:))
            cancelButton.keyEquivalent = "\u{1b}"
        }

        self.alert = alert
        self.delegate = delegate
        alert.layout()
        alert.window.level = NSWindow.Level(Int(CGShieldingWindowLevel()) + 1)
        alert.window.center()
        if takesFocus {
            alert.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            alert.window.orderFrontRegardless()
        }
    }

    @objc private func confirm(_ sender: Any?) {
        let delegate = dismiss()
        delegate?.nonModalAlertWindowControllerDidConfirm(self)
    }

    @objc private func cancel(_ sender: Any?) {
        let delegate = dismiss()
        delegate?.nonModalAlertWindowControllerDidCancel(self)
    }

    private func dismiss() -> NonModalAlertWindowControllerDelegate? {
        alert?.window.orderOut(nil)
        alert = nil
        defer { delegate = nil }
        return delegate
    }
}
