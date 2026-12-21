//
//  Model.swift
//  The data Jot keeps about a video: drawings, the marks inside them, and notes.
//
//  THE SHAPE OF IT
//  --------------------------------------------------------------------------
//  A video has many Drawings. A Drawing is a group of marks (pen strokes,
//  arrows, boxes, text) that appears on screen from `start` to `end`, in
//  seconds. That window is the purple bar you drag on the timeline.
//
//  Drawings made in frame-by-frame mode are flagged `isFrameKey`. They behave
//  like animation keys: each one holds for a few frames, and drawing a new key
//  cuts the previous one short so they never overlap. That is the "almost
//  animation" mode.
//
//  Notes are typed feedback pinned to a moment, or to a range.
//
//  WHY EVERYTHING IS NORMALISED
//  --------------------------------------------------------------------------
//  Every position is stored as a fraction of the video frame (0 to 1, top-left
//  origin), and every line width as a fraction of the video height. So a stroke
//  drawn in a small window lands in exactly the same spot, at exactly the same
//  thickness, when it is burned into a 4K export. One set of numbers, any size.
//
//  All of this is Codable, which is how it becomes the .jot sidecar file.
//

import CoreGraphics
import Foundation

/// Tiny tolerance for comparing times. Frames are ~0.04s apart, so 0.0001s
/// absorbs floating point noise without ever confusing two frames.
enum Timing {
    static let epsilon = 1e-4
}

// MARK: - Colour

/// A colour that can be saved to JSON. SwiftUI's Color and AppKit's NSColor
/// cannot be encoded directly, so we keep plain sRGB numbers.
struct RGBA: Codable, Hashable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double = 1

    var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// The swatches in the colour popover, also mapped to keys 1 to 9.
    /// Bright, saturated, and readable over most footage.
    static let palette: [RGBA] = [
        RGBA(r: 1.00, g: 0.23, b: 0.19),   // red
        RGBA(r: 1.00, g: 0.58, b: 0.00),   // orange
        RGBA(r: 1.00, g: 0.84, b: 0.04),   // yellow
        RGBA(r: 0.20, g: 0.84, b: 0.29),   // green
        RGBA(r: 0.19, g: 0.78, b: 0.98),   // cyan
        RGBA(r: 0.04, g: 0.52, b: 1.00),   // blue
        RGBA(r: 0.79, g: 0.71, b: 0.95),   // lavender
        RGBA(r: 1.00, g: 1.00, b: 1.00),   // white
        RGBA(r: 0.05, g: 0.05, b: 0.05)    // black
    ]
}

// MARK: - Tools

/// What the pointer does on the video. Each tool has an SF Symbol for the
/// palette and a single-letter shortcut.
enum Tool: String, CaseIterable, Identifiable {
    case select, pen, highlighter, line, arrow, rectangle, ellipse, text, eraser

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .text: "textformat"
        case .eraser: "eraser"
        }
    }

    var title: String {
        switch self {
        case .select: "Select, move, rotate, scale"
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .line: "Line: click where it starts, click where it ends"
        case .arrow: "Arrow"
        case .rectangle: "Box"
        case .ellipse: "Ellipse"
        case .text: "Text"
        case .eraser: "Eraser"
        }
    }

    /// The keyboard letter that selects this tool.
    var key: Character {
        switch self {
        case .select: "v"
        case .pen: "p"
        case .highlighter: "h"
        case .line: "i"
        case .arrow: "a"
        case .rectangle: "r"
        case .ellipse: "o"
        case .text: "t"
        case .eraser: "e"
        }
    }

    /// The kind of mark this tool produces. Select and eraser make none.
    var markKind: Mark.Kind? {
        switch self {
        case .select: nil
        case .pen: .pen
        case .highlighter: .highlighter
        case .line: .line
        case .arrow: .arrow
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .text: .text
        case .eraser: nil
        }
    }
}

// MARK: - Marks and drawings

