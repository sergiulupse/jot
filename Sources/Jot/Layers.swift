//
//  Layers.swift
//  Layers inside layers: finding them, changing them, grouping them.
//
//  THE IDEA
//  --------------------------------------------------------------------------
//  The project holds a list of drawings. A GROUP is a drawing that holds its
//  own list of drawings (`children`) instead of marks. Groups can sit inside
//  groups. So every "find this layer" or "change this layer" has to look
//  through the whole tree, not just the top list. The helpers at the top of
//  this file do exactly that, and everything else in Jot uses them.
//
//  A group:
//    • is red on the timeline, and always spans its layers: it starts with
//      the first and ends with the last (`fitToChildren`, run after edits).
//    • takes the on-screen size of its layers (the renderer measures them).
//    • can be moved, turned, scaled and animated as one, on top of whatever
//      motion its layers already have.
//    • opens in place on the timeline (the little arrow) so its layers can
//      be edited, and can be DISPATCHED back into separate layers, with the
//      group's motion baked into each of them so nothing visibly jumps.
//

import CoreGraphics
import Foundation

// MARK: - Tree helpers

extension Array where Element == Drawing {
    /// Finds a layer anywhere in the tree.
    func find(_ id: UUID) -> Drawing? {
        for d in self {
            if d.id == id { return d }
            if let found = d.children?.find(id) { return found }
        }
        return nil
    }

    /// Changes a layer anywhere in the tree. Returns true if it was found.
    @discardableResult
    mutating func mutate(_ id: UUID, _ body: (inout Drawing) -> Void) -> Bool {
        for i in indices {
            if self[i].id == id {
                body(&self[i])
                return true
            }
            if var kids = self[i].children, kids.mutate(id, body) {
                self[i].children = kids
                return true
            }
        }
        return false
    }

    /// Removes layers anywhere in the tree. A group left empty goes too.
    mutating func remove(_ ids: Set<UUID>) {
        removeAll { ids.contains($0.id) }
        for i in indices {
            guard var kids = self[i].children else { continue }
            kids.remove(ids)
            self[i].children = kids
        }
        removeAll { $0.children?.isEmpty == true }
    }

    /// Inserts `new` right after the layer `id`, in the same list (so a copy
    /// of a layer inside a group stays in that group). False if not found.
    @discardableResult
    mutating func insert(_ new: [Drawing], after id: UUID) -> Bool {
        if let i = firstIndex(where: { $0.id == id }) {
            insert(contentsOf: new, at: i + 1)
            return true
        }
        for i in indices {
            if var kids = self[i].children, kids.insert(new, after: id) {
                self[i].children = kids
                return true
            }
        }
        return false
    }

    /// Moves layers up or down in the stack, each within its own list (a
    /// layer inside a group stays in that group). Later in the list is drawn
    /// on top, which is a higher row on the timeline. Several layers keep
    /// their order among themselves. False when nothing could move.
    @discardableResult
    mutating func reorder(_ ids: Set<UUID>, _ move: LayerMove) -> Bool {
        let before = map(\.id)
        switch move {
        case .up:
            for i in indices.dropLast().reversed()
            where ids.contains(self[i].id) && !ids.contains(self[i + 1].id) { swapAt(i, i + 1) }
        case .down:
            for i in indices.dropFirst()
            where ids.contains(self[i].id) && !ids.contains(self[i - 1].id) { swapAt(i, i - 1) }
        case .top:
            self = filter { !ids.contains($0.id) } + filter { ids.contains($0.id) }
        case .bottom:
            self = filter { ids.contains($0.id) } + filter { !ids.contains($0.id) }
        }
        var moved = before != map(\.id)
        for i in indices {
            guard var kids = self[i].children else { continue }
            if kids.reorder(ids, move) {
                self[i].children = kids
                moved = true
            }
        }
        return moved
    }

    /// The groups that contain `id`, outermost first. Empty for a top-level
    /// layer; nil when the layer does not exist.
    func ancestors(of id: UUID) -> [Drawing]? {
        for d in self {
            if d.id == id { return [] }
            if let path = d.children?.ancestors(of: id) { return [d] + path }
        }
        return nil
    }

