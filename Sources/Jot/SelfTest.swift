//
//  SelfTest.swift
//  A developer check, run with:  Jot --selftest input.mp4 output.mp4
//
//  It builds a small annotation project in code (a pen squiggle held for one
//  second, an arrow, a box, a text label, three animation keys, a ranged note)
//  then exports the video and a PNG of frame 15, and quits. If the export
//  shows the drawings in the right places at the right times, the whole
//  pipeline works: model, renderer, timing, and burn-in.
//
//  It never runs during normal use; only that launch flag triggers it.
//

import AppKit
import Foundation

enum SelfTest {
    /// `Jot --selftest-blank video.mp4 out.mp4` (a clip of 4 s or more):
    /// blank pages in the middle and after the end, drawings on and around
    /// them, stretching, deleting, playing to the end, and the export.
    @MainActor
    static func blankPages(video: URL, output: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: video)
        var ok = true
        func check(_ what: String, _ good: Bool) {
            ok = ok && good
            print("SELFTEST blank \(good ? "ok   " : "WRONG") \(what)")
        }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-4 }
        let length = player.duration
        let mark = Mark(kind: .rectangle, color: RGBA.palette[0], width: 0.03,
                        points: [StrokePoint(x: 0.3, y: 0.3), StrokePoint(x: 0.7, y: 0.7)])
        player.seek(to: 2)
        let at = player.frameStart(player.currentFrame)
        var across = Drawing(start: 1, end: 3); across.marks = [mark]
        var onFrame = Drawing(start: at, end: at + 1); onFrame.marks = [mark]
        editor.project.drawings = [across, onFrame]
        editor.project.notes = []
        let clean = editor.project
        func layer(_ id: UUID) -> Drawing { editor.project.drawings.first { $0.id == id }! }

        editor.insertBlankPage()
        let id = editor.selectedNoteID!
        func page() -> Note { editor.project.notes.first { $0.id == id }! }
        check("a page adds its 3 s", near(player.duration, length + 3) && near(page().start, at))
        check("the playhead is on the page", editor.project.blankPage(at: player.time)?.id == id)
        check("the page starts empty", editor.project.drawings(at: player.time).isEmpty)
        check("a drawing on that frame stays with the video", near(layer(onFrame.id).start, at + 3) && near(layer(onFrame.id).end, at + 4))
        check("a drawing across it comes back after", editor.project.drawings(at: at + 3.1).count == 2)

        editor.selectedDrawingID = nil
        editor.commit(mark: Mark(kind: .arrow, color: mark.color, width: 0.02, points: mark.points), at: player.time)
        let mine = editor.selectedDrawingID!
        check("a drawing on the page fills the page", near(layer(mine).start, at) && near(layer(mine).end, at + 3))
        editor.addNote(text: "words on the page", freeze: true)
        check("a note on the page adds no time", near(player.duration, length + 3) && editor.project.writtenNotes.count == 1)
        editor.noteDragBase = editor.project
        for step in 1...10 { editor.setNoteTiming(id: id, start: at, end: at + 3 + Double(step) * 0.2) }
        editor.noteDragBase = nil
        check("stretching the page stretches its drawing", near(layer(mine).end, at + 5) && near(player.duration, length + 5))
        check("and moves the video's drawings along", near(layer(onFrame.id).start, at + 5))
        editor.noteDragBase = editor.project
        editor.setNoteTiming(id: id, start: 0.5, end: 5.5)
        editor.noteDragBase = nil
        check("moving the page takes its drawing along", near(layer(mine).start, 0.5) && near(layer(onFrame.id).start, at + 5))
        editor.undo(); editor.undo()

        editor.project = clean
        player.seek(toFrame: player.lastFrame)
        editor.insertBlankPage()
        check("on the last frame it goes after the end", near(page2(editor).start, length) && near(player.duration, length + 3))
        editor.commit(mark: mark, at: player.time)
        player.seek(to: length - 0.3)
        player.play()
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check("playback runs on into it", player.isPlaying && player.time > length + 0.5 && player.time < length + 1.6)
        player.pause()
        player.seek(to: player.duration - 0.3)
        player.play()
        try? await Task.sleep(nanoseconds: 700_000_000)
        check("and stops at its end, still on the page",
              !player.isPlaying && editor.project.blankPage(at: player.time) != nil)

        player.seek(to: 1)
        editor.insertBlankPage()
        editor.commit(mark: mark, at: player.time)
        let both = editor.project
        editor.deleteNote(editor.selectedNoteID!)
        check("deleting a page keeps its drawing and removes its time",
              editor.project.drawings.count == both.drawings.count && near(player.duration, length + 3))
        let landed = editor.project.drawings.last!
        check("the drawing lands on the video where the page stood, same length",
              near(landed.start, 1) && near(landed.end, 4) && landed.heldBy == nil
              && editor.project.drawings(at: 1.5).contains { $0.id == landed.id })
        let last = editor.project.notes.first { $0.isBlank }!
        let onLast = editor.project.drawings.first { near($0.start, last.start) }!.id
        editor.deleteNote(last.id)
        check("from a page after the end it slides back into view",
              near(player.duration, length) && near(layer(onLast).start, length - 3) && near(layer(onLast).end, length))
        editor.undo()
        editor.undo()
        check("undo brings both back", editor.project.drawings.count == both.drawings.count && near(player.duration, length + 6))
        do {
            try await Exporter.exportVideo(asset: player.asset!, project: editor.project, burnNotes: true, to: output,
                                           register: { _ in }, progress: { _ in })
            try await Exporter.exportFrame(asset: player.asset!, time: player.duration - 0.02, project: editor.project,
                                           burnNotes: true, to: output.deletingPathExtension().appendingPathExtension("png"))
        } catch { check("export: \(error.localizedDescription)", false) }
        print(ok ? "SELFTEST blank OK" : "SELFTEST blank FAIL")
        exit(ok ? 0 : 1)
    }

    @MainActor private static func page2(_ editor: Editor) -> Note {
        editor.project.notes.first { $0.id == editor.selectedNoteID }!
    }

    /// `Jot --selftest-track clip.mp4`: follows a box that slides right at
    /// exactly 120 pixels a second, with freezes and a blank page before,
    /// across and under the start of the tracked stretch. On every frame the
    /// drawing must sit where the box is. Never saves. Make the clip with:
    ///
    ///   ffmpeg -f lavfi -i "color=0x506070:s=1280x720:r=30:d=6" \
    ///     -f lavfi -i "testsrc2=s=160x160:r=30:d=6,select=eq(n\,0),loop=-1:1:0,setpts=N/30/TB" \
    ///     -filter_complex "[0][1]overlay=x=100+120*t:y=280:shortest=1" \
    ///     -c:v libx264 -crf 12 -pix_fmt yuv420p clip.mp4
    @MainActor
    static func trackWithHolds(video: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: video)
        let size = player.videoSize
        let speed = 120.0
        var ok = true

        /// Puts the holds in (footage seconds), draws a box round the object
        /// where the playhead lands, tracks it, and measures every frame.
        func run(_ what: String, holds: [(at: Double, page: Bool)], from start: Double, to end: Double) async {
            editor.project.drawings = []
            editor.project.notes = []
            for hold in holds {
                player.seek(to: player.map.edit(at: hold.at))
                if hold.page { editor.insertBlankPage() } else { editor.addNote(text: "hold", freeze: true) }
            }
            let begin = player.snap(start), stop = player.snap(end)
            let x = 100 + speed * player.map.source(at: begin)
            var layer = Drawing(start: begin, end: stop)
            layer.marks = [Mark(kind: .rectangle, color: RGBA.palette[0], width: 0.004,
                                points: [StrokePoint(x: x / size.width, y: 280 / size.height),
                                         StrokePoint(x: (x + 160) / size.width, y: 440 / size.height)])]
            editor.project.drawings = [layer]
            editor.selectedDrawingID = layer.id
            player.seek(to: begin)
            editor.trackSelected()
            while editor.isExporting { try? await Task.sleep(nanoseconds: 20_000_000) }

            let tracked = editor.project.drawings[0]
            var worst = 0.0, worstAt = begin
            for f in player.frameIndex(at: begin)..<player.frameIndex(at: stop) {
                let t = player.frameStart(f)
                let expected = speed * (player.map.source(at: t) - player.map.source(at: begin))
                let miss = abs(tracked.motion(at: t).dx * size.width - expected)
                if miss > worst { worst = miss; worstAt = t }
            }
            let stray = tracked.keys.filter { $0.time < begin - 1e-4 || $0.time > stop + 1e-4 }.count
            let doubled = zip(tracked.keys, tracked.keys.dropFirst()).filter { $1.time - $0.time < 1e-4 }.count
            // One frame late would be 4 px, so 3.5 catches it.
            // During a hold the picture stands still, so the drawing must too.
            var creep = 0.0
            for p in player.map.pauses where p.end > begin && p.start < stop {
                let a = tracked.motion(at: max(p.start, begin)).dx, b = tracked.motion(at: min(p.end, stop) - 0.001).dx
                creep = max(creep, abs(a - b) * size.width)
            }
            let good = tracked.keys.count > 10 && worst < 3.5 && creep < 0.5 && stray == 0 && doubled == 0
            ok = ok && good
            print("SELFTEST track \(good ? "ok   " : "WRONG") \(what): \(tracked.keys.count) keys, "
                  + String(format: "worst miss %.1f px at %.2f s, creep in a hold %.1f px, ", worst, worstAt, creep)
                  + "\(stray) keys outside, \(doubled) doubled" + (editor.alertMessage.map { " [\($0)]" } ?? ""))
            editor.alertMessage = nil
        }

        await run("no holds", holds: [], from: 1, to: 4)
        await run("after a freeze", holds: [(0.5, false)], from: 4.5, to: 7)
        await run("after a blank page", holds: [(0.5, true)], from: 4.5, to: 7)
        await run("across a freeze", holds: [(2, false)], from: 1, to: 7)
        await run("across a blank page", holds: [(2, true)], from: 1, to: 7)
        await run("starting right where a freeze ends", holds: [(1, false)], from: 4, to: 6)
        await run("starting in the middle of a freeze", holds: [(1, false)], from: 2.5, to: 6)
        await run("across back-to-back freezes", holds: [(2, false), (2, false)], from: 1, to: 10)
        await run("ending in the middle of a freeze", holds: [(3, false)], from: 1, to: 4.5)
        print(ok ? "SELFTEST track OK" : "SELFTEST track FAIL")
        exit(ok ? 0 : 1)
    }

    /// `Jot --selftest-line video.mp4`: the line tool with real mouse events
    /// on a canvas of its own: click, move, click; a drag; Shift; giving up;
    /// and picking the finished line up again by an end. Never saves.
    @MainActor
    static func lineTool(video: URL) async {
        let editor = Shared.editor
        await editor.open(url: video)
        editor.project.drawings = []
        editor.project.notes = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = CanvasNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        canvas.editor = editor
        canvas.player = Shared.player
        window.contentView = canvas
        var ok = true
        func check(_ what: String, _ good: Bool) {
            ok = ok && good
            print("SELFTEST line \(good ? "ok   " : "WRONG") \(what)")
        }
        /// One mouse event at a spot given in fractions of the picture.
        func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double, shift: Bool = false) {
            let r = canvas.videoRect
            let p = canvas.convert(CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height), to: nil)
            let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: shift ? .shift : [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 1, pressure: 1)!
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            case .leftMouseUp: canvas.mouseUp(with: event)
            default: canvas.mouseMoved(with: event)
            }
        }
        func click(_ x: Double, _ y: Double, shift: Bool = false) {
            send(.leftMouseDown, x, y, shift: shift)
            send(.leftMouseUp, x, y, shift: shift)
        }
        func ends(_ i: Int) -> [Double] {
            editor.project.drawings.indices.contains(i)
                ? editor.project.drawings[i].marks[0].points.flatMap { [$0.x, $0.y] } : []
        }
        func at(_ i: Int, _ expected: [Double]) -> Bool {
            ends(i).count == 4 && zip(ends(i), expected).allSatisfy { abs($0 - $1) < 0.005 }
        }
        var layers: Int { editor.project.drawings.count }

        editor.tool = .line
        click(0.2, 0.3)
        check("one click draws nothing yet", layers == 0 && editor.lineStarted)
        send(.mouseMoved, 0.5, 0.9)
        send(.mouseMoved, 0.7, 0.6)
        check("moving draws nothing yet", layers == 0)
        click(0.8, 0.5)
        check("the second click makes one straight line between the clicks",
              layers == 1 && at(0, [0.2, 0.3, 0.8, 0.5]) && !editor.lineStarted
              && editor.project.drawings[0].marks[0].kind == .line)
        send(.mouseMoved, 0.1, 0.1)
        check("then the pointer is free again", layers == 1 && at(0, [0.2, 0.3, 0.8, 0.5]))
        click(0.1, 0.1); click(0.4, 0.1)
        send(.leftMouseDown, 0.1, 0.1); send(.leftMouseUp, 0.1, 0.1)
        send(.leftMouseDown, 0.4, 0.1); send(.mouseMoved, 0.9, 0.9); send(.leftMouseUp, 0.4, 0.1)
        check("a stray move during the click does not pull the end away", layers == 3 && at(2, [0.1, 0.1, 0.4, 0.1]))
        editor.undo()
        check("the next line is a layer of its own", layers == 2 && at(1, [0.1, 0.1, 0.4, 0.1]))
        send(.leftMouseDown, 0.1, 0.8); send(.leftMouseDragged, 0.5, 0.9); send(.leftMouseUp, 0.5, 0.9)
        check("press, drag and let go works too", layers == 3 && at(2, [0.1, 0.8, 0.5, 0.9]))
        click(0.1, 0.5); click(0.5, 0.52, shift: true)
        check("Shift keeps it level", layers == 4 && abs(ends(3)[1] - ends(3)[3]) < 0.0001)
        click(0.3, 0.3); click(0.3, 0.3)
        check("a double click keeps waiting for the real end", layers == 4 && editor.lineStarted)
        editor.performUndo(); canvas.dropLineIfCancelled()
        check("undo takes back only the first click", layers == 4 && !editor.lineStarted)
        click(0.3, 0.3); editor.tool = .select; canvas.dropLineIfCancelled()
        check("another tool drops the unfinished line", layers == 4 && !editor.lineStarted)
        editor.selection = [editor.project.drawings[0].id]
        send(.leftMouseDown, 0.8, 0.5); send(.leftMouseDragged, 0.9, 0.7); send(.leftMouseUp, 0.9, 0.7)
        check("the select tool drags an end", at(0, [0.2, 0.3, 0.9, 0.7]))
        let size = CGSize(width: 640, height: 360)
        check("clicking on the line finds it", editor.drawingAt(CGPoint(x: 0.55 * 640, y: 0.5 * 360), size: size, time: Shared.player.time)
              == editor.project.drawings[0].id)
        let saved = try? JSONDecoder().decode(JotProject.self, from: JSONEncoder().encode(editor.project))
        check("it survives saving", saved?.drawings.first?.marks.first?.kind == .line)
        editor.project.drawings = []
        print(ok ? "SELFTEST line OK" : "SELFTEST line FAIL")
        exit(ok ? 0 : 1)
    }

    /// `Jot --selftest-order`: moves layers up and down the stack, alone,
    /// together and inside a group. Needs no video and saves nothing.
    static func layerOrder() {
        let l = (0..<4).map { _ in Drawing(start: 0, end: 1) }
        var group = Drawing(start: 0, end: 1)
        group.children = [Drawing(start: 0, end: 1), Drawing(start: 0, end: 1)]
        let kids = group.children!.map(\.id)
        let editor = Shared.editor
        var ok = true
        func check(_ what: String, _ select: [Int], _ move: LayerMove, _ expected: [Int]) {
            editor.project.drawings = l
            editor.selection = Set(select.map { l[$0].id })
            editor.moveLayers(move)
            let got = editor.project.drawings.map { d in l.firstIndex { $0.id == d.id }! }
            ok = ok && got == expected
            print("SELFTEST order \(got == expected ? "ok   " : "WRONG") \(what): \(got)")
        }
        check("one up", [1], .up, [0, 2, 1, 3])
        check("one down", [1], .down, [1, 0, 2, 3])
        check("top one up stays", [3], .up, [0, 1, 2, 3])
        check("two together up", [0, 1], .up, [2, 0, 1, 3])
        check("two together at the top stay", [2, 3], .up, [0, 1, 2, 3])
        check("two apart down", [1, 3], .down, [1, 0, 3, 2])
        check("to top", [0, 2], .top, [1, 3, 0, 2])
        check("to bottom", [3], .bottom, [3, 0, 1, 2])
        editor.undo()
        ok = ok && editor.project.drawings.map(\.id) == l.map(\.id)
        editor.project.drawings = [l[0], group]
        editor.moveLayers(.up, from: kids[0])
        ok = ok && editor.project.drawings.map(\.id) == [l[0].id, group.id]
            && editor.project.drawings[1].children!.map(\.id) == [kids[1], kids[0]]
        print(ok ? "SELFTEST order OK" : "SELFTEST order FAIL")
        exit(ok ? 0 : 1)
    }

    /// `Jot --selftest-edits video.mp4` (a clip of 4 s or more): a new freeze
    /// must leave later drawings and notes on their footage; dragging a
    /// freeze over a drawing and back must change nothing; an edit made just
    /// before reopening the same video must survive. Writes the video's .jot.
    @MainActor
    static func freezeEdits(video: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: video)
        editor.project.notes = [Note(start: 2.5, end: 3.5, text: "later note")]
        editor.project.drawings = [Drawing(start: 2, end: 3)]
        var ok = true
        func check(_ what: String, _ good: Bool) {
            ok = ok && good
            print("SELFTEST edits \(good ? "ok   " : "WRONG") \(what)")
        }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }
        player.seek(to: 1)
        editor.addNote(text: "freeze", freeze: true)
        let freeze = editor.project.notes.first { $0.text == "freeze" }!
        check("new freeze keeps a later drawing on its footage", near(editor.project.drawings[0].start, 5) && near(editor.project.drawings[0].end, 6))
        check("new freeze keeps a later note on its footage", near(editor.project.notes.first { $0.text == "later note" }!.start, 5.5))
        let before = editor.project
        editor.noteDragBase = before
        for step in 0...40 {
            let to = freeze.start + 2 * Double(20 - abs(step - 20)) / 20
            editor.setNoteTiming(id: freeze.id, start: to, end: to + freeze.length)
        }
        editor.noteDragBase = nil
        check("dragging a freeze away and back changes nothing",
              near(editor.project.drawings[0].start, before.drawings[0].start)
              && near(editor.project.drawings[0].end, before.drawings[0].end)
              && near(editor.project.notes.first { $0.id == freeze.id }!.start, freeze.start))
        editor.project.drawings.append(Drawing(start: 0, end: 1))
        await editor.open(url: video)
        check("an edit survives reopening the same video at once", editor.project.drawings.count == 2)
        print(ok ? "SELFTEST edits OK" : "SELFTEST edits FAIL")
        exit(ok ? 0 : 1)
    }

    /// `Jot --selftest-chain video.mp4`: does what a reviewer does: posts a
    /// freeze note, draws on the frozen frame, stretches the drawing over the
    /// note, jumps to the note's end and posts the next one, six times in a
    /// row (so several notes freeze the SAME footage frame back to back).
    /// Every drawing must still cover exactly its own note. Never saves.
    @MainActor
    static func freezeChain(video: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: video)
        editor.project.notes = []
        editor.project.drawings = []
        player.seek(to: 1.0)
        var pairs: [(note: UUID, drawing: UUID)] = []
        for n in 0..<6 {
            // Every second note: move on a little first, like real use.
            if n % 2 == 1 { player.seek(to: player.time + 0.5) }
            editor.addNote(text: "note \(n + 1)", freeze: true)
            guard let note = editor.project.notes.first(where: { $0.text == "note \(n + 1)" }) else { break }
            editor.commit(mark: Mark(kind: .pen, color: RGBA.palette[0], width: 0.01,
                                     points: [StrokePoint(x: 0.2, y: 0.2), StrokePoint(x: 0.4, y: 0.3)]),
                          at: player.time)
            guard let id = editor.selectedDrawingID,
                  let i = editor.project.drawings.firstIndex(where: { $0.id == id }) else { break }
            editor.project.drawings[i].start = note.start
            editor.project.drawings[i].end = note.end ?? note.start
            pairs.append((note.id, id))
            player.seek(to: note.end ?? note.start)
        }
        var ok = true
        for (k, pair) in pairs.enumerated() {
            guard let note = editor.project.notes.first(where: { $0.id == pair.note }),
                  let d = editor.project.drawings.first(where: { $0.id == pair.drawing }) else { ok = false; continue }
            let good = abs(d.start - note.start) < 1e-6 && abs(d.end - (note.end ?? 0)) < 1e-6
            ok = ok && good
            print(String(format: "SELFTEST chain %d: note %.3f-%.3f  drawing %.3f-%.3f  %@",
                         k + 1, note.start, note.end ?? -1, d.start, d.end, good ? "ok" : "WRONG"))
        }
        print(ok ? "SELFTEST chain OK" : "SELFTEST chain FAIL")
        exit(ok ? 0 : 1)
    }

    /// `Jot --selftest-ripple video.mp4`: turns every freeze note off and
    /// back on, one at a time, and checks that every drawing, key and note
    /// lands exactly where it started. Never saves.
    @MainActor
    static func freezeRipple(video: URL) async {
        let editor = Shared.editor
        await editor.open(url: video)
        func times(_ p: JotProject) -> [Double] {
            func walk(_ d: Drawing) -> [Double] {
                [d.start, d.end] + d.keys.map(\.time) + (d.children ?? []).flatMap(walk)
            }
            return p.drawings.flatMap(walk) + p.notes.flatMap { [$0.start, $0.end ?? -1] }
        }
        let original = editor.project
        let freezeIDs = original.notes.filter(\.isFreeze).map(\.id)
        var worst = 0.0
        for id in freezeIDs {
            let before = times(editor.project)
            editor.toggleFreeze(noteID: id)            // off
            let off = editor.project
            editor.toggleFreeze(noteID: id)            // back on
            let after = times(editor.project)
            let drift = zip(before, after).map { abs($0 - $1) }.max() ?? 0
            let offTimes = times(off)
            for k in before.indices where abs(before[k] - after[k]) > 1e-6 {
                print(String(format: "SELFTEST   item %d: %.3f -> off %.3f -> on %.3f", k, before[k], offTimes[k], after[k]))
            }
            worst = max(worst, drift)
            let shrink = (EditMap(holds: original.freezes).total - EditMap(holds: off.freezes).total)
            print(String(format: "SELFTEST ripple: freeze off shortens the timeline by %.3fs, back on drifts %.6fs", shrink, drift))
        }
        print(worst < 1e-6 ? "SELFTEST ripple OK" : "SELFTEST ripple FAIL (worst drift \(worst)s)")
        exit(worst < 1e-6 ? 0 : 1)
    }

    /// `Jot --selftest-freeze video.mp4`: plays the video with its saved
    /// project from the start and logs ten times a second where playback is
    /// and whether a freeze hold is on screen, then quits. Proves the hold works.
    @MainActor
    static func freezePlayback(video: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: video)
        print("SELFTEST holds: \(player.map.pauses.map { String(format: "timeline %.3f to %.3f freezes footage %.3f", $0.start, $0.end, $0.source) })  timeline length \(String(format: "%.3f", player.duration))")
        let from = Double(ProcessInfo.processInfo.environment["JOT_FROM"] ?? "0") ?? 0
        player.seek(to: from)
        try? await Task.sleep(nanoseconds: 300_000_000)
        player.play()
        let started = Date()
        for _ in 0..<45 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let footage = player.player.currentTime().seconds
            print(String(format: "SELFTEST t+%.1fs  timeline %.3f  footage %.3f  frozen %@  video rate %.1f",
                         Date().timeIntervalSince(started), player.time, footage,
                         player.frozenNote == nil ? "no" : "YES", player.player.rate))
        }
        exit(0)
    }

    /// `Jot --export-video video.mp4 out.mp4`: exports the video with its
    /// saved .jot project, freeze pauses included, then quits.
    @MainActor
    static func exportProject(video: URL, output: URL) async {
        let editor = Shared.editor
        await editor.open(url: video)
        guard let asset = Shared.player.asset else { print("SELFTEST FAIL: open"); exit(1) }
        do {
            try await Exporter.exportVideo(asset: asset, project: editor.project, burnNotes: true,
                                           to: output, register: { _ in }, progress: { _ in })
            print("SELFTEST OK")
            exit(0)
        } catch {
            print("SELFTEST FAIL: \(error.localizedDescription)")
            exit(1)
        }
    }

    /// `Jot --render-frame video.mp4 seconds out.png`
    /// Opens the video with its saved .jot project and exports the frame at
    /// `seconds` with everything burned in, then quits. Used to check
    /// groups, hidden layers and text boxes in a real export.
    @MainActor
    static func renderFrame(video: URL, seconds: Double, output: URL) async {
        let editor = Shared.editor
        await editor.open(url: video)
        guard let asset = Shared.player.asset else { print("SELFTEST FAIL: open"); exit(1) }
        do {
            try await Exporter.exportFrame(asset: asset, time: seconds, project: editor.project,
                                           burnNotes: true, to: output)
            print("SELFTEST OK")
            exit(0)
        } catch {
            print("SELFTEST FAIL: \(error.localizedDescription)")
            exit(1)
        }
    }

    /// `Jot --selftest-motion moving.mp4 out.mp4`
    /// Drawing A: a box animated by two keys (moves right, turns 45°, grows
    /// 1.5x over 1.5 s). Drawing B: an ellipse around a moving object, then
    /// tracked with Vision. Prints the tracked distance so it can be checked
    /// against how far the object really moved.
    @MainActor
    static func runMotion(input: URL, output: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: input)
        guard let asset = player.asset else { print("SELFTEST FAIL: open"); exit(1) }
        let size = player.videoSize
        let end = player.duration

        var a = Drawing(start: 0, end: end)
        a.marks = [Mark(kind: .rectangle, color: RGBA.palette[2], width: 0.006,
                        points: [StrokePoint(x: 0.1, y: 0.1), StrokePoint(x: 0.3, y: 0.3)])]
        a.pivot = StrokePoint(x: 0.2, y: 0.2)
        a.keys = [TransformKey(time: 0),
                  TransformKey(time: 1.5, dx: 0.5, dy: 0, rotation: .pi / 4, scale: 1.5)]

        var b = Drawing(start: 0, end: end)
        b.marks = [Mark(kind: .ellipse, color: RGBA.palette[0], width: 0.006,
                        points: [StrokePoint(x: 100 / 1280, y: 280 / 720), StrokePoint(x: 260 / 1280, y: 440 / 720)])]
        editor.project.drawings = [a, b]

        let corners = Renderer.corners(b, at: 0, size: size)
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let region = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        do {
            let samples = try await Tracker.track(asset: asset, region: region, videoSize: size,
                                                  from: player.frameStart(0), to: end, progress: { _ in })
            editor.applyTrack(drawingID: b.id, samples: samples, startTime: player.frameStart(0), size: size)
            if let last = samples.last {
                print(String(format: "SELFTEST TRACK: %d frames, last t=%.3f shift=(%.1f, %.1f) px",
                             samples.count, last.time, last.shift.x, last.shift.y))
            }
            try await Exporter.exportVideo(asset: asset, project: editor.project, burnNotes: false,
                                           to: output, register: { _ in }, progress: { _ in })
            print("SELFTEST OK")
            exit(0)
        } catch {
            print("SELFTEST FAIL: \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor
    static func run(input: URL, output: URL) async {
        let editor = Shared.editor
        let player = Shared.player
        await editor.open(url: input)
        guard let asset = player.asset else {
            print("SELFTEST FAIL: could not open \(input.path)")
            exit(1)
        }
        let fps = player.fps
        // Real frame start times, read from the file, never frame ÷ fps.
        func f(_ frame: Int) -> Double { player.frameStart(frame) }
        print("SELFTEST GRID: \(player.frameTimes.count) frames, first at \(player.frameTimes.first ?? -1)s, then \(player.frameTimes.dropFirst().prefix(2).map { String(format: "%.6f", $0) })")
        let red = RGBA.palette[0]
        let yellow = RGBA.palette[2]

        // 1. A held drawing from frame 0 to 1 second: squiggle, arrow, box, text.
        let squiggle = (0..<60).map { i -> StrokePoint in
            let t = Double(i) / 59
            return StrokePoint(x: 0.1 + 0.3 * t, y: 0.3 + 0.08 * sin(t * .pi * 4), p: 0.3 + 0.7 * t)
        }
        var held = Drawing(start: f(0), end: f(Int(fps.rounded())))
        held.marks = [
            Mark(kind: .pen, color: red, width: 0.01, points: squiggle),
            Mark(kind: .arrow, color: yellow, width: 0.008,
                 points: [StrokePoint(x: 0.6, y: 0.7), StrokePoint(x: 0.8, y: 0.45)]),
            Mark(kind: .rectangle, color: RGBA.palette[4], width: 0.006,
                 points: [StrokePoint(x: 0.55, y: 0.2), StrokePoint(x: 0.9, y: 0.4)]),
            Mark(kind: .text, color: .init(r: 1, g: 1, b: 1), width: 0.008,
                 points: [StrokePoint(x: 0.1, y: 0.08)], text: "Jot self-test")
        ]

        // 2. Three animation keys "on twos" after one second: a ball moving.
        var keys: [Drawing] = []
        for k in 0..<3 {
            let start = Int(fps.rounded()) + k * 2
            var key = Drawing(start: f(start), end: f(start + 2), isFrameKey: true)
            let x = 0.3 + Double(k) * 0.15
            key.marks = [Mark(kind: .ellipse, color: RGBA.palette[1], width: 0.01,
                              points: [StrokePoint(x: x, y: 0.5), StrokePoint(x: x + 0.1, y: 0.68)])]
            keys.append(key)
        }

        editor.project.drawings = [held] + keys
        editor.project.notes = [
            Note(start: held.start, end: held.end, text: "Ranged note burned in as a caption for the first second")
        ]

        do {
            try await Exporter.exportVideo(
                asset: asset, project: editor.project, burnNotes: true, to: output,
                register: { _ in }, progress: { _ in }
            )
            let still = output.deletingPathExtension().appendingPathExtension("png")
            try await Exporter.exportFrame(asset: asset, time: (f(15) + f(16)) / 2,
                                           project: editor.project, burnNotes: true, to: still)
            editor.save()
            print("SELFTEST OK: \(output.path) and \(still.path)")
            exit(0)
        } catch {
            print("SELFTEST FAIL: \(error.localizedDescription)")
            exit(1)
        }
    }
}