/// One sample of a pen stroke. `p` is pen pressure from 0 to 1. A mouse or
/// trackpad always reports 1, so the line keeps its full width.
struct StrokePoint: Codable, Hashable {
    var x: Double
    var y: Double
    var p: Double = 1
}

/// A single thing drawn on the frame.
struct Mark: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case pen, highlighter, line, arrow, rectangle, ellipse, text

        /// Two ends and an optional bend: a line is an arrow without a head.
        var isStraight: Bool { self == .line || self == .arrow }
    }

    var id = UUID()
    var kind: Kind
    var color: RGBA
    /// Line width as a fraction of video height. Text size is derived from it.
    var width: Double
    /// Pen and highlighter: the whole path.
    /// Line, arrow, box, ellipse: exactly two points, start and end of the drag.
    /// Text: one point, the top-left corner of the text.
    var points: [StrokePoint]
    var text: String? = nil
    /// Text only: how wide the text box is, as a fraction of the frame
    /// width. Words wrap inside it and flow downwards. nil means
    /// "no box": the text runs on one line per paragraph (older projects).
    var boxWidth: Double? = nil
    /// Text only: the rounded box behind the words. Its alpha is the
    /// opacity slider. nil or alpha 0: no box, just the dark outline.
    var background: RGBA? = nil
    /// Lines and arrows only: the pull that bends them into a curve.
    /// nil is straight. Stored as the control point of a quadratic curve, but
    /// edited through the round dot that sits ON the curve (`bendPoint`).
    var control: StrokePoint? = nil
}

extension Mark {
    /// The middle of the arrow, on the curve itself: halfway along a
    /// quadratic curve is ¼ start + ½ control + ¼ end. This is where the
    /// round bend dot sits.
    var bendPoint: CGPoint? {
        guard kind.isStraight, let a = points.first, let b = points.last else { return nil }
        guard let c = control else { return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        return CGPoint(x: 0.25 * a.x + 0.5 * c.x + 0.25 * b.x,
                       y: 0.25 * a.y + 0.5 * c.y + 0.25 * b.y)
    }

    /// Bends the arrow so its middle passes through `point` (fractions of
    /// the frame). Dragged back to within `straighten` of the straight line,
    /// it snaps straight again.
    mutating func bend(through point: CGPoint, straighten: Double) {
        guard kind.isStraight, let a = points.first, let b = points.last else { return }
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        if hypot(point.x - mid.x, point.y - mid.y) < straighten {
            control = nil
            return
        }
        // The control point that puts the curve's middle exactly on `point`.
        control = StrokePoint(x: 2 * point.x - mid.x, y: 2 * point.y - mid.y)
    }
}

/// A group of marks with a time window. This is what the timeline bars show.
///
/// A drawing is also a LAYER: it can be moved, rotated and scaled as a whole,
/// and those changes can be animated with `keys` (see Motion below). The
/// marks themselves never change when you move the layer; the transform is
/// applied on top when drawing. That keeps the original strokes clean and
/// makes "Clear Motion" a lossless undo of all movement.
struct Drawing: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double
    var end: Double
    var marks: [Mark] = []
    /// Made in frame-by-frame mode: behaves like an animation key.
    var isFrameKey = false
    /// Move / rotate / scale keys, sorted by time. Empty means "not moved".
    var keys: [TransformKey] = []
    /// The point the layer rotates and scales around, fixed the first time
    /// it is transformed so adding strokes later never makes it jump.
    var pivot: StrokePoint?
    /// Switched off with the eye icon: not drawn on screen, not exported.
    var hidden = false
    /// Set for a GROUP: the layers inside it. A group has no marks of its
    /// own; it draws its children, and its own motion keys move, turn and
    /// scale all of them together on top of their own animation.
    var children: [Drawing]?
    /// The freeze note this layer was drawn in, remembered so that turning
    /// that freeze off and on again brings the layer back with it, even when
    /// another freeze sits on exactly the same spot. Refreshed every time a
    /// freeze changes; nil for layers on moving footage.
    var heldBy: UUID?

