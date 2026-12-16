//
//  make-icon.swift
//  Draws the Jot app icon from code, at every size macOS asks for.
//
//  WHY GENERATE IT INSTEAD OF SHIPPING A PNG
//  --------------------------------------------------------------------------
//  Drawn from code, the whole icon is one editable file: nudge a colour or a
//  curve and every size regenerates in a second. Each size is drawn fresh, not
//  scaled down from 1024, so the 16pt version stays crisp.
//
//  THE DESIGN
//  --------------------------------------------------------------------------
//  A dark squircle holding a video frame (a 16:9 screen with a soft gradient
//  "shot" inside). Across it, a bold hand-drawn lavender loop that escapes the
//  frame, ending in an orange arrowhead: feedback drawn on top of footage.
//  Under the frame, a tiny timeline with a lavender range bar, the same bar
//  you drag in the app. At 16pt only the loop and the frame survive, which is
//  enough to spot it in the Dock.
//
//  RUN IT
//      swift Resources/make-icon.swift
//  It writes Resources/AppIcon.icns, which build.sh copies into the bundle.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}

let lavender = rgb(0.79, 0.71, 0.95)
let orange = rgb(1.00, 0.58, 0.20)

func drawIcon(size: CGFloat) -> CGImage? {
    let s = size / 1024          // everything is authored at 1024
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil, width: Int(size), height: Int(size),
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { return nil }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)

    // Author top-down like the app does: flip so y grows downward.
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: 1, y: -1)
    ctx.scaleBy(x: s, y: s)

    // The plate: macOS icons sit in the middle 824 of 1024 points.
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let plateShape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.addPath(plateShape)
    ctx.clip()
    let background = CGGradient(
        colorsSpace: space,
        colors: [rgb(0.15, 0.15, 0.17), rgb(0.055, 0.055, 0.065)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // The video frame.
    let screen = CGRect(x: 190, y: 270, width: 644, height: 362)
    let screenShape = CGPath(roundedRect: screen, cornerWidth: 34, cornerHeight: 34, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenShape)
    ctx.clip()
    let shot = CGGradient(
        colorsSpace: space,
        colors: [rgb(0.30, 0.36, 0.50), rgb(0.62, 0.45, 0.36)] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(shot, start: CGPoint(x: screen.minX, y: screen.minY),
                           end: CGPoint(x: screen.maxX, y: screen.maxY), options: [])
    // A low "horizon" so it reads as a picture, not a blank card.
    ctx.setFillColor(rgb(0, 0, 0, 0.28))
    ctx.fill(CGRect(x: screen.minX, y: screen.minY + screen.height * 0.64, width: screen.width, height: screen.height))
    ctx.restoreGState()
    ctx.setStrokeColor(rgb(1, 1, 1, 0.22))
    ctx.setLineWidth(6)
    ctx.addPath(screenShape)
    ctx.strokePath()

    // The timeline under the frame, with its range bar and playhead.
    if size >= 64 {
        ctx.setFillColor(rgb(1, 1, 1, 0.16))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 190, y: 700, width: 644, height: 14), cornerWidth: 7, cornerHeight: 7, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(lavender)
        ctx.addPath(CGPath(roundedRect: CGRect(x: 330, y: 744, width: 230, height: 34), cornerWidth: 17, cornerHeight: 17, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(rgb(1, 1, 1, 0.95))
        ctx.fill(CGRect(x: 452, y: 686, width: 8, height: 42))
    }

    // The scribble: a loop drawn around something in the shot, escaping the
    // frame to the upper right.
    let loop = CGMutablePath()
    loop.move(to: CGPoint(x: 268, y: 520))
    loop.addCurve(to: CGPoint(x: 470, y: 352), control1: CGPoint(x: 250, y: 410), control2: CGPoint(x: 360, y: 340))
    loop.addCurve(to: CGPoint(x: 600, y: 520), control1: CGPoint(x: 590, y: 366), control2: CGPoint(x: 640, y: 450))
    loop.addCurve(to: CGPoint(x: 360, y: 560), control1: CGPoint(x: 560, y: 590), control2: CGPoint(x: 420, y: 600))
    loop.addCurve(to: CGPoint(x: 700, y: 300), control1: CGPoint(x: 300, y: 520), control2: CGPoint(x: 560, y: 340))
    loop.addLine(to: CGPoint(x: 770, y: 236))

    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    // A dark halo first so the line pops off the picture.
    ctx.setStrokeColor(rgb(0, 0, 0, 0.35))
    ctx.setLineWidth(58)
    ctx.addPath(loop)
    ctx.strokePath()
    ctx.setStrokeColor(lavender)
    ctx.setLineWidth(38)
    ctx.addPath(loop)
    ctx.strokePath()

    // The arrowhead.
    let tip = CGPoint(x: 806, y: 204)
    let head = CGMutablePath()
    head.move(to: tip)
    head.addLine(to: CGPoint(x: 700, y: 226))
    head.addLine(to: CGPoint(x: 786, y: 312))
    head.closeSubpath()
    ctx.setFillColor(orange)
    ctx.setStrokeColor(orange)
    ctx.setLineWidth(18)
    ctx.addPath(head)
    ctx.drawPath(using: .fillStroke)

    ctx.restoreGState()

    // Hairline highlight on the plate edge, so a dark icon is not a hole.
    if size >= 64 {
        ctx.saveGState()
        ctx.addPath(plateShape)
        ctx.clip()
        ctx.setStrokeColor(rgb(1, 1, 1, 0.09))
        ctx.setLineWidth(6)
        ctx.addPath(CGPath(roundedRect: plate.insetBy(dx: 3, dy: 3), cornerWidth: 184, cornerHeight: 184, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()
    }
    return ctx.makeImage()
}

/// The ten files `iconutil` expects, and the pixel size of each.
let variants: [(name: String, pixels: CGFloat)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iconset = here.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

for variant in variants {
    guard let image = drawIcon(size: variant.pixels),
          let destination = CGImageDestinationCreateWithURL(
            iconset.appendingPathComponent(variant.name) as CFURL,
            UTType.png.identifier as CFString, 1, nil)
    else { print("could not draw \(variant.name)"); exit(1) }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { print("could not write \(variant.name)"); exit(1) }
}

// Also keep a 1024 preview PNG for the README.
if let big = drawIcon(size: 1024),
   let destination = CGImageDestinationCreateWithURL(
    here.appendingPathComponent("icon-1024.png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
    CGImageDestinationAddImage(destination, big, nil)
    CGImageDestinationFinalize(destination)
}

// Apple's own tool packs the folder into a single .icns.
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", here.appendingPathComponent("AppIcon.icns").path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { print("iconutil failed"); exit(1) }
print("wrote Resources/AppIcon.icns")
