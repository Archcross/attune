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

/// Holds the text. Dark glass gets a thin black wash, because white text over a
/// white page would otherwise be hard to read. Light glass needs none.
public final class GlassContentView: NSView {
    public static let textColor = NSColor(name: nil) { isDark($0) ? .white : NSColor(white: 0.1, alpha: 1) }

    var cornerRadius: CGFloat = 0 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    public required init?(coder: NSCoder) {
        nil
    }

    public override var wantsUpdateLayer: Bool { true }

    public override func updateLayer() {
        layer?.backgroundColor =
            Self.isDark(effectiveAppearance)
            ? CGColor(gray: 0, alpha: 0.15) : .clear
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

/// The translucent background of small floating windows: Liquid Glass on macOS 26 and
/// later, and the system's vibrant material on earlier versions.
public final class GlassBackdropView: NSView {
    /// Glass draws its hairline border just outside its bounds. The window must
    /// leave this much room on every side, or the border is cut off.
    public static let borderInset: CGFloat = {
        if #available(macOS 26.0, *) { return 1 }
        return 0
    }()

    /// Glass has a border of its own, while the earlier material needs a shadow.
    public static let needsWindowShadow = borderInset == 0

    private let contentView: GlassContentView
    private let effectView: NSView

    public var cornerRadius: CGFloat = 0 {
        didSet { updateCorners() }
    }

    public init(contentView: GlassContentView) {
        self.contentView = contentView
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            glassView.contentView = contentView
            effectView = glassView
        } else {
            let visualEffectView = NSVisualEffectView()
            visualEffectView.material = .popover
            visualEffectView.blendingMode = .behindWindow
            visualEffectView.state = .active
            visualEffectView.addSubview(contentView)
            effectView = visualEffectView
        }
        super.init(frame: .zero)
        addSubview(effectView)
    }

    public required init?(coder: NSCoder) {
        nil
    }

    public override func layout() {
        super.layout()
        effectView.frame = bounds.insetBy(dx: Self.borderInset, dy: Self.borderInset)
        contentView.frame = effectView.bounds
    }

    private func updateCorners() {
        contentView.cornerRadius = cornerRadius
        if #available(macOS 26.0, *), let glassView = effectView as? NSGlassEffectView {
            glassView.cornerRadius = cornerRadius
        } else if let visualEffectView = effectView as? NSVisualEffectView {
            // A mask image also gives the window shadow the rounded shape.
            let radius = cornerRadius
            let side = radius * 2 + 1
            let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            image.resizingMode = .stretch
            visualEffectView.maskImage = image
        }
    }
}
