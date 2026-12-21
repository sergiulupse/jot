//
//  CanvasView.swift
//  The video picture, and the transparent sheet on top of it you draw on.
//
//  TWO LAYERS
//  --------------------------------------------------------------------------
//  PlayerLayerView shows the video through AVPlayerLayer, letterboxed to fit.
//  CanvasNSView sits exactly on top. It works out the same letterboxed
//  rectangle, so a stroke is always stored relative to the PICTURE, never the
//  window. Resize the window, go full screen, export in 4K: strokes stay put.
//
//  The canvas is AppKit, not SwiftUI, for one reason: pen pressure. NSEvent
//  carries a pen tablet's pressure on every drag event; SwiftUI gestures do not.
//
//  LIVE vs COMMITTED
//  --------------------------------------------------------------------------
//  While your hand is moving, nothing is written to the document. A stroke
//  in progress lives in `live`; a move/rotate/scale in progress lives in
//  `gesture`. The canvas draws those itself, and hands the result to the
//  Editor once, on mouse up. Nothing else in the window redraws mid-gesture,
//  which is what keeps drawing and dragging smooth.
//
//  THE SELECT TOOL (V)
//  --------------------------------------------------------------------------
//  Click a drawing to select it (Shift-click adds or removes). Drag on empty
//  space to box-select. ⌘A selects everything on screen.
//  Option-drag drags away a COPY. ⌘D duplicates, ⌘C / ⌘V copy and paste
//  at the playhead.
//  Then: drag inside the box to MOVE, drag a corner to SCALE, drag the round
//  handle above the box to ROTATE. Shift snaps moves to one axis, rotation
//  to 15 degree steps.
//  Each finished gesture sets a motion key on the current frame (auto-key).
//  Go to another frame, move again, and the layer animates between the two.
//

import AppKit
import AVFoundation
import SwiftUI

// MARK: - Video

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerNSView, context: Context) {}
}

final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // no animated wobble on resize
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Drawing surface

struct AnnotationCanvas: NSViewRepresentable {
    @ObservedObject var editor: Editor
    @ObservedObject var player: PlayerModel
    /// The text tool asks SwiftUI to show a text field at this normalised spot.
    var onTextRequest: (CGPoint) -> Void
    /// Double-click on existing text: open it for editing.
    var onTextEdit: (TextEditTarget) -> Void

    func makeNSView(context: Context) -> CanvasNSView {
        let view = CanvasNSView()
        view.editor = editor
        view.player = player
        view.onTextRequest = onTextRequest
        view.onTextEdit = onTextEdit
        return view
    }

