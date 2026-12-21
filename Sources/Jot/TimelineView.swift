//
//  TimelineView.swift
//  The scrub bar, the notes track, and the layer list: one row per layer.
//
//  THE LAYOUT
//  --------------------------------------------------------------------------
//      [ Layers   Snap ] [ scrub bar ......................................]
//      [ Notes         ] [ blue note bars ..................................]
//      [ 👁 ▸ ● Group  ] [ red group bar ...................................]
//      [ 👁   ● Arrow  ] [ lavender layer bar ◆ ◆ ..........................]
//
//  The left column is the layer list: the eye hides or shows a layer (a
//  hidden layer is not exported either), the arrow opens a group in place
//  so its layers can be edited, and clicking the name selects the layer.
//  The top row is the layer drawn on top, like any layers panel.
//
//  WHAT THE BARS DO
//  --------------------------------------------------------------------------
//  Layer bars:   drag the middle to slide in time, the ends to trim.
//                Red group bars always span their layers; drag to slide all.
//  Diamonds:     motion keys. Drag to retime (onto another key replaces it),
//                click to jump, Option-click to delete.
//  Note bars:    a note starts where the playhead was. Drag to move it, drag
//                its ends to set how long it stays on screen.
//  Snap:         when on, every dragged edge pulls onto the start or end of
//                any other layer (on any row), any note, the playhead and the
//                ends of the video. A yellow line shows where it caught.
//  Everything lands on whole frames.
//

import SwiftUI

struct TimelineView: View {
    @ObservedObject var editor: Editor
    @ObservedObject var player: PlayerModel

    /// How tall the layer rows may grow (about a third of the window, set by
    /// the editor). Past that the list scrolls with a visible bar.
    var maxLanesHeight: CGFloat = 72

    @State private var scrubbing = false
    @State private var resumeAfterScrub = false
    @State private var dragOrigin: DragOrigin?
    @State private var lastPreviewFrame: Int?
    @State private var keyDrag: (id: UUID, index: Int, time: Double)?
    /// Which key a bar press started on: nil before the press is known,
    /// -1 for "the bar itself".
    @State private var pressedKey: Int?
    /// Where the last drag snapped, in track coordinates, for the yellow line.
    @State private var snapX: CGFloat?
    /// Where the playhead stood when the current drag began (a snap target).
    @State private var dragPlayhead: Double?

    private struct DragOrigin {
        let id: UUID
        let start: Double
        let end: Double
    }

    private let rowHeight: CGFloat = 16
    private let rowGap: CGFloat = 2
    /// The layer-name column: folded to just eye + colour dot, or open at a
    /// width you drag. Both remembered between launches.
    @AppStorage("jot.namesFolded") private var namesFolded = false
    @AppStorage("jot.namesWidth") private var namesWidth: Double = 170
    @State private var resizeStart: Double?
    private var gutter: CGFloat { namesFolded ? 52 : CGFloat(namesWidth) }
    private let snapReach: CGFloat = 7   // points

    /// The fixed coordinate space every bar gesture measures in. A bar moves
    /// while you drag it; measured in its OWN coordinates the ruler would
    /// shift under your hand and the bar would run away. Each row's track
    /// never moves, so bars follow the cursor 1:1.
    private static let space = "jot.timeline.track"

    // MARK: Rows

    private struct Row: Identifiable {
        let drawing: Drawing
        let depth: Int
        var id: UUID { drawing.id }
    }

    /// Top row = drawn on top. Open groups list their layers under them.
    private var rows: [Row] {
        var result: [Row] = []
        func walk(_ list: [Drawing], depth: Int) {
            for d in list.reversed() {
                result.append(Row(drawing: d, depth: depth))
                if d.isGroup, editor.expandedGroups.contains(d.id) {
                    walk(d.children ?? [], depth: depth + 1)
                }
            }
        }
        walk(editor.project.drawings, depth: 0)
        return result
    }