    /// Every layer in the tree, groups and their contents, top list first.
    var flattened: [Drawing] {
        flatMap { [$0] + ($0.children?.flattened ?? []) }
    }
}

/// One way to change a layer's place in the stack.
enum LayerMove {
    case up, down, top, bottom
}

// MARK: - Editor: layers anywhere in the tree

extension Editor {

    func drawing(_ id: UUID) -> Drawing? {
        project.drawings.find(id)
    }

    /// Changes one layer wherever it lives, then lets every group re-fit
    /// itself around its layers.
    func update(_ id: UUID, _ body: (inout Drawing) -> Void) {
        project.drawings.mutate(id, body)
        fitGroups()
    }

    func fitGroups() {
        for i in project.drawings.indices where project.drawings[i].isGroup {
            project.drawings[i].fitToChildren()
        }
    }

    /// The motion of every group around a layer, combined, at `time`. A
    /// layer inside a group is drawn with this on top of its own motion.
    func parentAffine(of id: UUID, at time: Double, size: CGSize) -> CGAffineTransform? {
        guard let chain = project.drawings.ancestors(of: id), !chain.isEmpty else { return nil }
        var total = CGAffineTransform.identity
        var any = false
        // Inner groups apply first, outer groups last.
        for group in chain.reversed() {
            if let a = group.affine(at: time, size: size) {
                total = total.concatenating(a)
                any = true
            }
        }
        return any ? total : nil
    }

    /// The full transform from a layer's own drawing space to the screen.
    func screenAffine(of id: UUID, at time: Double, size: CGSize) -> CGAffineTransform? {
        guard let d = drawing(id) else { return nil }
        let own = d.affine(at: time, size: size)
        let parent = parentAffine(of: id, at: time, size: size)
        switch (own, parent) {
        case let (o?, p?): return o.concatenating(p)
        case let (o?, nil): return o
        case let (nil, p?): return p
        default: return nil
        }
    }

    /// A layer's selection box on screen, groups around it included.
    func screenCorners(of id: UUID, at time: Double, size: CGSize) -> [CGPoint] {
        guard let d = drawing(id) else { return [] }
        let local = Renderer.corners(d, at: time, size: size)
        guard let parent = parentAffine(of: id, at: time, size: size) else { return local }
        return local.map { $0.applying(parent) }
    }

    /// Is this layer on screen right now, and so are all the groups it is in?
    func isShowing(_ id: UUID, at time: Double) -> Bool {
        guard let d = drawing(id), d.isVisible(at: time),
              let chain = project.drawings.ancestors(of: id) else { return false }
        let top = chain.first?.id ?? id
        return chain.allSatisfy { $0.isVisible(at: time) } && project.drawings(at: time).contains { $0.id == top }
    }

    // MARK: Stacking order

    /// Moves the selected layers up or down the timeline's rows, which is
    /// also what covers what on the video. `from`: the row that was clicked;
    /// if it is not part of the selection, it becomes the selection.
    func moveLayers(_ move: LayerMove, from id: UUID? = nil) {
        if let id, !selection.contains(id) { selection = [id] }
        var drawings = project.drawings
        guard drawings.reorder(selection, move) else { return }   // already there
        checkpoint()
        project.drawings = drawings
    }

    /// Would `moveLayers` change anything? For greying out the controls.
    func canMoveLayers(_ move: LayerMove, from id: UUID? = nil) -> Bool {
        var drawings = project.drawings
        return drawings.reorder(id.map { selection.contains($0) ? selection : [$0] } ?? selection, move)
    }

    // MARK: Hide / show

    func toggleHidden(_ id: UUID) {
        checkpoint()
        update(id) { $0.hidden.toggle() }
        if drawing(id)?.hidden == true { selection.remove(id) }
    }

    // MARK: Group and dispatch

