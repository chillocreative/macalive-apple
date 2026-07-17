#!/usr/bin/env swift
// Regenerates Resources/MacAlive.icns -- the bundle icon shown in Finder and,
// more to the point for an LSUIElement app that never gets a Dock tile, in
// System Settings > General > Login Items.
//
// The artwork is generated rather than hand-drawn so it stays honest about its
// provenance: it is `cup.and.saucer.fill`, the very same SF Symbol the menu bar
// renders at runtime (see SleepStatusText's symbolName), so the Finder icon and
// the live menu bar glyph cannot drift apart. Re-run after changing anything
// here:
//
//     swift Scripts/make-icon.swift
//
// Committing the .icns alongside this script is deliberate: build.sh must not
// depend on regenerating artwork, but the next reader still gets to see where
// the bytes came from.

import AppKit

// Apple's macOS icon grid: the rounded rect does not fill the canvas -- it sits
// inset, and the surrounding transparent margin is what makes an icon sit
// visually level with its neighbours in Finder. 824/1024 with a 185 radius is
// the Big Sur-era proportion, scaled per size below.
let canvas: CGFloat = 1024
let inset: CGFloat = 100
let radius: CGFloat = 185

// Warm amber -> dark roast. Reads as coffee at 512pt and as a warm blob at
// 16pt, which is all a 16pt icon can honestly hope to do.
let top = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.30, alpha: 1)
let bottom = NSColor(srgbRed: 0.72, green: 0.36, blue: 0.09, alpha: 1)

func makeIcon(size: CGFloat) -> NSBitmapImageRep {
    let scale = size / canvas
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size),
        pixelsHigh: Int(size),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let plate = NSRect(
        x: inset * scale,
        y: inset * scale,
        width: (canvas - inset * 2) * scale,
        height: (canvas - inset * 2) * scale
    )
    let path = NSBezierPath(
        roundedRect: plate,
        xRadius: radius * scale,
        yRadius: radius * scale
    )
    NSGradient(starting: top, ending: bottom)!.draw(in: path, angle: -90)

    // The glyph is tinted white so it reads against the darker foot of the
    // gradient as well as the bright top.
    //
    // Tinting happens inside the symbol's OWN image, via `.sourceAtop`, and
    // only then gets composited onto the plate. The obvious-looking shortcut --
    // fill a white rect, then mask it back with `.destinationIn` -- does not
    // work here and fails silently: `.destinationIn` composites against the
    // whole accumulated context, not just the rect you filled, so the mask
    // never lands and the white rect stays. It renders a white box over the
    // plate, with no error and a perfectly happy `iconutil`. Found by looking
    // at the output, which is the only thing that ever catches this.
    let config = NSImage.SymbolConfiguration(pointSize: 512 * scale, weight: .medium)
    if let symbol = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "MacAlive")?
        .withSymbolConfiguration(config) {
        let glyph = NSImage(size: symbol.size)
        glyph.lockFocus()
        symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
        NSColor.white.set()
        NSRect(origin: .zero, size: symbol.size).fill(using: .sourceAtop)
        glyph.unlockFocus()

        glyph.draw(
            in: NSRect(
                x: (size - symbol.size.width) / 2,
                y: (size - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            ),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let iconset = root.appendingPathComponent(".build/MacAlive.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

// The exact set `iconutil` expects; a missing member makes it refuse outright.
let variants: [(name: String, size: CGFloat)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for variant in variants {
    let rep = makeIcon(size: variant.size)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("could not encode \(variant.name)")
    }
    try png.write(to: iconset.appendingPathComponent(variant.name))
}

let icns = root.appendingPathComponent("Resources/MacAlive.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(iconutil.terminationStatus)")
}

print("Wrote \(icns.path)")
