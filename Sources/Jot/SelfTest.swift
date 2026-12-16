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