    func updateNSView(_ nsView: CanvasNSView, context: Context) {
        nsView.onTextRequest = onTextRequest
        nsView.onTextEdit = onTextEdit
        nsView.dropLineIfCancelled()
        nsView.needsDisplay = true
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

/// Which text is being edited, and where it shows on screen.
struct TextEditTarget {
    let drawingID: UUID
    let mark: Mark
    /// Top-left of the text on screen right now, normalised.
    let screenAnchor: CGPoint
    /// The layer's current scale, so the edit box matches the text size.
    let scale: Double
}

final class CanvasNSView: NSView {
    weak var editor: Editor?
    weak var player: PlayerModel?
    var onTextRequest: ((CGPoint) -> Void)?
    var onTextEdit: ((TextEditTarget) -> Void)?

    /// The mark being drawn right now, before it is committed.
    private var live: Mark?
    /// The line tool: `live` is a line whose first end is clicked down and
    /// whose other end follows the pointer until the second click.
    private var lineWaiting = false
    /// Smoothed pointer position, so fast hand jitter does not show.
    private var smoothed: CGPoint?

    // Select tool state. All points are in "video space": pixels of the
    // picture rectangle, origin at its top-left.
    private enum Handle { case move, scale, rotate, reflow, endpoint }

    /// Dragging one end of an arrow: which arrow, which end, how to turn a
    /// screen point back into the layer's own space, and where the other end
    /// sits on screen (Shift snaps the angle around it).
    private struct EndpointDrag {
        let drawingID: UUID
        let markID: UUID
        let index: Int
        let toLocal: CGAffineTransform
        let other: CGPoint
    }
    private var endpoint: EndpointDrag?

    /// A bottom-corner drag on a text layer: which text, which side, and the
    /// box as it was when the drag began (in the layer's own space).
    private struct Reflow {
        let drawingID: UUID
        let markID: UUID
        let leftSide: Bool
        let left: Double     // fraction of frame width
        let right: Double
    }
    private var reflow: Reflow?
    private struct Gesture {
        let handle: Handle
        let ids: Set<UUID>
        let start: CGPoint
        let pivot: CGPoint
        var rotation: CGFloat = 0
        var scale: CGFloat = 1
        var translation: CGPoint = .zero

        /// The gesture so far, as a transform around the group pivot.
        var affine: CGAffineTransform {
            CGAffineTransform(translationX: pivot.x + translation.x, y: pivot.y + translation.y)
                .rotated(by: rotation)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -pivot.x, y: -pivot.y)
        }
        var changed: Bool {
            abs(rotation) > 0.0001 || abs(scale - 1) > 0.0001 || hypot(translation.x, translation.y) > 0.5
        }
    }
    private var gesture: Gesture?
    private var marqueeStart: CGPoint?
    private var marquee: CGRect?

    private let handleRadius: CGFloat = 5
    private let rotateReach: CGFloat = 26

    override var isFlipped: Bool { true }           // y down, like the Renderer
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Where the picture actually sits inside the view (letterboxed).
    var videoRect: CGRect {
        guard let player, player.videoSize.width > 0 else { return bounds }
        return AVMakeRect(aspectRatio: player.videoSize, insideRect: bounds)
    }

    override func resetCursorRects() {
        guard let editor, editor.videoURL != nil else { return }
        let cursor: NSCursor = switch editor.tool {
        case .select: .arrow
        case .text: .iBeam
        case .eraser: .disappearingItem
        default: .crosshair
        }
        addCursorRect(videoRect, cursor: cursor)
    }

    // MARK: Rendering

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let player, editor.videoURL != nil,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = videoRect
        let size = rect.size
        let time = player.time

        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.translateBy(x: rect.minX, y: rect.minY)

        // A blank page covers the video.
        if editor.project.blankPage(at: time) != nil {
            ctx.setFillColor(.white)
            ctx.fill(CGRect(origin: .zero, size: size))
        }

        // Onion skin: ghosts of the neighbouring animation keys, only while
        // paused in frame mode, red behind and green ahead.
        if editor.frameMode && editor.onionSkin && !player.isPlaying {
            let (previous, next) = editor.onionNeighbours(at: time)
            if let previous {
                Renderer.draw(drawings: [previous], at: previous.start, in: ctx, size: size,
                              alpha: 0.35, tint: RGBA(r: 1, g: 0.3, b: 0.3))
            }
            if let next {
                Renderer.draw(drawings: [next], at: next.start, in: ctx, size: size,
                              alpha: 0.35, tint: RGBA(r: 0.3, g: 1, b: 0.45))
            }
        }

        // The drawings. While a move / turn / scale is in progress, draw the
        // layer tree as it WILL be, so layers inside groups preview right.
        var tree = editor.project.drawings
        if let g = gesture, g.changed, [.move, .scale, .rotate].contains(g.handle) {
            tree = editor.transformedTree(ids: g.ids, rotation: Double(g.rotation), scale: Double(g.scale),
                                          translation: g.translation, groupPivot: g.pivot, size: size, at: time)
        }
        // Text open in the edit box is hidden, so it does not show through.
        func hidingEditedText(_ d: Drawing) -> Drawing {
            guard let hidden = editor.editingTextMarkID else { return d }
            var copy = d
            copy.marks.removeAll { $0.id == hidden }
            copy.children = d.children?.map(hidingEditedText)
            return copy
        }
        let showing = Set(editor.project.drawings(at: time).map(\.id))
        Renderer.draw(drawings: tree.filter { showing.contains($0.id) }.map(hidingEditedText),
                      at: time, in: ctx, size: size)
        if let live {
            Renderer.draw(mark: live, in: ctx, size: size)
        }
        if editor.burnNotes, let note = editor.project.captionNote(at: time) {
            Renderer.drawCaption(note.text, in: ctx, size: size)
        }

        // Selection box and handles, never exported.
        // (Hidden while a text edit box is open: the handles would sit on it.)
        if (editor.tool == .select || gesture != nil) && editor.editingTextMarkID == nil {
            drawSelection(in: ctx, size: size, time: time)
        }
        if let marquee {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.fill(marquee)
            ctx.stroke(marquee)
        }
        ctx.restoreGState()
    }