    /// ⌘G: wraps the selected top-level layers into one red group. The group
    /// spans their combined length and sits where the topmost of them was.
    func groupSelection() {
        let picked = project.drawings.enumerated().filter { selection.contains($0.element.id) }
        guard picked.count >= 2 else {
            if picked.count == 1 { alertMessage = "Select two or more layers to group them (Shift-click, drag a box, or ⌘A)." }
            return
        }
        checkpoint()
        var group = Drawing(start: 0, end: 0)
        group.children = picked.map(\.element)
        group.fitToChildren()
        let ids = Set(picked.map(\.element.id))
        let topmost = picked.map(\.offset).max() ?? project.drawings.count - 1
        let removedBefore = picked.filter { $0.offset < topmost }.count
        project.drawings.removeAll { ids.contains($0.id) }
        project.drawings.insert(group, at: max(0, min(project.drawings.count, topmost - removedBefore)))
        selection = [group.id]
    }

    /// ⇧⌘G: DISPATCH. Each selected group becomes separate layers again, in
    /// its place. Any motion the group had is baked into each layer, so the
    /// picture does not change at all.
    func ungroupSelection() {
        let groups = project.drawings.filter { selection.contains($0.id) && $0.isGroup }
        guard !groups.isEmpty else { return }
        checkpoint()
        let size = player.videoSize
        var released: Set<UUID> = []
        for group in groups {
            guard let index = project.drawings.firstIndex(where: { $0.id == group.id }) else { continue }
            let layers = (group.children ?? []).map { bake($0, into: group, size: size) }
            project.drawings.remove(at: index)
            project.drawings.insert(contentsOf: layers, at: index)
            released.formUnion(layers.map(\.id))
            expandedGroups.remove(group.id)
        }
        selection = released
    }

    /// Folds a group's motion into one of its layers, so the layer looks the
    /// same on its own as it did inside the group.
    ///
    /// The layer moves "around its pivot c, by its offset o"; the group then
    /// moves that around the group pivot g. Both together are still one move
    /// around c: rotations add, scales multiply, and the new offset is where
    /// the group sends (c + o), minus c. This is worked out at every key of
    /// either, which is exact on the keys and very close in between.
    func bake(_ layer: Drawing, into group: Drawing, size: CGSize) -> Drawing {
        guard !group.keys.isEmpty else { return layer }
        var result = layer
        if result.pivot == nil {
            let box = Renderer.bounds(layer, size: size, at: layer.start)
            guard !box.isNull else { return layer }
            result.pivot = StrokePoint(x: box.midX / size.width, y: box.midY / size.height)
        }
        let c = CGPoint(x: result.pivot!.x * size.width, y: result.pivot!.y * size.height)
        let g = CGPoint(x: (group.pivot?.x ?? 0.5) * size.width, y: (group.pivot?.y ?? 0.5) * size.height)
        var times = Set(group.keys.map(\.time)).union(layer.keys.map(\.time))
        if times.isEmpty { times = [layer.start] }

        result.keys = times.sorted().map { t in
            let own = layer.motion(at: t)
            let outer = group.motion(at: t)
            let vx = c.x + own.dx * size.width - g.x
            let vy = c.y + own.dy * size.height - g.y
            let cosR = cos(outer.rotation), sinR = sin(outer.rotation)
            let nx = (vx * cosR - vy * sinR) * outer.scale + g.x + outer.dx * size.width
            let ny = (vx * sinR + vy * cosR) * outer.scale + g.y + outer.dy * size.height
            return TransformKey(time: t,
                                dx: (nx - c.x) / size.width,
                                dy: (ny - c.y) / size.height,
                                rotation: own.rotation + outer.rotation,
                                scale: own.scale * outer.scale)
        }
        return result
    }

    var canGroup: Bool {
        project.drawings.filter { selection.contains($0.id) }.count >= 2
    }

    var canUngroup: Bool {
        project.drawings.contains { selection.contains($0.id) && $0.isGroup }
    }

    // MARK: Notes timing

    /// Timeline: move or stretch a note. A note that was a single moment
    /// becomes a range the first time you stretch it.
    func setNoteTiming(id: UUID, start: Double, end: Double) {
        guard let i = project.notes.firstIndex(where: { $0.id == id }) else { return }
        let apply = { (p: inout JotProject) in
            guard let i = p.notes.firstIndex(where: { $0.id == id }) else { return }
            p.notes[i].start = max(0, start)
            p.notes[i].end = max(end, start + self.player.frameDuration)
        }
        // A freeze note's bar IS inserted time, so moving or resizing it
        // moves everything after it (see `changeFreeze`).
        // Each step of a drag starts again from how things were when it began,
        // so a bar dragged over a drawing and back never picks it up.
        if project.notes[i].isFreeze {
            changeFreeze(noteID: id, from: noteDragBase, apply)
        } else {
            apply(&project)
        }
    }