    enum CodingKeys: String, CodingKey {
        case id, start, end, marks, isFrameKey, keys, pivot, hidden, children, heldBy
    }

    var isGroup: Bool { children != nil }

    /// On screen from `start` up to, but not including, `end`, and not
    /// hidden with the eye icon.
    func isVisible(at time: Double) -> Bool {
        !hidden && time >= start - Timing.epsilon && time < end - Timing.epsilon
    }

    /// True when anything in this layer (or inside it) actually moves, so
    /// the exporter knows it must redraw it on every frame.
    var isAnimated: Bool {
        keys.count > 1 || (children ?? []).contains { $0.isAnimated }
    }

    /// A group's length follows its layers: it starts with the first and
    /// ends with the last, whenever they change.
    mutating func fitToChildren() {
        guard var kids = children, !kids.isEmpty else { return }
        for i in kids.indices { kids[i].fitToChildren() }
        children = kids
        start = kids.map(\.start).min() ?? start
        end = kids.map(\.end).max() ?? end
    }

    /// The layer's position, rotation and scale at a moment, eased between
    /// keys. Before the first key it holds the first; after the last, the last.
    func motion(at time: Double) -> Motion {
        // Keys are kept in time order, except for a moment while one is
        // being dragged past another; sorting here keeps that moment smooth.
        let keys = self.keys.sorted { $0.time < $1.time }
        guard let first = keys.first, let last = keys.last else { return .identity }
        if time <= first.time { return Motion(first) }
        if time >= last.time { return Motion(last) }
        let upper = keys.firstIndex { $0.time > time } ?? keys.count - 1
        let a = keys[upper - 1]
        let b = keys[upper]
        let span = b.time - a.time
        guard span > 0 else { return Motion(b) }
        let u = (time - a.time) / span
        let eased = u * u * (3 - 2 * u)   // smoothstep: slow out, slow in
        return Motion(
            dx: a.dx + (b.dx - a.dx) * eased,
            dy: a.dy + (b.dy - a.dy) * eased,
            rotation: a.rotation + (b.rotation - a.rotation) * eased,
            scale: a.scale + (b.scale - a.scale) * eased
        )
    }

    /// The transform to apply when drawing at `time` into a frame of `size`,
    /// or nil when the layer has never been moved.
    func affine(at time: Double, size: CGSize) -> CGAffineTransform? {
        guard !keys.isEmpty else { return nil }
        let pivotPoint = CGPoint(x: (pivot?.x ?? 0.5) * size.width,
                                 y: (pivot?.y ?? 0.5) * size.height)
        return motion(at: time).affine(pivot: pivotPoint, size: size)
    }
}

extension Drawing {
    /// Hand-written decoding so .jot files saved before motion existed still
    /// open: any field that is missing simply takes its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        marks = try c.decodeIfPresent([Mark].self, forKey: .marks) ?? []
        isFrameKey = try c.decodeIfPresent(Bool.self, forKey: .isFrameKey) ?? false
        keys = try c.decodeIfPresent([TransformKey].self, forKey: .keys) ?? []
        pivot = try c.decodeIfPresent(StrokePoint.self, forKey: .pivot)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        children = try c.decodeIfPresent([Drawing].self, forKey: .children)
        heldBy = try c.decodeIfPresent(UUID.self, forKey: .heldBy)
    }
}

// MARK: - Motion

/// One animation key for a whole drawing.
/// Offsets are fractions of the frame (like everything else), rotation is in
/// radians (positive turns clockwise on screen), scale 1 is original size.
struct TransformKey: Codable, Hashable {
    var time: Double
    var dx: Double = 0
    var dy: Double = 0
    var rotation: Double = 0
    var scale: Double = 1
}

/// A position / rotation / scale, at one instant.
struct Motion: Equatable {
    var dx: Double = 0
    var dy: Double = 0
    var rotation: Double = 0
    var scale: Double = 1

    static let identity = Motion()

    init(dx: Double = 0, dy: Double = 0, rotation: Double = 0, scale: Double = 1) {
        self.dx = dx
        self.dy = dy
        self.rotation = rotation
        self.scale = scale
    }