    /// The selection outline: for one drawing it turns with the layer, for
    /// several it is one box around all of them.
    private func selectionQuad(size: CGSize, time: Double) -> [CGPoint]? {
        guard let editor else { return nil }
        let selected = editor.selection.filter { editor.isShowing($0, at: time) }
        guard !selected.isEmpty else { return nil }
        // A lone line or arrow shows its two end points instead of a box.
        if singleArrowTarget(size: size, time: time) != nil { return nil }
        var quad: [CGPoint]
        if selected.count == 1, let only = selected.first {
            quad = editor.screenCorners(of: only, at: time, size: size)
        } else {
            let all = selected.flatMap { editor.screenCorners(of: $0, at: time, size: size) }
            guard !all.isEmpty else { return nil }
            let xs = all.map(\.x), ys = all.map(\.y)
            quad = [CGPoint(x: xs.min()!, y: ys.min()!), CGPoint(x: xs.max()!, y: ys.min()!),
                    CGPoint(x: xs.max()!, y: ys.max()!), CGPoint(x: xs.min()!, y: ys.max()!)]
        }
        guard quad.count == 4 else { return nil }
        if let gesture { quad = quad.map { $0.applying(gesture.affine) } }
        return quad
    }

    /// Where the rotate handle sits: a little above the middle of the top
    /// edge, "above" meaning the box's own up, so it turns with the layer.
    private func rotateHandle(_ quad: [CGPoint]) -> CGPoint {
        let topMid = CGPoint(x: (quad[0].x + quad[1].x) / 2, y: (quad[0].y + quad[1].y) / 2)
        let upX = quad[0].x - quad[3].x, upY = quad[0].y - quad[3].y
        let length = max(0.001, hypot(upX, upY))
        return CGPoint(x: topMid.x + upX / length * rotateReach, y: topMid.y + upY / length * rotateReach)
    }