    /// Replaces a note's words. Emptied text is ignored rather than wiping
    /// the note; delete it with its × instead.
    func updateNoteText(id: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let i = project.notes.firstIndex(where: { $0.id == id }),
              project.notes[i].text != trimmed else { return }
        checkpoint()
        project.notes[i].text = trimmed
    }

    /// Freeze tick on a note: its first frame is inserted, still, for the
    /// note's whole length, then the video plays on.
    func toggleFreeze(noteID: UUID) {
        guard let note = project.notes.first(where: { $0.id == noteID }), !note.isBlank else { return }
        if !note.isFreeze, project.blankPage(at: note.start) != nil {
            alertMessage = "This note is on a blank page, which already stands still. Drag the page's end to give it more time."
            return
        }
        checkpoint()
        changeFreeze(noteID: noteID) { p in
            guard let i = p.notes.firstIndex(where: { $0.id == noteID }) else { return }
            p.notes[i].freeze = p.notes[i].isFreeze ? nil : true
            // A note cut short by the end of the video gets its full time
            // back: a freeze brings its own.
            if p.notes[i].isFreeze, let end = p.notes[i].end,
               end >= self.player.duration - Timing.epsilon {
                p.notes[i].end = max(end, p.notes[i].start + JotProject.captionHold)
            }
        }
    }