    var body: some View {
        let list = rows
        let wanted = CGFloat(max(1, list.count)) * (rowHeight + rowGap)
        let rowsHeight = min(wanted, max(4 * (rowHeight + rowGap), maxLanesHeight))
        GeometryReader { geo in
            let track = max(1, geo.size.width - gutter)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 0) {
                    header.frame(width: gutter, alignment: .leading)
                    scrubBar(width: track)
                }
                HStack(spacing: 0) {
                    Group {
                        if namesFolded {
                            Image(systemName: "text.bubble").font(.system(size: 9))
                        } else {
                            Text("Notes").font(.system(size: 10, weight: .medium))
                        }
                    }
                    .foregroundStyle(Theme.note)
                    .padding(.leading, 6)
                    .frame(width: gutter, alignment: .leading)
                    notesTrack(editor.project.writtenNotes, width: track)
                }
                // Blank pages get a row of their own once there is one.
                if hasPages {
                    HStack(spacing: 0) {
                        Group {
                            if namesFolded {
                                Image(systemName: "doc").font(.system(size: 9))
                            } else {
                                Text("Blank").font(.system(size: 10, weight: .medium))
                            }
                        }
                        .foregroundStyle(Theme.text)
                        .padding(.leading, 6)
                        .frame(width: gutter, alignment: .leading)
                        notesTrack(editor.project.notes.filter(\.isBlank), width: track)
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: rowGap) {
                            ForEach(list) { row in
                                HStack(spacing: 0) {
                                    layerCell(row).frame(width: gutter, height: rowHeight)
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: rowHeight / 2)
                                            .fill(Color.white.opacity(0.03))
                                        bar(row.drawing, width: track)
                                    }
                                    .frame(width: track, height: rowHeight, alignment: .leading)
                                    .coordinateSpace(name: Self.space)
                                }
                                .id(row.id)
                            }
                        }
                    }
                    .scrollIndicators(wanted > rowsHeight ? .visible : .never, axes: .vertical)
                    .frame(height: rowsHeight)
                    .onChange(of: editor.selectedDrawingID) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                // The column edge: drag to make the names wider or narrower.
                if !namesFolded {
                    Color.clear
                        .frame(width: 8)
                        .contentShape(Rectangle())
                        .offset(x: gutter - 4)
                        .onHover { inside in (inside ? NSCursor.resizeLeftRight : NSCursor.arrow).set() }
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { value in
                                    if resizeStart == nil { resizeStart = namesWidth }
                                    namesWidth = min(420, max(110, (resizeStart ?? 170) + Double(value.translation.width)))
                                }
                                .onEnded { _ in resizeStart = nil }
                        )
                        .help("Drag to resize the layer names")
                }
            }
            .overlay(alignment: .topLeading) {
                // The yellow snap line, across the whole timeline.
                if let snapX {
                    Rectangle()
                        .fill(Color.yellow.opacity(0.9))
                        .frame(width: 1)
                        .offset(x: gutter + snapX)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: 18 + 5 + 14 + 5 + (hasPages ? 14 + 5 : 0) + rowsHeight)
    }

    private var hasPages: Bool { editor.project.notes.contains(where: \.isBlank) }

    // MARK: Geometry

    private func x(_ time: Double, _ width: CGFloat) -> CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(time / player.duration) * width
    }

    private func time(atX x: CGFloat, _ width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return Double(min(max(0, x), width) / width) * player.duration
    }

    // MARK: Header and layer cells

    private var header: some View {
        HStack(spacing: 6) {
            Button {
                namesFolded.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 10))
                    .foregroundStyle(namesFolded ? Theme.accent : Theme.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(namesFolded ? "Show the layer names" : "Fold the layer names away to give the bars more room")
            .accessibilityLabel(namesFolded ? "Show layer names" : "Fold layer names")
            if !namesFolded {
                Text("Layers")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
            Button {
                editor.snapping.toggle()
            } label: {
                // Folded, the Snap switch shrinks to its first letter.
                Text(namesFolded ? "S" : "Snap")
                    .fixedSize()
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, namesFolded ? 4 : 7)
                    .padding(.vertical, 2)
                    .foregroundStyle(editor.snapping ? Color.black : Theme.secondary)
                    .background(Capsule().fill(editor.snapping ? Color.yellow.opacity(0.85) : Theme.raised))
            }
            .buttonStyle(.plain)
            .help("Snap: dragged edges pull onto other layers' starts and ends, notes and the playhead")
            .padding(.trailing, namesFolded ? 2 : 8)
        }
        .padding(.leading, namesFolded ? 2 : 6)
    }

    private func layerCell(_ row: Row) -> some View {
        let d = row.drawing
        let selected = editor.selection.contains(d.id)
        return HStack(spacing: 4) {
            // Eye: hide or show. Hidden layers are not exported.
            Button {
                editor.toggleHidden(d.id)
            } label: {
                Image(systemName: d.hidden ? "eye.slash" : "eye")
                    .font(.system(size: 10))
                    .foregroundStyle(d.hidden ? Theme.secondary.opacity(0.6) : Theme.text)
                    // The whole square is clickable, not just the thin icon.
                    .frame(width: 18, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(d.hidden ? "Show layer" : "Hide layer")
            .help(d.hidden ? "Show this layer" : "Hide this layer (also leaves it out of exports)")

            if !namesFolded { Spacer().frame(width: CGFloat(row.depth) * 12) }

            if d.isGroup {
                Button {
                    if editor.expandedGroups.contains(d.id) {
                        editor.expandedGroups.remove(d.id)
                    } else {
                        editor.expandedGroups.insert(d.id)
                    }
                } label: {
                    Image(systemName: editor.expandedGroups.contains(d.id) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.group)
                        .frame(width: 16, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(editor.expandedGroups.contains(d.id) ? "Close group" : "Open group")
                .help("Open the group to edit its layers")
            } else {
                Spacer().frame(width: 16)
            }

            Circle().fill(swatch(d)).frame(width: 6, height: 6)
            if !namesFolded {
                Text(name(of: d))
                    .font(.system(size: 10))
                    .foregroundStyle(d.hidden ? Theme.secondary.opacity(0.6) : Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, namesFolded ? 0 : 4)
        .help(name(of: d))
        .frame(maxHeight: .infinity)
        .background(selected ? Theme.raised : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.shift) {
                if editor.selection.contains(d.id) { editor.selection.remove(d.id) } else { editor.selection.insert(d.id) }
            } else {
                editor.selection = [d.id]
            }
            editor.tool = .select
        }
        .contextMenu { barMenu(d) }
    }

    /// A short, readable name for a layer.
    private func name(of d: Drawing) -> String {
        if let kids = d.children { return "Group · \(kids.count)" }
        if d.isFrameKey { return "Key f\(player.frameIndex(at: d.start))" }
        if let text = d.marks.first(where: { $0.kind == .text })?.text {
            let flat = text.replacingOccurrences(of: "\n", with: " ")
            return "“" + (flat.count > 22 ? String(flat.prefix(22)) + "…" : flat) + "”"
        }
        let kinds = Set(d.marks.map(\.kind))
        let label: String = switch kinds.first {
        case .pen?: "Pen"
        case .highlighter?: "Highlighter"
        case .line?: "Line"
        case .arrow?: "Arrow"
        case .rectangle?: "Box"
        case .ellipse?: "Ellipse"
        case .text?: "Text"
        case nil: "Empty"
        }
        if kinds.count > 1 { return "Drawing · \(d.marks.count)" }
        return d.marks.count > 1 ? "\(label) ×\(d.marks.count)" : label
    }

    private func swatch(_ d: Drawing) -> Color {
        if d.isGroup { return Theme.group }
        return d.marks.first?.color.color ?? Theme.accent
    }

    // MARK: Scrub bar

    private func scrubBar(width: CGFloat) -> some View {
        let head = x(player.time, width)
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.14)).frame(height: 4)
            Capsule().fill(Color.white.opacity(0.85)).frame(width: max(0, head), height: 4)
            // Frozen time: every freeze note's inserted hold, in yellow,
            // right above its blue snowflake bar.
            ForEach(player.map.pauses, id: \.note) { hold in
                let from = x(hold.start, width)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.frozen)
                    .frame(width: max(2, x(hold.end, width) - from), height: 6)
                    .offset(x: from)
                    .allowsHitTesting(false)
            }
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white)
                .frame(width: 2, height: 18)
                .offset(x: head - 1)
        }
        .frame(width: width, height: 18)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !scrubbing {
                        scrubbing = true
                        resumeAfterScrub = player.isPlaying
                        player.pause()
                    }
                    player.seek(to: time(atX: value.location.x, width))
                }
                .onEnded { _ in
                    scrubbing = false
                    if resumeAfterScrub { player.play() }
                }
        )
    }

    // MARK: Snapping

    /// Pulls a time onto the nearest snap target within reach (when Snap is
    /// on), remembering where for the yellow line. Returns the shift needed.
    private func snapShift(for times: [Double], excluding id: UUID?, width: CGFloat) -> Double? {
        guard editor.snapping else { return nil }
        if dragPlayhead == nil { dragPlayhead = player.frameStart(player.currentFrame) }
        let targets = editor.snapTargets(excluding: id, playhead: dragPlayhead ?? player.time)
        var best: (shift: Double, distance: CGFloat, at: Double)?
        for t in times {
            for target in targets {
                let distance = abs(x(target, width) - x(t, width))
                if distance <= snapReach, distance < (best?.distance ?? .greatestFiniteMagnitude) {
                    best = (target - t, distance, target)
                }
            }
        }
        snapX = best.map { x($0.at, width) }
        return best?.shift
    }

    /// Where a dragged time should land. Snapping is checked against the
    /// EXACT pointer position first: rounding to a frame first would make a
    /// frame wider than the snap reach in short clips, and snaps would never
    /// catch. If nothing catches, it lands on the nearest whole frame.
    /// `edges` are the times that may catch (for a whole bar: its start and
    /// its end); the result is always for `time`.
    private func snapped(_ time: Double, edges: [Double]? = nil, excluding id: UUID?, width: CGFloat) -> Double {
        if let shift = snapShift(for: edges ?? [time], excluding: id, width: width) {
            return time + shift
        }
        return player.snap(time)
    }

    // MARK: Notes track

    private func notesTrack(_ notes: [Note], width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7).fill(Theme.note.opacity(0.05))
            ForEach(notes) { note in
                noteBar(note, width: width)
            }
        }
        .frame(width: width, height: 14, alignment: .leading)
        .coordinateSpace(name: Self.space)
    }

    private func noteBar(_ note: Note, width: CGFloat) -> some View {
        let end = note.end ?? note.start + JotProject.captionHold
        let start = x(note.start, width)
        let barWidth = max(10, x(end, width) - start)
        let selected = note.id == editor.selectedNoteID
        return ZStack(alignment: .leading) {
            // A freeze note's bar is how long its first frame HOLDS. It is
            // drawn as a frosted pill with a snowflake in the middle,
            // so it reads as "frozen" at a glance.
            Capsule()
                .fill(note.isBlank ? Color.white.opacity(selected ? 1 : 0.8) : note.isFreeze
                      ? Color(red: 0.16, green: 0.45, blue: 0.62).opacity(selected ? 1 : 0.85)
                      : Theme.note.opacity(selected ? 0.85 : 0.45))
                .overlay(Capsule().stroke(
                    note.isBlank ? Theme.accent.opacity(selected ? 1 : 0)
                        : Color.white.opacity(selected ? 0.9 : (note.isFreeze ? 0.55 : 0)),
                    lineWidth: note.isFreeze && !selected ? 1 : 1.2))
                .overlay {
                    if note.isFreeze && !note.isBlank {
                        Image(systemName: "snowflake")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(noteMove(note, width: width))
                .contextMenu {
                    if note.isBlank {
                        Button("Delete Blank Page (Drawings Stay)", role: .destructive) { editor.deleteNote(note.id) }
                    } else {
                        Button(note.isFreeze ? "Turn Freeze Off" : "Freeze Frame for This Note") {
                            editor.toggleFreeze(noteID: note.id)
                        }
                        Button("Edit Text") { editor.noteToEdit = note.id }
                        Button("Delete Note", role: .destructive) { editor.deleteNote(note.id) }
                    }
                }
            HStack(spacing: 0) {
                edgeHandle(selected: selected).gesture(noteTrim(note, leading: true, width: width))
                Spacer(minLength: 0)
                edgeHandle(selected: selected).gesture(noteTrim(note, leading: false, width: width))
            }
        }
        .frame(width: barWidth, height: 12)
        .offset(x: start)
        .help(note.isBlank ? "Blank page: drag to move, drag the ends to change its length, ⌫ to delete (its drawings stay)" : note.text)
    }

    /// Takes one undo step for a whole note drag, and remembers where it was.
    private func beginNoteDrag(_ note: Note) -> DragOrigin {
        if let o = dragOrigin, o.id == note.id { return o }
        editor.checkpoint()
        editor.noteDragBase = editor.project
        editor.selectedNoteID = note.id
        let o = DragOrigin(id: note.id, start: note.start, end: note.end ?? note.start + JotProject.captionHold)
        dragOrigin = o
        return o
    }

    private func noteMove(_ note: Note, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { value in
                guard dragOrigin != nil || abs(value.translation.width) >= 3 else { return }
                player.pause()
                let o = beginNoteDrag(note)
                let length = o.end - o.start
                let raw = o.start + Double(value.translation.width / width) * player.duration
                var start = snapped(raw, edges: [raw, raw + length], excluding: note.id, width: width)
                start = min(max(0, start), max(0, player.duration - length))
                editor.setNoteTiming(id: note.id, start: start, end: start + length)
                preview(start)
            }
            .onEnded { _ in
                if dragOrigin == nil {
                    editor.selectedNoteID = note.id
                    if note.isBlank { editor.selection = [] }   // so ⌫ means the page
                    player.pause()
                    player.seek(to: note.start)
                    // A double-click opens the note's words for editing.
                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2, !note.isBlank { editor.noteToEdit = note.id }
                }
                endDrag()
            }
    }

    private func noteTrim(_ note: Note, leading: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { value in
                player.pause()
                let o = beginNoteDrag(note)
                let delta = Double(value.translation.width / width) * player.duration
                let minimum = player.frameDuration
                if leading {
                    var start = snapped(o.start + delta, excluding: note.id, width: width)
                    start = min(max(0, start), o.end - minimum)
                    editor.setNoteTiming(id: note.id, start: start, end: o.end)
                    preview(start)
                } else {
                    var end = snapped(o.end + delta, excluding: note.id, width: width)
                    end = max(min(player.duration, end), o.start + minimum)
                    editor.setNoteTiming(id: note.id, start: o.start, end: end)
                    preview(end - minimum)
                }
            }
            .onEnded { _ in endDrag() }
    }

    // MARK: Layer bars

    private func bar(_ drawing: Drawing, width: CGFloat) -> some View {
        let start = x(drawing.start, width)
        let barWidth = max(10, x(drawing.end, width) - start)
        let selected = editor.selection.contains(drawing.id)
        let tint = drawing.isGroup ? Theme.group : (drawing.isFrameKey ? Theme.frameKey : Theme.accent)

        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: rowHeight / 2)
                .fill(tint.opacity((selected ? 0.95 : 0.5) * (drawing.hidden ? 0.4 : 1)))
                .overlay(
                    RoundedRectangle(cornerRadius: rowHeight / 2)
                        .stroke(Color.white.opacity(selected ? 0.9 : 0), lineWidth: 1.5)
                )
                .contentShape(Rectangle())
                .gesture(moveGesture(drawing, width: width))
                .contextMenu { barMenu(drawing) }

            // A group's length follows its layers, so it has no trim ends.
            if !drawing.isGroup {
                HStack(spacing: 0) {
                    edgeHandle(selected: selected).gesture(trimGesture(drawing, leading: true, width: width))
                    Spacer(minLength: 0)
                    edgeHandle(selected: selected).gesture(trimGesture(drawing, leading: false, width: width))
                }
            }

            // Motion keys, as diamonds on the bar. A single key is just a
            // placement (no motion), so diamonds show from two keys up.
            ForEach(Array(drawing.keys.enumerated()), id: \.offset) { index, key in
                if drawing.keys.count > 1,
                   key.time >= drawing.start - Timing.epsilon && key.time <= drawing.end + Timing.epsilon {
                    keyDiamond()
                        .offset(x: x(key.time, width) - start - 5)
                }
            }
        }
        .frame(width: barWidth, height: rowHeight)
        .offset(x: start)
        .help("\(name(of: drawing)): \(timecode(drawing.start)) to \(timecode(drawing.end))")
    }

    private func edgeHandle(selected: Bool) -> some View {
        ZStack {
            Color.clear
            Capsule()
                .fill(Color.white.opacity(selected ? 0.95 : 0.4))
                .frame(width: 3, height: rowHeight - 7)
        }
        .frame(width: 10, height: rowHeight)
        .contentShape(Rectangle())
        .onHover { inside in
            // set(), not push()/pop(): a handle sliding away under the cursor
            // fires unbalanced hover events that would leave the wrong cursor.
            (inside ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
        }
    }

    /// A motion key. No gesture of its own: the bar decides whether a press
    /// landed on a key (see `moveGesture`), because the bar always won.
    private func keyDiamond() -> some View {
        Rectangle()
            .fill(Color.white)
            .overlay(Rectangle().stroke(Color.black.opacity(0.7), lineWidth: 1))
            .frame(width: 7, height: 7)
            .rotationEffect(.degrees(45))
            .frame(width: 10, height: rowHeight)
            .allowsHitTesting(false)
    }

    /// The key under a press, if any: within 6 points of a diamond.
    private func keyIndex(of drawing: Drawing, atX localX: CGFloat, width: CGFloat) -> Int? {
        guard drawing.keys.count > 1 else { return nil }
        let hits = drawing.keys.indices.map { ($0, abs(x(drawing.keys[$0].time, width) - localX)) }
            .filter { $0.1 <= 6 }
        return hits.min(by: { $0.1 < $1.1 })?.0
    }

    /// Slides key `index` with the cursor: it passes
    /// other keys freely and snaps onto one within 6 points; let go there and
    /// it replaces it (see `Editor.finishKeyDrag`). With Snap on it also
    /// catches the playhead and layer edges.
    private func dragKey(_ drawing: Drawing, index: Int, translation: CGFloat, width: CGFloat) {
        if keyDrag == nil {
            editor.checkpoint()
            editor.selectedDrawingID = drawing.id
            keyDrag = (drawing.id, index, drawing.keys[index].time)
        }
        guard let origin = keyDrag else { return }
        let delta = Double(translation / width) * player.duration
        let raw = origin.time + delta
        var time = min(max(drawing.start, player.snap(raw)), drawing.end)
        let pull = drawing.keys.indices
            .filter { $0 != index }
            .map { ($0, abs(x(drawing.keys[$0].time, width) - x(time, width))) }
            .filter { $0.1 <= 6 }
            .min(by: { $0.1 < $1.1 })
        if let (other, _) = pull {
            time = drawing.keys[other].time
            snapX = nil
        } else if let shift = snapShift(for: [raw], excluding: drawing.id, width: width) {
            time = min(max(drawing.start, raw + shift), drawing.end)
        }
        editor.setKeyTime(drawing: drawing.id, index: index, time: time)
        preview(time)
    }

    /// Right-click on a bar or a layer name.
    @ViewBuilder
    private func barMenu(_ drawing: Drawing) -> some View {
        if drawing.keys.count > 1 {
            ForEach(Array(drawing.keys.enumerated()), id: \.offset) { index, key in
                Menu("Key at \(timecode(key.time))") {
                    Button("Jump to Key") {
                        editor.selectedDrawingID = drawing.id
                        player.pause()
                        player.seek(to: key.time)
                    }
                    Button("Delete Key", role: .destructive) {
                        editor.deleteKey(drawing: drawing.id, index: index)
                    }
                }
            }
            Divider()
            Button("Clear All Motion") {
                editor.selectedDrawingID = drawing.id
                editor.clearMotion()
            }
        }
        Button("Move Up") { editor.moveLayers(.up, from: drawing.id) }
            .disabled(!editor.canMoveLayers(.up, from: drawing.id))
        Button("Move Down") { editor.moveLayers(.down, from: drawing.id) }
            .disabled(!editor.canMoveLayers(.down, from: drawing.id))
        Button("Move to Top") { editor.moveLayers(.top, from: drawing.id) }
            .disabled(!editor.canMoveLayers(.top, from: drawing.id))
        Button("Move to Bottom") { editor.moveLayers(.bottom, from: drawing.id) }
            .disabled(!editor.canMoveLayers(.bottom, from: drawing.id))
        Divider()
        Button(drawing.hidden ? "Show Layer" : "Hide Layer") {
            editor.toggleHidden(drawing.id)
        }
        if drawing.isGroup {
            Button(editor.expandedGroups.contains(drawing.id) ? "Close Group" : "Open Group") {
                if editor.expandedGroups.contains(drawing.id) {
                    editor.expandedGroups.remove(drawing.id)
                } else {
                    editor.expandedGroups.insert(drawing.id)
                }
            }
            Button("Dispatch Group into Layers") {
                editor.selection = [drawing.id]
                editor.ungroupSelection()
            }
        } else if editor.canGroup && editor.selection.contains(drawing.id) {
            Button("Group Selected Layers") { editor.groupSelection() }
        }
        Button("Duplicate") {
            editor.selectedDrawingID = drawing.id
            editor.duplicateSelection()
        }
        Button("Delete", role: .destructive) {
            editor.selectedDrawingID = drawing.id
            editor.deleteSelectedDrawing()
        }
    }

    /// Seeks only when the frame under the bar actually changes. Mouse
    /// events arrive far faster than frames change, and asking the decoder
    /// for the same exact frame over and over made the picture stutter.
    private func preview(_ time: Double) {
        let frame = player.frameIndex(at: time)
        guard frame != lastPreviewFrame else { return }
        lastPreviewFrame = frame
        player.seek(toFrame: frame)
    }

    // MARK: Layer gestures

    /// Remembers where the bar was when the drag began, and takes one undo
    /// checkpoint for the whole drag.
    private func beginDrag(_ drawing: Drawing) -> DragOrigin {
        if let origin = dragOrigin, origin.id == drawing.id { return origin }
        editor.checkpoint()
        editor.selectedDrawingID = drawing.id
        let origin = DragOrigin(id: drawing.id, start: drawing.start, end: drawing.end)
        dragOrigin = origin
        return origin
    }

    private func endDrag() {
        editor.noteDragBase = nil
        dragOrigin = nil
        lastPreviewFrame = nil
        snapX = nil
        dragPlayhead = nil
    }

    /// One gesture does click, drag and key handling on the bar body. A press
    /// that never travels 3 points is a click: select and jump to its start.
    private func moveGesture(_ drawing: Drawing, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { value in
                // First event of the press: did it start on a key diamond?
                if pressedKey == nil {
                    pressedKey = keyIndex(of: drawing, atX: value.startLocation.x, width: width) ?? -1
                }
                let moved = abs(value.translation.width) >= 3
                if let key = pressedKey, key >= 0 {
                    // KEY: drag retimes the key, the bar stays put.
                    if keyDrag != nil || moved {
                        player.pause()
                        dragKey(drawing, index: key, translation: value.translation.width, width: width)
                    }
                    return
                }
                // BAR: drag slides the whole layer, keys (and group) and all.
                guard dragOrigin != nil || moved else { return }
                player.pause()
                let origin = beginDrag(drawing)
                let length = origin.end - origin.start
                // Either edge may catch: the start on a start, or the end on an end.
                let raw = origin.start + Double(value.translation.width / width) * player.duration
                var start = snapped(raw, edges: [raw, raw + length], excluding: drawing.id, width: width)
                start = min(max(0, start), max(0, player.duration - length))
                editor.moveDrawing(id: drawing.id, toStart: start)
                preview(start)
            }
            .onEnded { _ in
                defer { pressedKey = nil; keyDrag = nil; lastPreviewFrame = nil; snapX = nil; dragPlayhead = nil }
                if let key = pressedKey, key >= 0 {
                    if keyDrag != nil {
                        editor.finishKeyDrag(drawing: drawing.id, index: key)
                    } else if NSEvent.modifierFlags.contains(.option) {
                        editor.deleteKey(drawing: drawing.id, index: key)   // Option-click
                    } else if drawing.keys.indices.contains(key) {
                        editor.selectedDrawingID = drawing.id                // click: jump to it
                        player.pause()
                        player.seek(to: drawing.keys[key].time)
                    }
                    return
                }
                if dragOrigin == nil {
                    editor.selectedDrawingID = drawing.id
                    editor.tool = .select
                    player.pause()
                    player.seek(to: drawing.start)
                }
                endDrag()
            }
    }

    private func trimGesture(_ drawing: Drawing, leading: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { value in
                player.pause()
                let origin = beginDrag(drawing)
                let delta = Double(value.translation.width / width) * player.duration
                let minimum = player.frameDuration
                if leading {
                    var start = snapped(origin.start + delta, excluding: drawing.id, width: width)
                    start = min(max(0, start), origin.end - minimum)
                    editor.setTiming(id: drawing.id, start: start, end: origin.end)
                    preview(start)
                } else {
                    var end = snapped(origin.end + delta, excluding: drawing.id, width: width)
                    end = max(min(player.duration, end), origin.start + minimum)
                    editor.setTiming(id: drawing.id, start: origin.start, end: end)
                    preview(end - minimum)   // the last frame it still shows
                }
            }
            .onEnded { _ in endDrag() }
    }
}
