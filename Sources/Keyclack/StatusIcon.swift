// Menu-bar icons. Rendered once at launch and reused, so switching state
// never allocates new images.
//
// The SF Symbols set on macOS 13+ has "keyboard" but no badged-exclamation
// or slashed variant, so those two are composited from "keyboard" here. All
// three are template images: the menu bar tints them for light/dark mode and
// for the highlighted state.

import AppKit

enum StatusIcon {
    case normal
    case attention   // Input Monitoring missing or audio output failed
    case disabled    // sounds switched off

    @MainActor static let images: [StatusIcon: NSImage] = {
        let base = keyboardSymbol()
        return [.normal: base, .attention: badged(base), .disabled: slashed(base)]
    }()

    @MainActor var image: NSImage { Self.images[self]! }

    private static func keyboardSymbol() -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Keyclack")?
            .withSymbolConfiguration(config)
            ?? NSImage(size: NSSize(width: 20, height: 14))
        image.isTemplate = true
        return image
    }

    /// Keyboard with a small "!" badge at the bottom right, cut out of the
    /// glyph so it stays legible at menu-bar size.
    private static func badged(_ base: NSImage) -> NSImage {
        let d = (base.size.height * 0.78).rounded()
        let size = NSSize(width: (base.size.width + d * 0.35).rounded(), height: base.size.height)
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(origin: .zero, size: base.size))
            let badgeRect = NSRect(x: size.width - d, y: 0, width: d, height: d)
            guard let ctx = NSGraphicsContext.current else { return true }
            ctx.compositingOperation = .clear
            NSBezierPath(ovalIn: badgeRect.insetBy(dx: -1.2, dy: -1.2)).fill()
            ctx.compositingOperation = .sourceOver
            let config = NSImage.SymbolConfiguration(pointSize: d * 0.8, weight: .bold)
            if let mark = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                mark.draw(in: badgeRect)
            } else {
                NSBezierPath(ovalIn: badgeRect).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Keyclack needs attention"
        return image
    }

    /// Keyboard with a diagonal slash (with a cleared gap either side of it).
    private static func slashed(_ base: NSImage) -> NSImage {
        let size = base.size
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            guard let ctx = NSGraphicsContext.current else { return true }
            // Inset by the cap radius so the round ends are not clipped.
            let from = NSPoint(x: rect.minX + 2.5, y: rect.maxY - 1)
            let to = NSPoint(x: rect.maxX - 2.5, y: rect.minY + 1)
            let gap = NSBezierPath()
            gap.move(to: from)
            gap.line(to: to)
            gap.lineWidth = 3.6
            gap.lineCapStyle = .round
            ctx.compositingOperation = .clear
            gap.stroke()
            ctx.compositingOperation = .sourceOver
            let slash = NSBezierPath()
            slash.move(to: from)
            slash.line(to: to)
            slash.lineWidth = 1.4
            slash.lineCapStyle = .round
            NSColor.black.setStroke()
            slash.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Keyclack (off)"
        return image
    }
}