    /// Makes a change to ONE freeze note (turn it on or off, move it,
    /// resize it, delete it) while keeping every other drawing, key and note
    /// on the footage it was drawn on.
    ///
    /// Why this is needed: everything is stored in timeline time, and a
    /// freeze inserts time. Turning on a 3 s freeze at 0:15 pushes the
    /// footage after 0:15 three seconds later on the timeline, so every
    /// annotation after it has to move three seconds later too, or it would
    /// end up over the wrong picture. Annotations INSIDE a hold stay at the
    /// same place within that hold.
    ///
    /// `from`: work from this earlier state instead of the current one.
    func changeFreeze(noteID: UUID, from base: JotProject? = nil, _ change: (inout JotProject) -> Void) {
        let project = base ?? self.project
        let before = EditMap(holds: project.freezes)
        // The other holds, as if this note had none: where its new start
        // falls on THAT map is the footage moment it will freeze.
        let others = EditMap(holds: project.freezes.filter { $0.note != noteID })
        let oldHold = before.pauses.first { $0.note == noteID }

        var p = project
        change(&p)

        // Every hold after the change, by the footage it freezes.
        // (Each keeps its timeline order, so holds that freeze the same
        // frame back to back never swap places.)
        var sources = before.pauses.filter { $0.note != noteID }.map { ($0.source, $0.length, $0.note, $0.start) }
        // (A hold turned on exactly where another starts goes FIRST: the
        // hair of order below puts it ahead of the one already there.)
        let changed = p.notes.first { $0.id == noteID }
        if let changed, changed.isFreeze {
            sources.append((others.source(at: changed.start), max(0.04, changed.length), noteID, changed.start - 1e-6))
        }
        let after = EditMap(sources: sources)

        // Where the changed note itself ends up.
        let old = project.notes.first { $0.id == noteID }
        let oldStart = old?.start
        let oldEnd = old.map { $0.end ?? $0.start + JotProject.captionHold }
        var newStart: Double?
        var newEnd: Double?
        if let hold = after.pauses.first(where: { $0.note == noteID }) {
            (newStart, newEnd) = (hold.start, hold.end)          // still (or now) a freeze
        } else if changed != nil, let oldHold {
            // Freeze turned off. Its start is the seam where any freeze right
            // before it on the same frame ENDS, so it stays after that one.
            newStart = after.place(before.anchor(oldHold.start, isEnd: true))
            newEnd = newStart! + oldHold.length
        } else if let changed {
            (newStart, newEnd) = (changed.start, changed.end ?? changed.start + JotProject.captionHold)
        } else if let oldStart, let oldEnd {
            newStart = after.place(before.anchor(oldStart, isEnd: true))   // deleted
            newEnd = newStart! + (oldEnd - oldStart)
        }

        // Whatever sat INSIDE the changed note's freeze travels with it,
        // keeping its place: the drawings made on a frozen frame stay on
        // that note when it is turned off and on, moved or resized. Everything
        // else keeps its footage, so a new freeze never pulls in what was
        // drawn on the moving video after it.
        // `isEnd`: an end belongs to what it closes. `owned`: the thing this
        // time belongs to already STARTS under the note, so it goes along
        // whatever else its end happens to overlap.
        let carry = { (t: Double, isEnd: Bool, owned: Bool) -> Double? in
            guard oldHold != nil || owned, let s0 = oldStart, let e0 = oldEnd, let ns = newStart, let ne = newEnd else { return nil }
            func within(_ a: Double, _ b: Double) -> Bool {
                isEnd ? (t > a + Timing.epsilon && t <= b + Timing.epsilon)
                      : (t >= a - Timing.epsilon && t < b - Timing.epsilon)
            }
            // Something that starts inside ANOTHER note's freeze belongs to
            // that freeze.
            let elsewhere = !owned && before.pauses.contains { $0.note != noteID && within($0.start, $0.end) }
            guard within(s0, e0), !elsewhere else { return nil }
            // What fills a blank page to its end keeps filling it.
            if isEnd, old?.isBlank == true, abs(t - e0) <= Timing.epsilon { return ne }
            return ns + min(max(0, t - s0), ne - ns)
        }
        // A blank page goes IN FRONT of its frame: what begins on that frame
        // of the video stays with the video, after the page.
        let page = changed?.isBlank == true ? after.pauses.first { $0.note == noteID } : nil
        let offPage = { (t: Double) -> Double in
            guard let page, t >= page.start - Timing.epsilon, t < page.end - Timing.epsilon else { return t }
            return page.end
        }
        let move = { (t: Double) in carry(t, false, false) ?? offPage(after.place(before.anchor(t))) }
        let moveEnd = { (t: Double, owned: Bool) in
            carry(t, true, owned) ?? after.place(before.anchor(t, isEnd: true))
        }
        /// Which freeze note a layer belongs to right now. A layer that was
        /// carried off with a freeze turned OFF keeps that note while it
        /// still starts under it; otherwise it is the freeze it starts in.
        func owner(_ d: Drawing) -> UUID? {
            if let o = d.heldBy, let n = project.notes.first(where: { $0.id == o }), !n.isFreeze,
               d.start >= n.start - Timing.epsilon,
               d.start < (n.end ?? n.start + JotProject.captionHold) - Timing.epsilon {
                return o
            }
            return before.pause(at: d.start)?.note
        }
        /// A layer decides by its START: if it belongs to the changed note
        /// (or, with no owner, starts under it), the whole layer, keys and
        /// children too, goes with the note. A layer that belongs to ANOTHER
        /// note is never carried off by this one.
        func remap(_ d: Drawing) -> Drawing {
            let o = owner(d)
            let owned = o == noteID || (o == nil && carry(d.start, false, false) != nil)
            let general = { (t: Double) in offPage(after.place(before.anchor(t))) }
            var c = d
            if owned {
                c.start = carry(d.start, false, true) ?? general(d.start)
                c.end = max(c.start, moveEnd(d.end, true))
                c.keys = d.keys.map { var k = $0; k.time = carry(k.time, false, true) ?? general(k.time); return k }
            } else if o != nil {
                c.start = general(d.start)
                c.end = max(c.start, after.place(before.anchor(d.end, isEnd: true)))
                c.keys = d.keys.map { var k = $0; k.time = general(k.time); return k }
            } else {
                c.start = move(d.start)
                c.end = max(c.start, moveEnd(d.end, false))
                c.keys = d.keys.map { var k = $0; k.time = move(k.time); return k }
            }
            // Remember the freeze it now sits in (the changed note keeps it
            // even when turned off, see `owner`).
            c.heldBy = owned && changed != nil ? noteID : (o == noteID ? nil : o)
            c.children = d.children?.map(remap)
            return c
        }

        p.drawings = p.drawings.map(remap)
        for i in p.notes.indices {
            if let hold = after.pauses.first(where: { $0.note == p.notes[i].id }) {
                p.notes[i].start = hold.start
                p.notes[i].end = hold.end
            } else if p.notes[i].id == noteID, oldHold != nil, let newStart, let newEnd {
                // Freeze turned off: the note starts on its frame, same length.
                p.notes[i].start = newStart
                p.notes[i].end = newEnd
            } else if p.notes[i].id != noteID {
                let owned = carry(p.notes[i].start, false, false) != nil
                p.notes[i].start = move(p.notes[i].start)
                p.notes[i].end = p.notes[i].end.map { moveEnd($0, owned) }
            }
        }
        self.project = p
    }

