//
//  Renderer.swift
//  The one and only place where annotations are turned into pixels.
//
//  WHY ONE RENDERER
//  --------------------------------------------------------------------------
//  The canvas on screen, the exported video, and the exported PNG all call
//  these same functions. That is the guarantee behind "what you see is what
//  you export": there is no second drawing path that could drift.
//
//  It is pure Core Graphics and Core Text, no AppKit, because the video export
//  calls it from a background thread for every frame.
//
//  CONVENTION
//  --------------------------------------------------------------------------
//  Every function expects a context whose origin is the TOP-LEFT of the video
//  and whose y axis points DOWN, sized `size` in points or pixels. The canvas
//  view is flipped to match; the export context is flipped by `makeImage`.
//

import CoreGraphics
import CoreText
import Foundation

enum Renderer {

    // MARK: - Public entry points

    /// Draws several drawings as they look at `time`, each with its own
    /// animated move / rotate / scale. `alpha` and `tint` are used for onion
    /// skins: faint, recoloured ghosts of the previous and next keys.
    static func draw(
        drawings: [Drawing],
        at time: Double,
        in ctx: CGContext,
        size: CGSize,
        alpha: CGFloat = 1,
        tint: RGBA? = nil
    ) {
        for drawing in drawings where !drawing.hidden {
            ctx.saveGState()
            if let affine = drawing.affine(at: time, size: size) {
                ctx.concatenate(affine)
            }
            if let children = drawing.children {
                // A group: its own motion is already applied above, so each
                // layer inside is drawn on top of it with its own motion.
                draw(drawings: children.filter { $0.isVisible(at: time) },
                     at: time, in: ctx, size: size, alpha: alpha, tint: tint)
            }
            for mark in drawing.marks {
                draw(mark: mark, in: ctx, size: size, alpha: alpha, tint: tint)
            }
            ctx.restoreGState()
        }
    }

    // MARK: - Bounds (selection boxes, pivots, tracking regions)

    /// The box a mark covers, before its drawing's motion is applied.
    static func bounds(_ mark: Mark, size: CGSize) -> CGRect {
        if mark.kind == .text { return textBounds(mark, size: size) }
        let pts = mark.points.map { point($0, size) }
        guard let first = pts.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        // A curved line or arrow bulges out to its bend dot.
        if let bend = mark.bendPoint, mark.control != nil {
            let b = CGPoint(x: bend.x * size.width, y: bend.y * size.height)
            minX = min(minX, b.x); maxX = max(maxX, b.x)
            minY = min(minY, b.y); maxY = max(maxY, b.y)
        }
        var pad = lineWidth(mark, size) / 2
        if mark.kind == .highlighter { pad *= 3 }
        if mark.kind == .arrow { pad = max(pad, min(max(lineWidth(mark, size) * 4.5, 10), 200) / 2) }
        return CGRect(x: minX - pad, y: minY - pad, width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
    }

    /// The box around all of a drawing's marks, before its own motion.
    /// For a group: the box around its layers as they stand at `time`, so a
    /// group always takes the size of what is inside it.
    static func bounds(_ drawing: Drawing, size: CGSize, at time: Double = 0) -> CGRect {
        if let children = drawing.children {
            let points = children.flatMap { corners($0, at: time, size: size) }
            guard let first = points.first else { return .null }
            return points.reduce(CGRect(origin: first, size: .zero)) {
                $0.union(CGRect(origin: $1, size: .zero))
            }
        }
        return drawing.marks.reduce(CGRect.null) { $0.union(bounds($1, size: size)) }
    }

    /// The four corners of a drawing's box as it appears at `time`
    /// (moved, rotated, scaled), in order top-left, top-right, bottom-right,
    /// bottom-left. A rotated layer gives a rotated box.
    static func corners(_ drawing: Drawing, at time: Double, size: CGSize) -> [CGPoint] {
        let box = bounds(drawing, size: size, at: time)
        guard !box.isNull else { return [] }
        let raw = [
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)
        ]
        guard let affine = drawing.affine(at: time, size: size) else { return raw }
        return raw.map { $0.applying(affine) }
    }

