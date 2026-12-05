#!/usr/bin/env swift
// Renders the Clacktile app icon (a cream keycap with a "K" on a charcoal
// macOS-style tile) with CoreGraphics, writes every size of an .iconset and
// converts it with iconutil.
//
// Usage: swift scripts/make-icon.swift <outdir>
// Output: <outdir>/AppIcon.iconset/*.png and <outdir>/AppIcon.icns
//
// Every size is drawn as vectors at its own pixel size (not downscaled from
// 1024), so the small sizes stay crisp.

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Drawing (in a 1024 x 1024 design space, y up)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func roundedRect(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Fills `path` with a vertical gradient (top color first).
func fillVertical(_ ctx: CGContext, _ path: CGPath, top: CGColor, bottom: CGColor) {
    let rect = path.boundingBox
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.maxY),
                           end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    ctx.restoreGState()
}

func drawIcon(_ ctx: CGContext) {
    // Tile: the macOS icon grid puts an 824 pt rounded square inside 1024.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = roundedRect(tile, 185)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(tilePath)
    ctx.setFillColor(color(0x2A2F38))
    ctx.fillPath()
    ctx.restoreGState()
    fillVertical(ctx, tilePath, top: color(0x434A57), bottom: color(0x1C2027))

    // Faint inner highlight along the tile's top edge.
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    ctx.addPath(roundedRect(tile.insetBy(dx: 3, dy: 3), 182))
    ctx.setStrokeColor(color(0xFFFFFF, 0.10))
    ctx.setLineWidth(6)
    ctx.strokePath()
    ctx.restoreGState()

    // Keycap skirt (the sloped sides), slightly below centre.
    let skirt = CGRect(x: 262, y: 236, width: 500, height: 500)
    let skirtPath = roundedRect(skirt, 96)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -26), blur: 40, color: color(0x000000, 0.55))
    ctx.addPath(skirtPath)
    ctx.setFillColor(color(0xC9B894))
    ctx.fillPath()
    ctx.restoreGState()
    fillVertical(ctx, skirtPath, top: color(0xE2D4B6), bottom: color(0xA8956F))

    // Top face (the dished surface), offset upward like a sculpted cap.
    let face = CGRect(x: 318, y: 330, width: 388, height: 372)
    let facePath = roundedRect(face, 70)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: color(0x6E5B3C, 0.45))
    ctx.addPath(facePath)
    ctx.setFillColor(color(0xF1E7D1))
    ctx.fillPath()
    ctx.restoreGState()
    fillVertical(ctx, facePath, top: color(0xFBF5E8), bottom: color(0xE5D7BA))

    // Legend: "K", centred on the face by its glyph bounds.
    let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 250, nil)
        ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 250, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(0x4E4030),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "K", attributes: attributes))
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    ctx.textPosition = CGPoint(x: face.midX - bounds.width / 2 - bounds.minX,
                               y: face.midY - bounds.height / 2 - bounds.minY + 6)
    CTLineDraw(line, ctx)
}

// MARK: - Output

func renderPNG(pixels: Int, to url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                              bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "make-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot create bitmap context"])
    }
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    let scale = CGFloat(pixels) / 1024
    ctx.scaleBy(x: scale, y: scale)
    drawIcon(ctx)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "make-icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "cannot encode \(url.lastPathComponent)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make-icon", code: 3, userInfo: [NSLocalizedDescriptionKey: "cannot write \(url.path)"])
    }
}

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write("usage: swift scripts/make-icon.swift <outdir>\n".data(using: .utf8)!)
    exit(64)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
let iconset = outDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
let icns = outDir.appendingPathComponent("AppIcon.icns")
let fm = FileManager.default

do {
    try? fm.removeItem(at: iconset)
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    // iconutil's required names: icon_<pt>x<pt>[@2x].png
    for points in [16, 32, 128, 256, 512] {
        try renderPNG(pixels: points, to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
        try renderPNG(pixels: points * 2, to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
    }

    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", "-o", icns.path, iconset.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else {
        FileHandle.standardError.write("iconutil failed with status \(iconutil.terminationStatus)\n".data(using: .utf8)!)
        exit(1)
    }
    print(icns.path)
} catch {
    FileHandle.standardError.write("make-icon: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