    init(_ key: TransformKey) {
        self.init(dx: key.dx, dy: key.dy, rotation: key.rotation, scale: key.scale)
    }

    /// Read right to left: move the pivot to the origin, scale, rotate,
    /// then put it back, shifted by the offset.
    func affine(pivot: CGPoint, size: CGSize) -> CGAffineTransform {
        CGAffineTransform(translationX: pivot.x + dx * size.width, y: pivot.y + dy * size.height)
            .rotated(by: rotation)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -pivot.x, y: -pivot.y)
    }
}

/// Typed feedback, pinned to a moment or a range.
struct Note: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double
    /// nil for a single moment. A point note still shows as a caption for
    /// `JotProject.captionHold` seconds so it can be read.
    var end: Double?
    var text: String
    var created = Date()
    /// FREEZE: the note's first frame is INSERTED, still and silent, for the
    /// whole length of its blue bar; then the video plays on from that frame.
    /// Nothing is skipped: the timeline and the export get longer by the
    /// hold, and the playhead strip shows the hold in yellow.
    /// Optional so older files still open.
    var freeze: Bool? = nil

    var isFreeze: Bool { freeze == true }

    /// BLANK PAGE: a freeze that shows an empty white page instead of the
    /// video, to draw on. It has no words. Being a freeze, it inserts its
    /// own time and everything after it keeps its footage. Optional so older
    /// files still open.
    var blank: Bool? = nil

    var isBlank: Bool { blank == true }

    /// How long the note stays up (for a freeze: how long the frame holds).
    var length: Double { (end ?? start + JotProject.captionHold) - start }
}

// MARK: - The sidecar document

/// Everything Jot saves next to a video, as `clip.mp4.jot`.
struct JotProject: Codable {
    /// 1: times were footage times. 2: times are TIMELINE times (footage
    /// plus inserted freeze holds). Older files are converted on open.
    static let currentVersion = 2
    var version = JotProject.currentVersion
    var videoFileName: String
    /// Full path of the video when last saved. Optional, so older projects
    /// still open; lets a project saved in another folder find its video.
    var videoPath: String?
    var drawings: [Drawing] = []
    var notes: [Note] = []

    /// How long a point note stays on screen as a caption.
    static let captionHold: Double = 3

    var isEmpty: Bool { drawings.isEmpty && notes.isEmpty }

    /// The note to show as a caption at a given time. When several overlap,
    /// the most recent one wins, so a new remark replaces an older one.
    /// Freeze notes show like any other note, over their own bar.
    func captionNote(at time: Double) -> Note? {
        let page = blankPage(at: time)
        return notes
            .filter { note in
                guard !note.isBlank, page.map({ note.start >= $0.start - Timing.epsilon }) ?? true else { return false }
                let end = note.end ?? note.start + JotProject.captionHold
                return time >= note.start - Timing.epsilon && time < end - Timing.epsilon
            }
            .max(by: { $0.start < $1.start })
    }

    /// The notes with words, without the blank pages.
    var writtenNotes: [Note] { notes.filter { !$0.isBlank } }

    /// The blank page on screen at a moment, if any.
    func blankPage(at time: Double) -> Note? {
        notes.first {
            $0.isBlank && time >= $0.start - Timing.epsilon && time < $0.start + $0.length - Timing.epsilon
        }
    }

    /// The top-level layers on screen at a moment. A blank page starts
    /// clean: a layer already running on the video before it steps aside
    /// for the page and comes back after.
    func drawings(at time: Double) -> [Drawing] {
        let page = blankPage(at: time)
        return drawings.filter { d in
            d.isVisible(at: time) && (page.map { d.start >= $0.start - Timing.epsilon } ?? true)
        }
    }

    /// Every frame hold, in time order: (the frame it holds, where its bar
    /// ends, which note).
    var freezes: [FreezeHold] {
        notes.filter(\.isFreeze)
            .map { FreezeHold(time: $0.start, end: $0.start + max(0.04, $0.length), note: $0.id) }
            .sorted { $0.time < $1.time }
    }
}