    static func draw(
        mark: Mark,
        in ctx: CGContext,
        size: CGSize,
        alpha: CGFloat = 1,
        tint: RGBA? = nil
    ) {
        let colour = (tint ?? mark.color).cgColor
        let base = lineWidth(mark, size)
        let pts = mark.points.map { point($0, size) }
        guard !pts.isEmpty else { return }

        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.setStrokeColor(colour)
        ctx.setFillColor(colour)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch mark.kind {
        case .pen:
            drawPen(mark, pts, base: base, in: ctx)

        case .highlighter:
            // Wide and translucent. Drawn as ONE path so crossings do not
            // double up and turn darker, the way a real marker would not.
            ctx.setAlpha(alpha * 0.4)
            ctx.setLineWidth(base * 3)
            ctx.setLineCap(.square)
            ctx.addPath(smoothPath(pts))
            ctx.strokePath()

        case .line:
            ctx.setLineWidth(base)
            ctx.move(to: pts[0])
            let end = pts.last ?? pts[0]
            if let c = mark.control { ctx.addQuadCurve(to: end, control: point(c, size)) } else { ctx.addLine(to: end) }
            ctx.strokePath()

        case .arrow:
            drawArrow(from: pts[0], to: pts.last ?? pts[0],
                      control: mark.control.map { point($0, size) }, base: base, in: ctx)

        case .rectangle:
            let rect = CGRect(corner: pts[0], to: pts.last ?? pts[0])
            ctx.setLineWidth(base)
            ctx.stroke(rect)

        case .ellipse:
            let rect = CGRect(corner: pts[0], to: pts.last ?? pts[0])
            ctx.setLineWidth(base)
            ctx.strokeEllipse(in: rect)

        case .text:
            drawText(mark, at: pts[0], size: size, colour: colour, in: ctx)
        }
        ctx.restoreGState()
    }

    /// Draws a note as a subtitle-style caption at the bottom of the frame.
    static func drawCaption(_ text: String, in ctx: CGContext, size: CGSize) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, size.height > 0 else { return }

        let fontSize = max(8, size.height * 0.034)
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let maxWidth = size.width * 0.84
        var lines = wrap(trimmed, font: font, maxWidth: maxWidth)
        if lines.count > 4 {
            lines = Array(lines.prefix(4))
            lines[3] += "…"
        }

        let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let ctLines = lines.map { makeLine($0, font: font, colour: white) }
        let metrics = lineMetrics(font)
        let widest = ctLines.map { lineWidth($0) }.max() ?? 0

