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

@Suite("Input Method Controller Event Tests")
@MainActor
struct InputMethodControllerEventTests {
    private static func mouseEvent(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }

    @Test("只處理按鍵、放開按鍵與修飾鍵事件")
    func testHandledEventTypes() {
        #expect(AttuneInputMethodController.handlesKeyEvent(of: .keyDown))
        #expect(AttuneInputMethodController.handlesKeyEvent(of: .keyUp))
        #expect(AttuneInputMethodController.handlesKeyEvent(of: .flagsChanged))
        #expect(!AttuneInputMethodController.handlesKeyEvent(of: .leftMouseUp))
        #expect(!AttuneInputMethodController.handlesKeyEvent(of: .scrollWheel))
    }

    @Test("收到滑鼠放開、拖曳、移動與捲動事件時交還給 App，不讀取按鍵字元")
    func testNonKeyEventsPassThrough() {
        let controller = AttuneInputMethodController(server: nil, delegate: nil, client: nil)!
        let types: [NSEvent.EventType] = [
            .leftMouseUp, .rightMouseUp, .otherMouseUp, .leftMouseDragged, .mouseMoved,
        ]
        for type in types {
            #expect(!controller.handle(Self.mouseEvent(type), client: nil))
        }
        let scroll = NSEvent(cgEvent: CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 3, wheel2: 0,
            wheel3: 0)!)!
        #expect(!controller.handle(scroll, client: nil))
    }
}