/// One freeze note, reduced to what playback and export need.
struct FreezeHold: Equatable, Sendable {
    /// The moment whose frame is held (the note's start).
    var time: Double
    /// Where the hold ends (the end of the note's bar).
    var end: Double
    var note: UUID
}

// MARK: - Timeline clock vs footage clock

/// Freeze notes insert time. The TIMELINE clock (what you see and edit, and
/// what the export plays) is the footage clock plus every inserted hold.
/// This converts between the two.
///
///   footage:   ----A--------B----------
///   timeline:  ----A[hold A]A--------B[hold B]B---
///
/// Inside a hold the footage clock stands still on the frozen frame.
struct EditMap: Sendable {
    struct Pause: Sendable, Equatable {
        var note: UUID
        /// Timeline time the hold begins and ends (the note's bar).
        var start: Double
        var end: Double
        /// The footage moment that is frozen.
        var source: Double
        /// Total hold time inserted before this one.
        var offsetBefore: Double
        var length: Double { end - start }
    }

    private(set) var pauses: [Pause] = []
    /// All inserted time.
    var total: Double { pauses.last.map { $0.offsetBefore + $0.length } ?? 0 }

    init() {}

    /// From freeze notes on the timeline clock. A freeze that starts inside
    /// another one's hold adds no time of its own.
    init(holds: [FreezeHold]) {
        var offset = 0.0
        var lastEnd = -Double.infinity
        for h in holds.sorted(by: { $0.time < $1.time }) where h.time >= lastEnd - Timing.epsilon {
            let length = max(0.04, h.end - h.time)
            pauses.append(Pause(note: h.note, start: h.time, end: h.time + length,
                                source: h.time - offset, offsetBefore: offset))
            offset += length
            lastEnd = h.time + length
        }
    }

    /// From frozen footage moments and hold lengths. `order` settles holds
    /// that freeze the SAME frame (a note posted right where the previous
    /// one ends): they stay in that order, back to back.
    init(sources: [(source: Double, length: Double, note: UUID, order: Double)]) {
        var offset = 0.0
        let sorted = sources.sorted {
            abs($0.source - $1.source) > Timing.epsilon ? $0.source < $1.source : $0.order < $1.order
        }
        for s in sorted {
            let start = s.source + offset
            pauses.append(Pause(note: s.note, start: start, end: start + s.length,
                                source: s.source, offsetBefore: offset))
            offset += s.length
        }
    }

    /// The hold the timeline is in at `t`, if any.
    func pause(at t: Double) -> Pause? {
        pauses.first { t >= $0.start - Timing.epsilon && t < $0.end - Timing.epsilon }
    }

    /// Hold time inserted before footage segment `k` (after k holds).
    func offset(afterHolds k: Int) -> Double {
        k <= 0 || pauses.isEmpty ? 0 : pauses[min(k, pauses.count) - 1].offsetBefore + pauses[min(k, pauses.count) - 1].length
    }

    /// The footage moment shown at timeline time `t` (inside a hold: the
    /// frozen moment).
    func source(at t: Double) -> Double {
        var offset = 0.0
        for p in pauses {
            if t < p.start - Timing.epsilon { break }
            if t < p.end - Timing.epsilon { return p.source }
            offset = p.offsetBefore + p.length
        }
        return t - offset
    }

    /// The timeline time of a footage moment. A moment exactly on a frozen
    /// frame lands at the START of its hold, unless `resumedAfter` names
    /// that hold (then it is where the footage carries on, the hold's end).
    func edit(at s: Double, resumedAfter: UUID? = nil) -> Double {
        // Right after a named hold: past it, and past every hold before it,
        // even ones that freeze the same frame.
        if let named = resumedAfter,
           let p = pauses.first(where: { $0.note == named }),
           abs(p.source - s) <= Timing.epsilon {
            return s + p.offsetBefore + p.length
        }
        var offset = 0.0
        for p in pauses {
            guard s > p.source + Timing.epsilon else { break }
            offset = p.offsetBefore + p.length
        }
        return s + offset
    }