    // MARK: Snapping

    /// The times a dragged edge can snap to: the start and end of every
    /// other layer on every row (inside groups too), every note, the
    /// playhead, and both ends of the video.
    /// `playhead` is where the playhead was when the drag BEGAN: while you
    /// drag, the video follows the bar, so the live playhead would just be
    /// the bar's own position and make it stick to itself.
    func snapTargets(excluding id: UUID?, playhead: Double) -> [Double] {
        var excluded: Set<UUID> = []
        if let id, let d = drawing(id) {
            excluded = Set(([d] + (d.children?.flattened ?? [])).map(\.id))
        }
        let layers = project.drawings.flattened.filter { !excluded.contains($0.id) }
        let notes = project.notes.filter { $0.id != id }
        return layers.flatMap { [$0.start, $0.end] }
            + notes.flatMap { [$0.start, $0.end ?? $0.start + JotProject.captionHold] }
            + [playhead, 0, player.duration]
    }
}

// MARK: - Text styling (the inspector strip)

extension Editor {

    /// Every selected text: (layer, mark). Inside groups too.
    var selectedTexts: [(drawingID: UUID, mark: Mark)] {
        project.drawings.flattened
            .filter { selection.contains($0.id) }
            .flatMap { d in d.marks.filter { $0.kind == .text }.map { (d.id, $0) } }
    }

    /// Text size in pixels of the video (what the inspector shows).
    func textPixels(_ mark: Mark) -> Double {
        mark.width * 6 * Double(player.videoSize.height)
    }

    /// One undo step per burst of styling: scrolling or sliding for a while
    /// counts as one change, not one per tick.
    func styleCheckpoint() {
        let now = Date()
        if now.timeIntervalSince(lastStyleChange) > 0.8 { checkpoint() }
        lastStyleChange = now
    }

    func setTextSize(pixels: Double) {
        let height = max(1, Double(player.videoSize.height))
        let width = min(max(pixels, 6), 600) / (6 * height)
        restyleTexts { $0.width = width }
    }

    /// The words' own colour (not the drawing colour in the palette).
    func setTextColour(_ colour: RGBA) {
        restyleTexts { $0.color = colour }
    }

    func setTextBackground(colour: RGBA? = nil, opacity: Double? = nil) {
        restyleTexts { mark in
            var bg = mark.background ?? RGBA(r: 0, g: 0, b: 0, a: 0)
            if let colour { bg.r = colour.r; bg.g = colour.g; bg.b = colour.b }
            if let opacity { bg.a = min(max(opacity, 0), 1) }
            // Picking a colour with the box still invisible: show it.
            if colour != nil && opacity == nil && bg.a < 0.05 { bg.a = 0.8 }
            mark.background = bg
        }
    }

    private func restyleTexts(_ change: (inout Mark) -> Void) {
        let targets = selectedTexts
        guard !targets.isEmpty else { return }
        styleCheckpoint()
        for (drawingID, mark) in targets {
            project.drawings.mutate(drawingID) { d in
                guard let i = d.marks.firstIndex(where: { $0.id == mark.id }) else { return }
                change(&d.marks[i])
            }
        }
    }
}