    private func drawSelection(in ctx: CGContext, size: CGSize, time: Double) {
        if let arrow = singleArrowTarget(size: size, time: time) {
            // Squares on the two ends (drag to move an end), a
            // round dot in the middle (drag to bend the arrow into a curve).
            ctx.saveGState()
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.7).cgColor)
            ctx.setLineWidth(1.5)
            func placed(_ p: CGPoint) -> CGPoint {
                if let g = gesture, g.handle == .move { return p.applying(g.affine) }
                return p
            }
            for end in arrow.ends {
                let p = placed(end)
                let r = CGRect(x: p.x - handleRadius, y: p.y - handleRadius,
                               width: handleRadius * 2, height: handleRadius * 2)
                ctx.fill(r)
                ctx.stroke(r)
            }
            let b = placed(arrow.bend)
            let dot = CGRect(x: b.x - handleRadius - 1, y: b.y - handleRadius - 1,
                             width: (handleRadius + 1) * 2, height: (handleRadius + 1) * 2)
            ctx.setFillColor(NSColor(red: 0.79, green: 0.71, blue: 0.95, alpha: 1).cgColor)
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
            ctx.restoreGState()
            return
        }
        guard let quad = selectionQuad(size: size, time: time) else { return }
        let path = CGMutablePath()
        path.addLines(between: quad + [quad[0]])
        let rotate = rotateHandle(quad)
        let topMid = CGPoint(x: (quad[0].x + quad[1].x) / 2, y: (quad[0].y + quad[1].y) / 2)

        ctx.saveGState()
        // A dark line under a light one: visible over any footage.
        for (colour, width) in [(NSColor.black.withAlphaComponent(0.6), CGFloat(3)), (NSColor.white, CGFloat(1))] {
            ctx.setStrokeColor(colour.cgColor)
            ctx.setLineWidth(width)
            ctx.setLineDash(phase: 0, lengths: [5, 3])
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
            ctx.move(to: topMid)
            ctx.addLine(to: rotate)
            ctx.strokePath()
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.7).cgColor)
        ctx.setLineWidth(1)
        for corner in quad {
            let r = CGRect(x: corner.x - handleRadius, y: corner.y - handleRadius,
                           width: handleRadius * 2, height: handleRadius * 2)
            ctx.fill(r)
            ctx.stroke(r)
        }
        let r = CGRect(x: rotate.x - handleRadius, y: rotate.y - handleRadius,
                       width: handleRadius * 2, height: handleRadius * 2)
        ctx.fillEllipse(in: r)
        ctx.strokeEllipse(in: r)
        ctx.restoreGState()
    }

    // MARK: Pointer

    private func normalised(_ p: CGPoint) -> CGPoint {
        let r = videoRect
        let x = min(max(p.x, r.minX), r.maxX)
        let y = min(max(p.y, r.minY), r.maxY)
        return CGPoint(x: (x - r.minX) / r.width, y: (y - r.minY) / r.height)
    }

    /// The pointer in video space (pixels of the picture, top-left origin).
    private func local(_ p: CGPoint) -> CGPoint {
        let r = videoRect
        return CGPoint(x: p.x - r.minX, y: p.y - r.minY)
    }

    /// Pressure from a tablet pen. A mouse always counts as full pressure.
    private func pressure(_ event: NSEvent) -> Double {
        event.subtype == .tabletPoint ? Double(max(0.05, event.pressure)) : 1
    }

    override func mouseDown(with event: NSEvent) {
        guard let editor, let player, editor.videoURL != nil else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)

        // Double-click text with the select tool, or click it with the text
        // tool: edit those words instead of starting something new.
        if (editor.tool == .select && event.clickCount == 2) || editor.tool == .text,
           let hit = editor.textMark(at: local(p), size: videoRect.size, time: player.time) {
            player.pause()
            gesture = nil
            editor.selectedDrawingID = hit.drawingID
            onTextEdit?(TextEditTarget(drawingID: hit.drawingID, mark: hit.mark,
                                       screenAnchor: hit.screenAnchor, scale: hit.scale))
            needsDisplay = true
            return
        }
        if editor.tool == .select {
            player.pause()
            selectDown(at: local(p), shift: event.modifierFlags.contains(.shift),
                       duplicate: event.modifierFlags.contains(.option))
            needsDisplay = true
            return
        }
        guard videoRect.contains(p) else { return }
        player.pause()   // you cannot draw on a moving target
        let n = normalised(p)

        switch editor.tool {
        case .text:
            onTextRequest?(n)
        case .eraser:
            editor.beginErase()
            erase(at: p)
        default:
            guard let kind = editor.tool.markKind else { return }
            // Second click of a line: this is where it ends. (It can still be
            // dragged into place; letting go finishes it.)
            if lineWaiting, live != nil {
                aimLine(at: p, shift: event.modifierFlags.contains(.shift))
                lineWaiting = false   // the click decides; stray moves no longer count
                needsDisplay = true
                return
            }
            let sample = StrokePoint(x: n.x, y: n.y, p: pressure(event))
            let freehand = kind == .pen || kind == .highlighter
            live = Mark(
                kind: kind,
                color: editor.color,
                width: editor.width,
                points: freehand ? [sample] : [sample, sample]
            )
            smoothed = n
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let editor else { return }
        let p = convert(event.locationInWindow, from: nil)
        if editor.tool == .select {
            selectDragged(to: local(p), shift: event.modifierFlags.contains(.shift))
            needsDisplay = true
            return
        }
        if editor.tool == .eraser {
            erase(at: p)
            return
        }
        guard var mark = live else { return }
        let n = normalised(p)
        let r = videoRect

        switch mark.kind {
        case .pen, .highlighter:
            // Halfway between the last smoothed point and the real pointer.
            let previous = smoothed ?? n
            let s = CGPoint(x: previous.x + (n.x - previous.x) * 0.5,
                            y: previous.y + (n.y - previous.y) * 0.5)
            smoothed = s
            if let last = mark.points.last,
               hypot((s.x - last.x) * r.width, (s.y - last.y) * r.height) < 0.75 {
                return   // too close to the previous sample to matter
            }
            mark.points.append(StrokePoint(x: s.x, y: s.y, p: pressure(event)))

        default:
            var end = n
            if event.modifierFlags.contains(.shift) {
                end = constrained(from: mark.points[0], to: n, kind: mark.kind)
            }
            mark.points[1] = StrokePoint(x: end.x, y: end.y)
        }
        live = mark
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let editor, let player else { return }
        if editor.tool == .select {
            selectUp(shift: event.modifierFlags.contains(.shift))
            needsDisplay = true
            return
        }
        guard var mark = live else { return }
        live = nil
        smoothed = nil
        let r = videoRect

        if mark.kind == .pen || mark.kind == .highlighter {
            // The smoothing lags a little; finish exactly where the pen lifted.
            let n = normalised(convert(event.locationInWindow, from: nil))
            if let last = mark.points.last,
               hypot((n.x - last.x) * r.width, (n.y - last.y) * r.height) > 0.75 {
                mark.points.append(StrokePoint(x: n.x, y: n.y, p: mark.points.last?.p ?? 1))
            }
        } else if let a = mark.points.first, let b = mark.points.last,
                  hypot((b.x - a.x) * r.width, (b.y - a.y) * r.height) < 3 {
            // A click with the line tool sets its start: now it follows the
            // pointer to the second click. With the box or arrow tool a
            // click is not a shape.
            if mark.kind == .line {
                live = mark
                lineWaiting = true
                if !editor.lineStarted { editor.lineStarted = true }
            }
            needsDisplay = true
            return
        }
        lineWaiting = false
        if editor.lineStarted { editor.lineStarted = false }
        editor.commit(mark: mark, at: player.time)
        needsDisplay = true
    }

    // MARK: Line tool

    /// Between the two clicks no button is held, so the line follows plain
    /// pointer moves. Those only arrive through a tracking area.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard lineWaiting else { return }
        aimLine(at: convert(event.locationInWindow, from: nil), shift: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    /// Puts the loose end of the line at `p` (Shift: 45 degree steps).
    private func aimLine(at p: CGPoint, shift: Bool) {
        guard var mark = live, mark.kind == .line else { return }
        let n = normalised(p)
        let end = shift ? constrained(from: mark.points[0], to: n, kind: .line) : n
        mark.points[1] = StrokePoint(x: end.x, y: end.y)
        live = mark
    }

    /// Esc, undo or picking another tool gives up an unfinished line.
    func dropLineIfCancelled() {
        guard lineWaiting, editor?.lineStarted == false else { return }
        lineWaiting = false
        live = nil
    }

    // MARK: Select tool

    /// `duplicate` is Option held: like in design apps, Option-drag leaves
    /// the original where it was and drags away a copy.
    private func selectDown(at point: CGPoint, shift: Bool, duplicate: Bool = false) {
        guard let editor, let player else { return }
        let size = videoRect.size
        let time = player.time

        // 0. The bend dot or an end of a selected arrow?
        if let arrow = singleArrowTarget(size: size, time: time),
           hypot(point.x - arrow.bend.x, point.y - arrow.bend.y) <= handleRadius + 6 {
            editor.checkpoint()
            endpoint = EndpointDrag(drawingID: arrow.drawingID, markID: arrow.markID, index: -1,
                                    toLocal: arrow.affine?.inverted() ?? .identity, other: arrow.bend)
            gesture = Gesture(handle: .endpoint, ids: [], start: point, pivot: point)
            return
        }
        if let arrow = singleArrowTarget(size: size, time: time),
           let end = arrow.ends.indices.first(where: { hypot(point.x - arrow.ends[$0].x, point.y - arrow.ends[$0].y) <= handleRadius + 6 }) {
            editor.checkpoint()
            endpoint = EndpointDrag(drawingID: arrow.drawingID, markID: arrow.markID, index: end,
                                    toLocal: arrow.affine?.inverted() ?? .identity,
                                    other: arrow.ends[1 - end])
            gesture = Gesture(handle: .endpoint, ids: [], start: point, pivot: point)
            return
        }

        // 1. A handle or the inside of the current selection box?
        if let quad = selectionQuad(size: size, time: time) {
            let pivot = CGPoint(x: quad.map(\.x).reduce(0, +) / 4, y: quad.map(\.y).reduce(0, +) / 4)
            let ids = Set(editor.selection.filter { editor.isShowing($0, at: time) })
            let reach = handleRadius + 4
            if hypot(point.x - rotateHandle(quad).x, point.y - rotateHandle(quad).y) <= reach {
                gesture = Gesture(handle: .rotate, ids: ids, start: point, pivot: pivot)
                return
            }
            if let corner = quad.indices.first(where: { hypot(point.x - quad[$0].x, point.y - quad[$0].y) <= reach }) {
                // On a single text layer the two rows of handles do different
                // jobs, as in page layout apps:
                //   TOP corners scale: the lettering grows and shrinks.
                //   BOTTOM corners reflow: same letter size, new box width,
                //   so the words re-wrap onto more or fewer lines.
                if corner >= 2, let target = singleTextTarget(ids: ids) {
                    editor.checkpoint()
                    reflow = Reflow(drawingID: target.drawingID, markID: target.mark.id,
                                    leftSide: corner == 3,
                                    left: target.left, right: target.right)
                    gesture = Gesture(handle: .reflow, ids: [], start: point, pivot: pivot)
                    return
                }
                // Scale from the OPPOSITE corner: the
                // corner across from your hand stays pinned while the layer
                // grows toward the pointer, instead of spreading both ways.
                gesture = Gesture(handle: .scale, ids: ids, start: point, pivot: quad[(corner + 2) % 4])
                return
            }
            if !shift && contains(quad, point) {
                let moving = duplicate ? editor.duplicateSelection(offset: .zero) : ids
                gesture = Gesture(handle: .move, ids: moving, start: point, pivot: pivot)
                return
            }
        }

        // 2. A drawing under the pointer?
        if let hit = editor.drawingAt(point, size: size, time: time) {
            if shift {
                if editor.selection.contains(hit) { editor.selection.remove(hit) } else { editor.selection.insert(hit) }
                return
            }
            if !editor.selection.contains(hit) { editor.selection = [hit] }
            let quad = selectionQuad(size: size, time: time) ?? []
            let pivot = quad.isEmpty ? point
                : CGPoint(x: quad.map(\.x).reduce(0, +) / 4, y: quad.map(\.y).reduce(0, +) / 4)
            let ids = Set(editor.selection.filter { editor.isShowing($0, at: time) })
            let moving = duplicate ? editor.duplicateSelection(offset: .zero) : ids
            gesture = Gesture(handle: .move, ids: moving, start: point, pivot: pivot)
            return
        }

        // 3. Empty space: start a selection box.
        if !shift { editor.selection = [] }
        marqueeStart = point
        marquee = CGRect(origin: point, size: .zero)
    }

    private func selectDragged(to point: CGPoint, shift: Bool) {
        if var g = gesture {
            switch g.handle {
            case .move:
                var d = CGPoint(x: point.x - g.start.x, y: point.y - g.start.y)
                if shift { if abs(d.x) > abs(d.y) { d.y = 0 } else { d.x = 0 } }
                g.translation = d
            case .scale:
                let from = hypot(g.start.x - g.pivot.x, g.start.y - g.pivot.y)
                let to = hypot(point.x - g.pivot.x, point.y - g.pivot.y)
                g.scale = from > 1 ? max(0.05, to / from) : 1
            case .reflow:
                reflowText(to: point)
            case .endpoint:
                moveEndpoint(to: point, shift: shift)
            case .rotate:
                let a0 = atan2(g.start.y - g.pivot.y, g.start.x - g.pivot.x)
                let a1 = atan2(point.y - g.pivot.y, point.x - g.pivot.x)
                var angle = a1 - a0
                if shift { angle = (angle / (.pi / 12)).rounded() * (.pi / 12) }
                g.rotation = angle
            }
            gesture = g
        } else if let start = marqueeStart {
            marquee = CGRect(corner: start, to: point)
        }
    }

    private func selectUp(shift: Bool) {
        guard let editor, let player else { return }
        let size = videoRect.size
        if let g = gesture, g.changed {
            editor.applyGroupTransform(
                ids: g.ids, rotation: Double(g.rotation), scale: Double(g.scale),
                translation: g.translation, groupPivot: g.pivot, size: size, at: player.time
            )
        }
        if let marquee, marquee.width > 2 || marquee.height > 2 {
            let found = editor.drawings(in: marquee, size: size, time: player.time)
            editor.selection = shift ? editor.selection.union(found) : found
        }
        gesture = nil
        reflow = nil
        endpoint = nil
        marquee = nil
        marqueeStart = nil
    }

    /// The selection, if it is exactly one line or arrow layer: its id, the mark's
    /// id, both ends on screen, and the layer's full motion.
    private func singleArrowTarget(size: CGSize, time: Double)
        -> (drawingID: UUID, markID: UUID, ends: [CGPoint], bend: CGPoint, affine: CGAffineTransform?)? {
        guard let editor, editor.selection.count == 1, let id = editor.selection.first,
              editor.isShowing(id, at: time),
              let d = editor.drawing(id), !d.isGroup, d.marks.count == 1,
              let mark = d.marks.first, mark.kind.isStraight, mark.points.count >= 2 else { return nil }
        let affine = editor.screenAffine(of: id, at: time, size: size)
        func onScreen(_ x: Double, _ y: Double) -> CGPoint {
            let p = CGPoint(x: x * size.width, y: y * size.height)
            return affine.map { p.applying($0) } ?? p
        }
        let ends = [mark.points[0], mark.points[mark.points.count - 1]].map { onScreen($0.x, $0.y) }
        let mid = mark.bendPoint ?? .zero
        return (id, mark.id, ends, onScreen(mid.x, mid.y), affine)
    }

    /// Follows an arrow end with the pointer (Shift: 45 degree steps), or,
    /// for the bend dot (index -1), curves the arrow through the pointer.
    private func moveEndpoint(to point: CGPoint, shift: Bool) {
        guard let editor, let e = endpoint else { return }
        if e.index < 0 {
            let local = point.applying(e.toLocal)
            let size = videoRect.size
            editor.bendArrow(drawingID: e.drawingID, markID: e.markID,
                             through: CGPoint(x: local.x / size.width, y: local.y / size.height))
            return
        }
        var target = point
        if shift {
            let dx = point.x - e.other.x, dy = point.y - e.other.y
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let length = hypot(dx, dy)
            target = CGPoint(x: e.other.x + length * cos(angle), y: e.other.y + length * sin(angle))
        }
        let local = target.applying(e.toLocal)
        let size = videoRect.size
        let index = e.index == 0 ? 0 : (editor.drawing(e.drawingID)?.marks.first?.points.count ?? 2) - 1
        editor.setMarkPoint(drawingID: e.drawingID, markID: e.markID, index: index,
                            to: CGPoint(x: local.x / size.width, y: local.y / size.height))
    }

    /// The selected layer, if it is exactly one text mark, with its box
    /// edges (fractions of frame width, in the layer's own space).
    private func singleTextTarget(ids: Set<UUID>) -> (drawingID: UUID, mark: Mark, left: Double, right: Double)? {
        guard ids.count == 1, let editor,
              let id = ids.first, let drawing = editor.drawing(id),
              drawing.marks.count == 1, let mark = drawing.marks.first, mark.kind == .text,
              let anchor = mark.points.first else { return nil }
        let size = videoRect.size
        let width = mark.boxWidth ?? Double(Renderer.textBounds(mark, size: size).width / size.width)
        return (drawing.id, mark, anchor.x, anchor.x + width)
    }

    /// Follows a bottom handle: the dragged side moves, the other stays put.
    private func reflowText(to point: CGPoint) {
        guard let editor, let player, let r = reflow else { return }
        let size = videoRect.size
        // Into the layer's own space (groups around it included), so a
        // moved or turned layer still follows the pointer correctly.
        let local = editor.screenAffine(of: r.drawingID, at: player.time, size: size)
            .map { point.applying($0.inverted()) } ?? point
        let x = Double(local.x / size.width)
        let minimum = 0.04   // never narrower than a word or two
        if r.leftSide {
            let left = min(x, r.right - minimum)
            editor.setTextBox(drawingID: r.drawingID, markID: r.markID, left: left, width: r.right - left)
        } else {
            editor.setTextBox(drawingID: r.drawingID, markID: r.markID, left: r.left, width: max(minimum, x - r.left))
        }
    }

    /// True when `p` is inside the four-cornered shape (which may be turned).
    private func contains(_ quad: [CGPoint], _ p: CGPoint) -> Bool {
        let path = CGMutablePath()
        path.addLines(between: quad)
        path.closeSubpath()
        return path.contains(p)
    }

    // MARK: Helpers

    /// Shift: lines and arrows snap to 45 degrees, boxes and ellipses become square.
    private func constrained(from start: StrokePoint, to end: CGPoint, kind: Mark.Kind) -> CGPoint {
        let r = videoRect
        let dx = (end.x - start.x) * r.width
        let dy = (end.y - start.y) * r.height
        if kind.isStraight {
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let length = hypot(dx, dy)
            return CGPoint(x: start.x + length * cos(angle) / r.width,
                           y: start.y + length * sin(angle) / r.height)
        }
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: start.x + (dx < 0 ? -side : side) / r.width,
                       y: start.y + (dy < 0 ? -side : side) / r.height)
    }

    private func erase(at p: CGPoint) {
        guard let editor, let player else { return }
        editor.erase(at: local(p), size: videoRect.size, time: player.time)
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }
}