    /// Every timeline moment that shows footage moment `s`: a single instant,
    /// or, when holds freeze that frame, from the first hold's start to where
    /// the footage carries on after the last one.
    func shown(_ s: Double) -> ClosedRange<Double> {
        let first = edit(at: s)
        let last = pauses.last { abs($0.source - s) <= Timing.epsilon }?.end ?? first
        return first...max(first, last)
    }

    // MARK: Keeping annotations on their footage

    /// Where a timeline moment sits, in terms that survive holds being
    /// added, removed or resized: a footage moment, or a spot inside a hold.
    enum Anchor {
        case footage(Double, resumedAfter: UUID?)
        case held(note: UUID, offset: Double, source: Double)
    }

    /// `isEnd`: this is where something STOPS. An end that sits exactly on
    /// the seam between two back-to-back holds belongs to the hold that
    /// ends there, not the one that starts there.
    func anchor(_ t: Double, isEnd: Bool = false) -> Anchor {
        let ending = pauses.first { abs($0.end - t) <= Timing.epsilon }
        if isEnd, let ending { return .footage(ending.source, resumedAfter: ending.note) }
        if let p = pause(at: t) { return .held(note: p.note, offset: t - p.start, source: p.source) }
        return .footage(source(at: t), resumedAfter: ending?.note)
    }

    func place(_ a: Anchor) -> Double {
        switch a {
        case let .footage(s, resumed):
            return edit(at: s, resumedAfter: resumed)
        case let .held(note, offset, source):
            if let p = pauses.first(where: { $0.note == note }) { return p.start + min(offset, p.length) }
            return edit(at: source)   // its hold is gone: back onto that frame
        }
    }
}

extension Drawing {
    /// Moves every time in this layer (and its children and keys) through
    /// `move`, used when freeze holds change. Ends go through `moveEnd`
    /// (see `EditMap.anchor(_:isEnd:)`).
    func retimed(_ move: (Double) -> Double, end moveEnd: ((Double) -> Double)? = nil) -> Drawing {
        var d = self
        d.start = move(start)
        d.end = max(d.start, moveEnd.map { $0(end) } ?? move(end))
        d.keys = keys.map { var k = $0; k.time = move($0.time); return k }
        d.children = children?.map { $0.retimed(move, end: moveEnd) }
        return d
    }
}

extension JotProject {
    /// Converts a version 1 file (footage times; each freeze note's bar sat
    /// on the footage AFTER its frozen frame) to timeline times.
    func migratedToTimeline() -> JotProject {
        var p = self
        p.version = JotProject.currentVersion
        guard version < 2 else { return p }
        let map = EditMap(sources: notes.filter(\.isFreeze).map { ($0.start, max(0.04, $0.length), $0.id, $0.start) })
        let move = { (t: Double) in map.edit(at: t) }
        p.drawings = drawings.map { $0.retimed(move) }
        for i in p.notes.indices {
            if let hold = map.pauses.first(where: { $0.note == p.notes[i].id }) {
                p.notes[i].start = hold.start
                p.notes[i].end = hold.end
            } else {
                p.notes[i].start = move(p.notes[i].start)
                p.notes[i].end = p.notes[i].end.map(move)
            }
        }
        return p
    }
}

/// Things that can go wrong, phrased for a person rather than a log.
enum JotError: LocalizedError {
    case noVideoTrack
    case cannotRender
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "This file has no video track."
        case .cannotRender: "Could not draw the annotations for this frame."
        case .exportFailed(let reason): "Export failed: \(reason)"
        }
    }
}

/// Formats seconds as m:ss.mmm, the way review tools show time.
func timecode(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00.000" }
    let totalMillis = Int((seconds * 1000).rounded())
    let minutes = totalMillis / 60_000
    let secs = (totalMillis / 1000) % 60
    let millis = totalMillis % 1000
    return String(format: "%d:%02d.%03d", minutes, secs, millis)
}