        let padX = fontSize * 0.9
        let padY = fontSize * 0.55
        let boxWidth = widest + padX * 2
        let boxHeight = CGFloat(lines.count) * metrics.height + padY * 2
        let box = CGRect(
            x: (size.width - boxWidth) / 2,
            y: size.height - size.height * 0.05 - boxHeight,
            width: boxWidth,
            height: boxHeight
        )

        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.62))
        ctx.addPath(CGPath(
            roundedRect: box,
            cornerWidth: fontSize * 0.4,
            cornerHeight: fontSize * 0.4,
            transform: nil
        ))
        ctx.fillPath()

        // Core Text draws upside down in a y-down context unless the text
        // matrix flips it back.
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for (index, line) in ctLines.enumerated() {
            let x = box.midX - lineWidth(line) / 2
            let baseline = box.minY + padY + metrics.ascent + CGFloat(index) * metrics.height
            ctx.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(line, ctx)
        }
        ctx.restoreGState()
    }

    /// Renders onto a transparent bitmap of `size` pixels. The context handed
    /// to `draw` is already flipped to the top-left convention.
    static func makeImage(size: CGSize, draw: (CGContext) -> Void) -> CGImage? {
        // An infinite or absurd size would crash the conversion to whole
        // pixels below. 16384 is beyond any real video frame.
        guard size.width.isFinite, size.height.isFinite,
              size.width <= 16384, size.height <= 16384 else { return nil }
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return ctx.makeImage()
    }

    // MARK: - Hit testing (the eraser)

    /// True when `p` (in the same space as `size`) touches the mark.
    static func hitTest(_ mark: Mark, point p: CGPoint, size: CGSize, tolerance: CGFloat) -> Bool {
        let pts = mark.points.map { point($0, size) }
        guard let first = pts.first else { return false }
        var reach = tolerance + lineWidth(mark, size) / 2
        if mark.kind == .highlighter { reach = tolerance + lineWidth(mark, size) * 1.5 }

        switch mark.kind {
        case .pen, .highlighter:
            if pts.count == 1 { return hypot(p.x - first.x, p.y - first.y) <= reach }
            return zip(pts, pts.dropFirst()).contains { distance(p, $0, $1) <= reach }

        case .line, .arrow:
            let last = pts.last ?? first
            guard let c = mark.control.map({ point($0, size) }) else {
                return distance(p, first, last) <= reach
            }
            // Curved: test against short straight pieces along the curve.
            let samples = (0...24).map { i in curvePoint(first, c, last, CGFloat(i) / 24) }
            return zip(samples, samples.dropFirst()).contains { distance(p, $0, $1) <= reach }

        case .rectangle:
            let r = CGRect(corner: first, to: pts.last ?? first)
            let corners = [
                CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)
            ]
            return (0..<4).contains { distance(p, corners[$0], corners[($0 + 1) % 4]) <= reach }

        case .ellipse:
            let r = CGRect(corner: first, to: pts.last ?? first)
            let ring = (0...48).map { step -> CGPoint in
                let angle = Double(step) / 48 * 2 * .pi
                return CGPoint(x: r.midX + r.width / 2 * cos(angle),
                               y: r.midY + r.height / 2 * sin(angle))
            }
            return zip(ring, ring.dropFirst()).contains { distance(p, $0, $1) <= reach }

        case .text:
            return textBounds(mark, size: size).insetBy(dx: -tolerance, dy: -tolerance).contains(p)
        }
    }

    // MARK: - Pen

    private static func drawPen(_ mark: Mark, _ pts: [CGPoint], base: CGFloat, in ctx: CGContext) {
        let pressures = mark.points.map { CGFloat($0.p) }

        // A single click leaves a dot.
        if pts.count == 1 {
            let d = base * pressureScale(pressures[0])
            ctx.fillEllipse(in: CGRect(x: pts[0].x - d / 2, y: pts[0].y - d / 2, width: d, height: d))
            return
        }

        let uniform = pressures.allSatisfy { abs($0 - pressures[0]) < 0.01 }
        if uniform {
            // Mouse or trackpad: one smooth curve at constant width.
            ctx.setLineWidth(base * pressureScale(pressures[0]))
            ctx.addPath(smoothPath(pts))
            ctx.strokePath()
        } else {
            // Tablet: each short segment gets the width of its pressure.
            // Round caps hide the joins, and tablets sample so densely that
            // the result reads as one continuous, swelling line.
            for i in 1..<pts.count {
                ctx.setLineWidth(base * pressureScale((pressures[i - 1] + pressures[i]) / 2))
                ctx.move(to: pts[i - 1])
                ctx.addLine(to: pts[i])
                ctx.strokePath()
            }
        }
    }

    /// Light pressure still leaves a visible line: 20% width at minimum.
    private static func pressureScale(_ p: CGFloat) -> CGFloat {
        0.2 + 0.8 * min(max(p, 0), 1)
    }

    /// Curves through the midpoints between samples. Turns a jittery polyline
    /// into a smooth stroke without moving it away from where the hand went.
    private static func smoothPath(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count < 3 {
            pts.dropFirst().forEach { path.addLine(to: $0) }
            return path
        }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.addLine(to: pts[pts.count - 1])
        return path
    }

    // MARK: - Arrow

    /// A straight or curved arrow. Curved: a quadratic curve through the
    /// bend, and the head points the way the curve is travelling as it
    /// arrives (from the control point toward the tip).
    private static func drawArrow(from a: CGPoint, to b: CGPoint, control: CGPoint? = nil,
                                  base: CGFloat, in ctx: CGContext) {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0.5 else { return }
        let from = control ?? a
        let dx = b.x - from.x
        let dy = b.y - from.y

        let angle = atan2(dy, dx)
        let headLength = min(max(base * 4.5, 10), length * 0.6)
        let spread: CGFloat = .pi / 7
        let left = CGPoint(x: b.x - headLength * cos(angle - spread),
                           y: b.y - headLength * sin(angle - spread))
        let right = CGPoint(x: b.x - headLength * cos(angle + spread),
                            y: b.y - headLength * sin(angle + spread))
        // The shaft stops inside the head so its round cap does not poke out.
        let shaftEnd = CGPoint(x: b.x - headLength * 0.7 * cos(angle),
                               y: b.y - headLength * 0.7 * sin(angle))

        ctx.setLineWidth(base)
        ctx.move(to: a)
        if let control {
            ctx.addQuadCurve(to: shaftEnd, control: control)
        } else {
            ctx.addLine(to: shaftEnd)
        }
        ctx.strokePath()

        let head = CGMutablePath()
        head.move(to: b)
        head.addLine(to: left)
        head.addLine(to: right)
        head.closeSubpath()
        ctx.addPath(head)
        ctx.fillPath()
        // A thin stroke over the triangle softens its tip.
        ctx.setLineWidth(base * 0.5)
        ctx.addPath(head)
        ctx.strokePath()
    }

    // MARK: - Text

    /// Font size follows the width slider, so one control sizes everything.
    static func fontSize(for mark: Mark, size: CGSize) -> CGFloat {
        max(6, CGFloat(mark.width) * 6 * size.height)
    }

    /// The lines a text mark is drawn as. Every Return you typed starts a
    /// new paragraph; inside a text box, long paragraphs also wrap at the
    /// box's width. Shared by drawing, hit testing and the selection box,
    /// so all three always agree on where the text is.
    static func textLayout(_ mark: Mark, size: CGSize) -> (font: CTFont, lines: [String]) {
        let fontSize = fontSize(for: mark, size: size)
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let text = mark.text ?? ""
        guard let box = mark.boxWidth, box > 0 else {
            return (font, text.components(separatedBy: .newlines))
        }
        return (font, wrap(text, font: font, maxWidth: CGFloat(box) * size.width))
    }

    private static func drawText(_ mark: Mark, at origin: CGPoint, size: CGSize, colour: CGColor, in ctx: CGContext) {
        guard let text = mark.text, !text.isEmpty else { return }
        let (font, lines) = textLayout(mark, size: size)
        let metrics = lineMetrics(font)
        let outline = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.75)

        // The optional rounded box behind the words.
        let fontSize = fontSize(for: mark, size: size)
        let opaqueBox = (mark.background?.a ?? 0) >= 0.5
        if let background = mark.background, background.a > 0.001 {
            let box = textBounds(mark, size: size)
                .insetBy(dx: -fontSize * 0.35, dy: -fontSize * 0.18)
            ctx.saveGState()
            ctx.setFillColor(background.cgColor)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: fontSize * 0.3,
                               cornerHeight: fontSize * 0.3, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        }

        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for (index, string) in lines.enumerated() {
            let baseline = CGPoint(x: origin.x, y: origin.y + metrics.ascent + CGFloat(index) * metrics.height)
            // First a dark outline, then the fill on top. Keeps text readable
            // over bright and dark footage alike.
            // (On a mostly solid box the outline is not needed.)
            if !opaqueBox {
                ctx.textPosition = baseline
                CTLineDraw(makeLine(string, font: font, colour: colour, outline: outline), ctx)
            }
            ctx.textPosition = baseline
            CTLineDraw(makeLine(string, font: font, colour: colour), ctx)
        }
    }

    /// The box a text mark occupies, for the eraser.
    /// The box a text mark occupies. With a text box, its width is the
    /// box's width (so the handles sit where the wrap happens); without one,
    /// the width of the longest line.
    static func textBounds(_ mark: Mark, size: CGSize) -> CGRect {
        guard let origin = mark.points.first.map({ point($0, size) }), mark.text != nil else { return .null }
        let (font, rows) = textLayout(mark, size: size)
        let widest = rows.map { lineWidth(makeLine($0, font: font, colour: mark.color.cgColor)) }.max() ?? 0
        let width = mark.boxWidth.map { CGFloat($0) * size.width } ?? widest
        return CGRect(x: origin.x, y: origin.y, width: width, height: CGFloat(max(1, rows.count)) * lineMetrics(font).height)
    }

    // MARK: - Core Text helpers

    private static func makeLine(_ string: String, font: CTFont, colour: CGColor, outline: CGColor? = nil) -> CTLine {
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour
        ]
        if let outline {
            // A positive stroke width means "outline only, no fill", measured
            // as a percentage of the font size.
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = 16
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = outline
        }
        return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
    }

    private static func lineWidth(_ line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func lineMetrics(_ font: CTFont) -> (ascent: CGFloat, height: CGFloat) {
        let ascent = CTFontGetAscent(font)
        let height = ascent + CTFontGetDescent(font) + CTFontGetLeading(font)
        return (ascent, height * 1.08)
    }

    /// Cuts a word that is wider than a whole line (a long link, or a
    /// sentence in a language written without spaces) into pieces that fit.
    private static func pieces(_ word: String, font: CTFont, maxWidth: CGFloat) -> [String] {
        let line = makeLine(word, font: font, colour: CGColor(gray: 1, alpha: 1))
        guard maxWidth > 0, lineWidth(line) > maxWidth else { return [word] }
        let attributed = NSAttributedString(string: word, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        let setter = CTTypesetterCreateWithAttributedString(attributed)
        let whole = word as NSString
        var out: [String] = []
        var at = 0
        while at < whole.length {
            let count = min(max(1, CTTypesetterSuggestLineBreak(setter, at, Double(maxWidth))), whole.length - at)
            out.append(whole.substring(with: NSRange(location: at, length: count)))
            at += count
        }
        return out
    }

    /// Simple word wrap for captions.
    private static func wrap(_ text: String, font: CTFont, maxWidth: CGFloat) -> [String] {
        let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        var lines: [String] = []
        for paragraph in text.components(separatedBy: .newlines) {
            var current = ""
            for word in paragraph.split(separator: " ") {
                let parts = pieces(String(word), font: font, maxWidth: maxWidth)
                if parts.count > 1 {
                    if !current.isEmpty { lines.append(current) }
                    lines += parts.dropLast()
                    current = parts[parts.count - 1]
                    continue
                }
                let candidate = current.isEmpty ? String(word) : current + " " + word
                if current.isEmpty || lineWidth(makeLine(candidate, font: font, colour: white)) <= maxWidth {
                    current = candidate
                } else {
                    lines.append(current)
                    current = String(word)
                }
            }
            lines.append(current)
        }
        return lines
    }

    // MARK: - Geometry helpers

    private static func point(_ s: StrokePoint, _ size: CGSize) -> CGPoint {
        CGPoint(x: s.x * size.width, y: s.y * size.height)
    }

    private static func lineWidth(_ mark: Mark, _ size: CGSize) -> CGFloat {
        max(1, CGFloat(mark.width) * size.height)
    }

    /// A point `t` (0 to 1) of the way along a quadratic curve.
    private static func curvePoint(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        let u: CGFloat = 1 - t
        let wa: CGFloat = u * u
        let wc: CGFloat = 2 * u * t
        let wb: CGFloat = t * t
        let x: CGFloat = wa * a.x + wc * c.x + wb * b.x
        let y: CGFloat = wa * a.y + wc * c.y + wb * b.y
        return CGPoint(x: x, y: y)
    }

    /// Shortest distance from `p` to the segment a-b.
    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}

extension CGRect {
    /// The rectangle spanned by two opposite corners, in any drag direction.
    init(corner a: CGPoint, to b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
}
