//
//  Editor.swift
//  The brain of the app: the open video, its drawings and notes, the current
//  tool, undo, saving the sidecar, and kicking off exports.
//
//  WHERE A NEW STROKE GOES
//  --------------------------------------------------------------------------
//  This is the one rule worth understanding, because it decides how Jot feels.
//
//  Hold mode (the default):
//    Arrows, boxes, ellipses and text ALWAYS start their own drawing, so each
//    one can be moved, animated, retimed and edited on its own.
//    Pen and highlighter strokes group: if the selected drawing is on screen
//    and holds only freehand strokes, the new stroke joins it, so a word or
//    a scribble written in several strokes moves as one. Otherwise a new
//    drawing starts on this frame and holds for `holdSeconds`.
//    Press N to force a fresh one. Split (in the palette or the Draw menu)
//    breaks an existing group back into one layer per mark.
//
//  Frame mode (the "almost animation" mode):
//    Strokes join the key that starts on this exact frame, or create one that
//    holds for `holdFrames` frames (animating "on twos" by default). A new key
//    cuts short any earlier key still holding over this frame, and never runs
//    into the next one. Frame-by-frame sketching, on top of footage.
//
//  SAVING
//  --------------------------------------------------------------------------
//  ⌘S saves right now, ⇧⌘S saves the project anywhere you like, and ⇧⌘O
//  opens a saved project (it finds its video, or asks where it went).
//  Every change is written, 0.6 seconds after you stop, to `clip.mp4.jot`
//  next to the video. Open the video again and everything is back. Nothing is
//  written for a video you only watched.
//

import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

final class Editor: ObservableObject {
    let player: PlayerModel

    // MARK: Document
    @Published var project = JotProject(videoFileName: "")
    @Published private(set) var videoURL: URL?

    // MARK: Tool settings
    @Published var tool: Tool = .pen { didSet { lineStarted = false } }
    /// The line tool has its first click and waits for the second. Setting
    /// it to false (Esc, undo, another tool) drops the unfinished line.
    @Published var lineStarted = false
    @Published var color: RGBA = RGBA.palette[0]
    /// Line width as a fraction of video height. 0.006 is ~6px at 1080p.
    @Published var width: Double = 0.006
    @Published var frameMode = false
    @Published var holdFrames = 2
    @Published var holdSeconds: Double = 2
    @Published var onionSkin = true
    @Published var burnNotes = true
    /// The red Animate button (K). Off: moving a layer just puts it
    /// somewhere else, for its whole life on screen. On: every move, turn or
    /// resize sets a motion key on the current frame.
    @Published var animateMode = false
    /// Groups opened on the timeline: their layers show as rows under them,
    /// and clicking on the video picks a layer inside instead of the group.
    @Published var expandedGroups: Set<UUID> = []
    /// Timeline edges snap to other layers, notes and the playhead.
    @Published var snapping = true

    // MARK: Selection and status
    /// Every selected drawing. The select tool can grab several at once
    /// (shift-click, drag a box, ⌘A) and move, rotate or scale them together.
    @Published var selection: Set<UUID> = []

    /// The one selected drawing, for the many places that only need one
    /// (new strokes join it, notes pin to it, [ and ] retime it).
    var selectedDrawingID: UUID? {
        get {
            // With several selected, prefer the most recently created.
            project.drawings.flattened.last { selection.contains($0.id) }?.id
        }
        set { selection = newValue.map { [$0] } ?? [] }
    }
    @Published var selectedNoteID: UUID?
    /// The text mark open in the edit box. The canvas hides it meanwhile so
    /// the old words do not show through the box.
    @Published var editingTextMarkID: UUID?
    /// Set by a double-click on a note's timeline bar; the notes list opens
    /// that note for editing and clears it.
    @Published var noteToEdit: UUID?
    @Published var alertMessage: String?
    @Published private(set) var isExporting = false
    @Published private(set) var exportProgress: Double = 0
    @Published private(set) var exportLabel = ""

    // MARK: Saving
    /// Where this project is saved. Normally `clip.mp4.jot` next to the
    /// video; after Save Project As, wherever you chose.
    @Published private(set) var projectURL: URL?
    /// When the project last reached the disk, for the "Saved" indicator.
    @Published private(set) var lastSaved: Date?
    /// True between an edit and the save that follows it.
    @Published private(set) var hasUnsavedChanges = false

    // MARK: Undo
    @Published private(set) var undoStack: [JotProject] = []
    @Published private(set) var redoStack: [JotProject] = []

    private var exportSession: AVAssetExportSession?
    private var autosave: AnyCancellable?
    private var dirtyWatch: AnyCancellable?
    private var freezeWatch: AnyCancellable?
    private var warnedAboutSaving = false
    /// Files whatever is still being typed (the text box on the video, the
    /// note field). Set by those views; called before the video changes or
    /// the app quits, so half-typed words never vanish or land on another
    /// video.
    var finishText: (() -> Void)?
    var finishNote: (() -> Void)?
    private var eraseCheckpointPending = false
    /// The project as it was when the current note drag began.
    var noteDragBase: JotProject?
    /// When the inspector last changed a text style (see `styleCheckpoint`).
    var lastStyleChange = Date.distantPast

    init(player: PlayerModel) {
        self.player = player
        // Freeze notes tell the player where to pause during playback.
        freezeWatch = $project
            .map(\.freezes)
            .sink { [weak player] freezes in player?.freezes = freezes }
        // Any change marks the project unsaved straight away...
        dirtyWatch = $project
            .dropFirst()
            .sink { [weak self] _ in self?.hasUnsavedChanges = true }
        // ...and 0.6 s after you stop, it is written to disk.
        autosave = $project
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.hasUnsavedChanges else { return }
                self.save()
            }
    }

    // MARK: - Opening

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a video to annotate"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in await self.open(url: url) }
    }

    /// Opens a video, or a .jot project (which then opens its video).
    @MainActor
    func open(url: URL) async {
        if url.pathExtension.lowercased() == "jot" {
            await openProject(at: url)
            return
        }
        // Save BEFORE reading: this may be the video that is already open,
        // with an edit that has not reached the disk yet.
        guard secureWork() else { return }
        let sidecar = sidecarURL(for: url)
        await load(video: url, project: readProject(at: sidecar), projectURL: sidecar)
    }

    /// The shared tail of opening a video and opening a project.
    @MainActor
    private func load(video url: URL, project loaded: JotProject?, projectURL target: URL) async {
        do {
            try await player.load(url: url)
            videoURL = url
            projectURL = target
            lineStarted = false
            undoStack = []
            redoStack = []
            selectedDrawingID = nil
            selectedNoteID = nil
            project = upgraded(loaded, at: target) ?? JotProject(videoFileName: url.lastPathComponent)
            // A project just converted from an older Jot still has to be saved.
            hasUnsavedChanges = loaded.map { $0.version < JotProject.currentVersion } ?? false
            warnedAboutSaving = false
            lastSaved = FileManager.default.fileExists(atPath: target.path)
                ? (try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                : nil
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch {
            alertMessage = "Could not open \(url.lastPathComponent).\n\(error.localizedDescription)"
        }
    }

    // MARK: - Sidecar file

    /// Converts a project saved by an older Jot to today's timeline times.
    /// The original file is copied aside first (`… .v1-backup.jot`), once,
    /// so the conversion can never cost a single annotation.
    private func upgraded(_ loaded: JotProject?, at url: URL) -> JotProject? {
        guard let loaded, loaded.version < JotProject.currentVersion else { return loaded }
        let backup = url.deletingPathExtension().appendingPathExtension("v1-backup.jot")
        if FileManager.default.fileExists(atPath: url.path),
           !FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.copyItem(at: url, to: backup)
        }
        return loaded.migratedToTimeline()
    }

    func sidecarURL(for video: URL) -> URL {
        video.appendingPathExtension("jot")
    }

    /// Reads a .jot file. Missing file: nil, start fresh. Unreadable file:
    /// it is copied aside first (`… .unreadable.jot`), so the autosave that
    /// follows can never destroy work that a later version might recover.
    private func readProject(at url: URL) -> JotProject? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(JotProject.self, from: data)
        } catch {
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable.jot")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: url, to: backup)
            alertMessage = "Jot could not read \(url.lastPathComponent), so it started fresh. The old file was kept as \(backup.lastPathComponent)."
            return nil
        }
    }

    // MARK: - Save, Save As, Open Project

    /// Writes the project to `projectURL`. Autosave calls this quietly; ⌘S
    /// calls it with `force` so even an empty project gets a file.
    /// Returns false only when there was something to save and it failed.
    @discardableResult
    func save(force: Bool = false) -> Bool {
        guard let video = videoURL, let url = projectURL else { return true }
        // Do not litter folders with empty files for videos only watched.
        if !force && project.isEmpty && !FileManager.default.fileExists(atPath: url.path) {
            hasUnsavedChanges = false
            return true
        }
        var snapshot = project
        snapshot.videoFileName = video.lastPathComponent
        snapshot.videoPath = video.path   // so a project saved elsewhere finds its video
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            lastSaved = Date()
            hasUnsavedChanges = false
            return true
        } catch {
            if !warnedAboutSaving || force {
                warnedAboutSaving = true
                alertMessage = "Jot could not save to \(url.deletingLastPathComponent().path) (\(error.localizedDescription)). Use File > Save Project As to save it somewhere else."
            }
            return false
        }
    }

    /// Makes sure nothing is lost before another video opens or the app
    /// quits. If the project cannot be saved where it lives (a read-only
    /// folder, a full or missing disk), asks what to do. Returns false when
    /// the answer is to stay.
    func secureWork() -> Bool {
        finishText?()
        finishNote?()
        while hasUnsavedChanges {
            warnedAboutSaving = true   // the question below says it already
            if save() { return true }
            let alert = NSAlert()
            alert.messageText = "Your annotations are not saved"
            alert.informativeText = "Jot cannot write to the folder this project is in. Save the project somewhere else to keep your work."
            alert.addButton(withTitle: "Save As…")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Discard").hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn: presentSaveAs()
            case .alertThirdButtonReturn: hasUnsavedChanges = false
            default: return false
            }
        }
        return true
    }

    /// ⇧⌘S: save the project as a .jot file anywhere. From then on, autosave
    /// keeps that file up to date.
    func presentSaveAs() {
        guard let video = videoURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.jotType]
        panel.nameFieldStringValue = (projectURL ?? sidecarURL(for: video)).lastPathComponent
        panel.directoryURL = (projectURL ?? video).deletingLastPathComponent()
        panel.message = "Save the annotation project to keep working on it later"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        projectURL = url
        save(force: true)
    }

    /// ⇧⌘O: pick a .jot project and carry on where you left off.
    func presentOpenProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.jotType]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Jot project (.jot)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in await self.openProject(at: url) }
    }

    /// Opens a .jot and finds its video: where it was when saved, then next
    /// to the project, and if both fail, asks you to point at it.
    @MainActor
    func openProject(at url: URL) async {
        guard secureWork() else { return }
        guard let loaded = readProject(at: url) else {
            if alertMessage == nil { alertMessage = "Could not open \(url.lastPathComponent)." }
            return
        }
        let fm = FileManager.default
        let besideProject = url.deletingLastPathComponent().appendingPathComponent(loaded.videoFileName)
        var video: URL?
        if let path = loaded.videoPath, fm.fileExists(atPath: path) {
            video = URL(fileURLWithPath: path)
        } else if fm.fileExists(atPath: besideProject.path) {
            video = besideProject
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
            panel.message = "Where is \(loaded.videoFileName)? It has moved since the project was saved."
            panel.directoryURL = url.deletingLastPathComponent()
            if panel.runModal() == .OK { video = panel.url }
        }
        guard let video else { return }
        await load(video: video, project: loaded, projectURL: url)
    }

    /// The .jot file type, declared from its extension.
    static let jotType = UTType(filenameExtension: "jot") ?? .json


    // MARK: - Undo

    /// Call BEFORE any change you want to be undoable.
    func checkpoint() {
        undoStack.append(project)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(project)
        project = previous
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        project = next
    }

    /// Menu-level undo. While typing in a text field, ⌘Z belongs to the text.
    func performUndo() {
        if NSApp.keyWindow?.firstResponder is NSTextView {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
        } else if lineStarted {
            lineStarted = false   // take back the first click
        } else {
            undo()
        }
    }

    func performRedo() {
        if NSApp.keyWindow?.firstResponder is NSTextView {
            NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
        } else {
            redo()
        }
    }

    // MARK: - Reading drawings

    func visibleDrawings(at time: Double) -> [Drawing] {
        project.drawings(at: time)
    }

    /// The animation keys just before and just after the current frame,
    /// shown as faint red and green ghosts in frame mode.
    func onionNeighbours(at time: Double) -> (previous: Drawing?, next: Drawing?) {
        let current = player.frameStart(player.frameIndex(at: time))
        let keys = project.drawings.filter(\.isFrameKey)
        let previous = keys
            .filter { $0.start < current - Timing.epsilon && !$0.isVisible(at: time) }
            .max(by: { $0.start < $1.start })
        let next = keys
            .filter { $0.start > current + Timing.epsilon }
            .min(by: { $0.start < $1.start })
        return (previous, next)
    }

    var selectedDrawing: Drawing? {
        selectedDrawingID.flatMap { drawing($0) }
    }

    // MARK: - Adding marks

    /// Files a finished mark into the right drawing (see the header comment).
    func commit(mark: Mark, at time: Double) {
        checkpoint()
        let index = targetDrawingIndex(at: time, kind: mark.kind)
        var stored = mark
        // Drawing onto a layer that has been moved, rotated or scaled: the
        // stroke is where you see it on screen, but the layer stores marks
        // in its own unmoved space. Undo the layer's motion on the points so
        // the stroke lands exactly under the pen, and moves with the layer.
        let size = player.videoSize
        if let affine = project.drawings[index].affine(at: time, size: size) {
            let back = affine.inverted()
            stored.points = mark.points.map { s in
                let p = CGPoint(x: s.x * size.width, y: s.y * size.height).applying(back)
                return StrokePoint(x: p.x / size.width, y: p.y / size.height, p: s.p)
            }
            stored.width = mark.width / max(0.01, project.drawings[index].motion(at: time).scale)
        }
        project.drawings[index].marks.append(stored)
        selectedDrawingID = project.drawings[index].id
    }

    private func targetDrawingIndex(at time: Double, kind: Mark.Kind) -> Int {
        let frame = player.frameIndex(at: time)
        let start = player.frameStart(frame)
        let half = player.frameDuration / 2

        if frameMode {
            if let existing = project.drawings.firstIndex(where: {
                $0.isFrameKey && abs($0.start - start) < half
            }) {
                return existing
            }
            // Cut short any earlier key still holding over this frame.
            for i in project.drawings.indices where project.drawings[i].isFrameKey
                && project.drawings[i].start < start - Timing.epsilon
                && project.drawings[i].end > start + Timing.epsilon {
                project.drawings[i].end = start
            }
            // Count real frames, not seconds: on files with uneven timing
            // "hold 2 frames" must still mean exactly 2 pictures.
            var end = player.frameStart(frame + holdFrames)
            if let nextKey = project.drawings
                .filter({ $0.isFrameKey && $0.start > start + Timing.epsilon })
                .map(\.start).min() {
                end = min(end, nextKey)
            }
            end = min(end, max(player.duration, start + player.frameDuration))
            project.drawings.append(Drawing(start: start, end: end, isFrameKey: true))
            return project.drawings.count - 1
        }

        // Only freehand strokes group, and only with other freehand strokes.
        let freehand: Set<Mark.Kind> = [.pen, .highlighter]
        if freehand.contains(kind),
           let id = selectedDrawingID,
           let index = project.drawings.firstIndex(where: { $0.id == id }),
           project.drawings[index].isVisible(at: time),
           !project.drawings[index].isGroup,
           project.drawings[index].marks.allSatisfy({ freehand.contains($0.kind) }) {
            return index
        }
        // On a blank page a drawing stays for the rest of the page.
        var end = project.blankPage(at: start).map { $0.start + $0.length }
            ?? min(start + holdSeconds, player.duration)
        if end <= start { end = start + player.frameDuration }
        project.drawings.append(Drawing(start: start, end: end))
        return project.drawings.count - 1
    }

    // MARK: - Eraser

    /// Called on mouse down with the eraser. The undo checkpoint is only taken
    /// if something actually gets erased, so empty swipes do not clog undo.
    func beginErase() {
        eraseCheckpointPending = true
    }

    /// Removes every visible mark touching `point` (in the space of `size`).
    func erase(at point: CGPoint, size: CGSize, time: Double) {
        let tolerance: CGFloat = 6
        var erased = false
        // Walks into groups too, mapping the pointer back through each
        // layer's motion so it is tested against the unmoved marks.
        func sweep(_ list: inout [Drawing], point: CGPoint) {
            for i in list.indices where list[i].isVisible(at: time) {
                let local = list[i].affine(at: time, size: size).map { point.applying($0.inverted()) } ?? point
                if var kids = list[i].children {
                    sweep(&kids, point: local)
                    list[i].children = kids
                    continue
                }
                let before = list[i].marks.count
                list[i].marks.removeAll { Renderer.hitTest($0, point: local, size: size, tolerance: tolerance) }
                if list[i].marks.count != before { erased = true }
            }
            list.removeAll { !$0.isGroup && $0.marks.isEmpty }
            list.removeAll { $0.children?.isEmpty == true }
        }
        var drawings = project.drawings
        sweep(&drawings, point: point)
        guard erased else { return }
        if eraseCheckpointPending {
            checkpoint()
            eraseCheckpointPending = false
        }
        project.drawings = drawings
        fitGroups()
    }

    // MARK: - Drawing commands

    /// The next stroke starts a brand new drawing.
    func newDrawing() {
        selectedDrawingID = nil
    }

    func deleteSelectedDrawing() {
        if selection.isEmpty, let page = project.notes.first(where: { $0.id == selectedNoteID && $0.isBlank }) {
            deleteNote(page.id)
            return
        }
        guard !selection.isEmpty else { return }
        checkpoint()
        project.drawings.remove(selection)
        fitGroups()
        selection = []
    }

    // MARK: - Duplicate, copy, paste

    /// Drawings copied with ⌘C, waiting for ⌘V. Kept inside Jot rather than
    /// on the system clipboard, so copying text elsewhere never wipes them.
    private var clipboard: [Drawing] = []

    /// A fresh copy of a drawing: new identities for it and every mark (so
    /// the copy is a separate layer), shifted on screen by `offset`
    /// (fractions of the frame) and in time by `timeShift` seconds.
    private func clone(_ drawing: Drawing, offset: CGPoint, timeShift: Double) -> Drawing {
        var copy = drawing
        copy.id = UUID()
        copy.marks = drawing.marks.map { mark in
            var m = mark
            m.id = UUID()
            m.points = mark.points.map { StrokePoint(x: $0.x + offset.x, y: $0.y + offset.y, p: $0.p) }
            return m
        }
        // Shifting the pivot with the points keeps any motion identical,
        // just displaced.
        if let pivot = drawing.pivot {
            copy.pivot = StrokePoint(x: pivot.x + offset.x, y: pivot.y + offset.y)
        }
        copy.start += timeShift
        copy.end += timeShift
        copy.keys = drawing.keys.map { var k = $0; k.time += timeShift; return k }
        copy.children = drawing.children?.map { clone($0, offset: offset, timeShift: timeShift) }
        return copy
    }

    /// ⌘D: copies of the selected drawings, exactly in place on top of the
    /// originals. The copies become the selection, so the next drag moves
    /// the copy and leaves the original behind. Returns their ids.
    @discardableResult
    func duplicateSelection(offset: CGPoint = .zero) -> Set<UUID> {
        let originals = project.drawings.flattened.filter { selection.contains($0.id) }
        guard !originals.isEmpty else { return [] }
        checkpoint()
        var copies: [Drawing] = []
        for original in originals {
            let copy = clone(original, offset: offset, timeShift: 0)
            // Right above the original, in the same group if it is in one.
            if !project.drawings.insert([copy], after: original.id) {
                project.drawings.append(copy)
            }
            copies.append(copy)
        }
        fitGroups()
        selection = Set(copies.map(\.id))
        if tool != .select { tool = .select }
        return selection
    }

    /// ⌘C: remember the selected drawings.
    func copySelection() {
        clipboard = project.drawings.flattened.filter { selection.contains($0.id) }
    }

    var canPaste: Bool { !clipboard.isEmpty }

    /// ⌘V: paste the copied drawings so they start on the current frame,
    /// keeping their spacing, length and motion. Same place on screen, so
    /// a label can be carried to a later shot exactly where it was.
    func pasteAtPlayhead() {
        guard let earliest = clipboard.map(\.start).min() else { return }
        checkpoint()
        let shift = player.frameStart(player.currentFrame) - earliest
        let copies = clipboard.map { drawing -> Drawing in
            var copy = clone(drawing, offset: .zero, timeShift: shift)
            // Pasted near the end, a drawing would run past the video. Cut
            // it at the last frame instead (keeping at least one frame).
            copy.end = min(copy.end, max(player.duration, copy.start + player.frameDuration))
            return copy
        }
        project.drawings.append(contentsOf: copies)
        selection = Set(copies.map(\.id))
        tool = .select
    }

    // MARK: - Split and text editing

    /// True when some selected drawing holds more than one mark.
    var canSplitSelection: Bool {
        project.drawings.contains { selection.contains($0.id) && !$0.isGroup && $0.marks.count > 1 }
    }

    /// Breaks every selected drawing into one drawing per mark. Each piece
    /// keeps the same timing, motion keys and pivot, so nothing visibly
    /// moves; they just become independent layers.
    func splitSelection() {
        guard canSplitSelection else { return }
        checkpoint()
        var result: [Drawing] = []
        var newSelection: Set<UUID> = []
        for drawing in project.drawings {
            guard selection.contains(drawing.id), drawing.marks.count > 1 else {
                result.append(drawing)
                continue
            }
            for mark in drawing.marks {
                var piece = drawing
                piece.id = UUID()
                piece.marks = [mark]
                result.append(piece)
                newSelection.insert(piece.id)
            }
        }
        project.drawings = result
        selection = newSelection
    }

    /// A text mark under a point (in the space of `size`), with where its
    /// top-left corner appears on screen right now (normalised), so the edit
    /// box can open exactly on top of it.
    func textMark(at point: CGPoint, size: CGSize, time: Double)
        -> (drawingID: UUID, mark: Mark, screenAnchor: CGPoint, scale: Double)? {
        for drawing in project.drawings.flattened.reversed()
        where !drawing.isGroup && isShowing(drawing.id, at: time) {
            let affine = screenAffine(of: drawing.id, at: time, size: size)
            let local = affine.map { point.applying($0.inverted()) } ?? point
            for mark in drawing.marks.reversed() where mark.kind == .text {
                guard Renderer.textBounds(mark, size: size).insetBy(dx: -4, dy: -4).contains(local),
                      let anchor = mark.points.first else { continue }
                var p = CGPoint(x: anchor.x * size.width, y: anchor.y * size.height)
                if let affine { p = p.applying(affine) }
                let scale = affine.map { Double(hypot($0.a, $0.b)) } ?? 1
                return (drawing.id, mark, CGPoint(x: p.x / size.width, y: p.y / size.height), scale)
            }
        }
        return nil
    }

    /// Replaces the words of one text mark. Empty text deletes the mark,
    /// and the drawing too if that was all it held.
    func updateText(drawingID: UUID, markID: UUID, text: String, boxWidth: Double? = nil) {
        guard let mark = drawing(drawingID)?.marks.first(where: { $0.id == markID }),
              mark.text != text || (boxWidth != nil && mark.boxWidth != boxWidth) else { return }
        checkpoint()
        update(drawingID) { d in
            guard let m = d.marks.firstIndex(where: { $0.id == markID }) else { return }
            if text.isEmpty {
                d.marks.remove(at: m)
            } else {
                d.marks[m].text = text
                if let boxWidth { d.marks[m].boxWidth = boxWidth }
            }
        }
        if drawing(drawingID)?.marks.isEmpty == true {
            project.drawings.remove([drawingID])
            fitGroups()
            selection.remove(drawingID)
        }
    }

    /// Bottom text handles: set where the text box starts (left edge, as a
    /// fraction of frame width) and how wide it is. No undo step here: the
    /// canvas takes one checkpoint when the drag begins.
    func setTextBox(drawingID: UUID, markID: UUID, left: Double, width: Double) {
        update(drawingID) { d in
            guard let m = d.marks.firstIndex(where: { $0.id == markID }), !d.marks[m].points.isEmpty else { return }
            d.marks[m].points[0].x = left
            d.marks[m].boxWidth = width
        }
    }

    /// Arrow end points (select tool): moves point `index` of a mark to
    /// `point`, given in the layer's own space as fractions of the frame.
    /// The canvas takes one undo checkpoint when the drag begins.
    func setMarkPoint(drawingID: UUID, markID: UUID, index: Int, to point: CGPoint) {
        update(drawingID) { d in
            guard let m = d.marks.firstIndex(where: { $0.id == markID }),
                  d.marks[m].points.indices.contains(index) else { return }
            d.marks[m].points[index].x = point.x
            d.marks[m].points[index].y = point.y
        }
    }

    /// The arrow's bend dot (select tool): bend it through `point`, in the
    /// layer's own space as fractions of the frame. Straightens when dragged
    /// back onto the line.
    func bendArrow(drawingID: UUID, markID: UUID, through point: CGPoint) {
        let size = player.videoSize
        // "Back on the line" means within about 4 pixels of it.
        let straighten = 4 / Double(max(1, min(size.width, size.height)))
        update(drawingID) { d in
            guard let m = d.marks.firstIndex(where: { $0.id == markID }) else { return }
            d.marks[m].bend(through: point, straighten: straighten)
        }
    }

    // MARK: - Selecting layers on the canvas

    /// The top-most visible drawing under a point (in the space of `size`).
    func drawingAt(_ point: CGPoint, size: CGSize, time: Double) -> UUID? {
        /// Does `point` (in the space this layer is drawn in) touch it?
        func hits(_ drawing: Drawing, _ point: CGPoint) -> Bool {
            guard drawing.isVisible(at: time) else { return false }
            let local = drawing.affine(at: time, size: size).map { point.applying($0.inverted()) } ?? point
            if let kids = drawing.children { return kids.contains { hits($0, local) } }
            // Precise hit on a line first, then anywhere inside a box,
            // ellipse or text, which is what people actually click on.
            return drawing.marks.contains { Renderer.hitTest($0, point: local, size: size, tolerance: 6) }
                || drawing.marks.contains {
                    [.rectangle, .ellipse, .text].contains($0.kind)
                        && Renderer.bounds($0, size: size).insetBy(dx: -4, dy: -4).contains(local)
                }
        }
        for drawing in visibleDrawings(at: time).reversed() where hits(drawing, point) {
            // A group that is OPEN on the timeline gives up the layer inside
            // it that was clicked; a closed group is picked as a whole.
            if drawing.isGroup, expandedGroups.contains(drawing.id), let kids = drawing.children {
                let local = drawing.affine(at: time, size: size).map { point.applying($0.inverted()) } ?? point
                if let inner = kids.reversed().first(where: { hits($0, local) }) { return inner.id }
            }
            return drawing.id
        }
        return nil
    }

    /// Visible drawings touched by a dragged selection box.
    func drawings(in rect: CGRect, size: CGSize, time: Double) -> Set<UUID> {
        Set(visibleDrawings(at: time).filter { drawing in
            let pts = Renderer.corners(drawing, at: time, size: size)
            guard !pts.isEmpty else { return false }
            let xs = pts.map(\.x), ys = pts.map(\.y)
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            return box.intersects(rect)
        }.map(\.id))
    }

    /// ⌘A: everything on screen right now, ready to move.
    func selectAllVisible() {
        selection = Set(visibleDrawings(at: player.time).map(\.id))
        if !selection.isEmpty { tool = .select }
    }

    // MARK: - Move, rotate, scale (auto-key)

    /// Applies one move/rotate/scale gesture to every drawing in `ids`, as a
    /// group around the group's pivot `groupPivot`. With Animate on, the
    /// result is recorded as a key on the current frame; with it off, the
    /// layer (or its whole animation) is simply placed somewhere new. Everything here is in the
    /// pixel space of `size`, the canvas the gesture happened on.
    ///
    /// THE MATH, in words: each layer already has its own transform
    /// "scale and rotate around my pivot c, then shift by o". The gesture is
    /// another transform around the group pivot P. Doing both in a row is
    /// still "scale, rotate around c, shift", just with bigger numbers:
    ///   rotation adds, scale multiplies, and the new shift o' is wherever
    ///   the gesture sends the old (c + o), minus c.
    func applyGroupTransform(
        ids: Set<UUID>, rotation: Double, scale: Double, translation: CGPoint,
        groupPivot: CGPoint, size: CGSize, at time: Double
    ) {
        guard !ids.isEmpty, size.width > 0, size.height > 0 else { return }
        checkpoint()
        project.drawings = transformedTree(ids: ids, rotation: rotation, scale: scale, translation: translation,
                                           groupPivot: groupPivot, size: size, at: time)
    }

    /// The whole layer tree as it WOULD be after the gesture, without
    /// saving it. The canvas draws this live while you drag, which is how a
    /// layer inside a group can be previewed correctly; mouse-up saves it.
    func transformedTree(
        ids: Set<UUID>, rotation: Double, scale: Double, translation: CGPoint,
        groupPivot: CGPoint, size: CGSize, at time: Double
    ) -> [Drawing] {
        var tree = project.drawings
        guard !ids.isEmpty, size.width > 0, size.height > 0 else { return tree }
        let keyTime = player.frameStart(player.frameIndex(at: time))
        let cosR = cos(rotation), sinR = sin(rotation)


        for id in ids {
            guard var drawing = self.drawing(id) else { continue }
            // A layer inside a group lives in the group's space. Turn the
            // on-screen gesture into that space: same turn and scale, the
            // pivot mapped back through the group, the drag un-rotated.
            var pivotHere = groupPivot
            var dragHere = translation
            if let parent = parentAffine(of: id, at: keyTime, size: size) {
                let back = parent.inverted()
                pivotHere = groupPivot.applying(back)
                let linear = CGAffineTransform(a: back.a, b: back.b, c: back.c, d: back.d, tx: 0, ty: 0)
                dragHere = translation.applying(linear)
            }
            if drawing.pivot == nil {
                let box = Renderer.bounds(drawing, size: size, at: keyTime)
                guard !box.isNull else { continue }
                drawing.pivot = StrokePoint(x: box.midX / size.width, y: box.midY / size.height)
            }
            let c = CGPoint(x: drawing.pivot!.x * size.width, y: drawing.pivot!.y * size.height)
            func step(_ m: Motion, _ t: Double) -> TransformKey {
                let vx = c.x + m.dx * size.width - pivotHere.x
                let vy = c.y + m.dy * size.height - pivotHere.y
                let nx = (vx * cosR - vy * sinR) * scale + pivotHere.x + dragHere.x
                let ny = (vx * sinR + vy * cosR) * scale + pivotHere.y + dragHere.y
                return TransformKey(time: t, dx: (nx - c.x) / size.width, dy: (ny - c.y) / size.height,
                                    rotation: m.rotation + rotation, scale: max(0.02, m.scale * scale))
            }

            if animateMode {
                // ANIMATE ON: record a key on this frame.
                let key = step(drawing.motion(at: keyTime), keyTime)
                drawing.keys.removeAll { abs($0.time - keyTime) < player.frameDuration / 2 }
                drawing.keys.append(key)
                drawing.keys.sort { $0.time < $1.time }
            } else if drawing.keys.count > 1 {
                // ANIMATE OFF, layer already animated: move the whole
                // animation, so every key shifts together and the motion
                // keeps its shape.
                drawing.keys = drawing.keys.map { step(Motion($0), $0.time) }
            } else {
                // ANIMATE OFF, still layer: one key holds its new place for
                // its whole life. One key means no motion, so no diamond.
                let current = drawing.keys.first.map(Motion.init) ?? .identity
                drawing.keys = [step(current, drawing.start)]
            }
            let updated = drawing
            tree.mutate(id) { $0 = updated }
        }
        for i in tree.indices where tree[i].isGroup { tree[i].fitToChildren() }
        return tree
    }


    /// Removes all motion from the selected layers: back to where drawn.
    func clearMotion() {
        guard project.drawings.flattened.contains(where: { selection.contains($0.id) && !$0.keys.isEmpty }) else { return }
        checkpoint()
        for id in selection {
            update(id) { $0.keys = []; $0.pivot = nil }
        }
    }

    /// Timeline: slide one key in time. No sort while dragging, so the key
    /// keeps its index under the cursor; `finishKeyDrag` sorts.
    func setKeyTime(drawing id: UUID, index: Int, time: Double) {
        update(id) { d in
            guard d.keys.indices.contains(index) else { return }
            d.keys[index].time = time
        }
    }

    /// Drop of a dragged key. If it landed on another key's frame, it
    /// REPLACES that key (the one you were
    /// holding wins). Then keys are put back in time order.
    func finishKeyDrag(drawing id: UUID, index: Int) {
        let half = player.frameDuration / 2
        update(id) { d in
            guard d.keys.indices.contains(index) else { return }
            let dropped = d.keys[index]
            var keys = d.keys
            keys.remove(at: index)
            keys.removeAll { abs($0.time - dropped.time) < half }
            keys.append(dropped)
            keys.sort { $0.time < $1.time }
            d.keys = keys
        }
    }


    func deleteKey(drawing id: UUID, index: Int) {
        guard let d = drawing(id), d.keys.indices.contains(index) else { return }
        checkpoint()
        update(id) { d in
            d.keys.remove(at: index)
            if d.keys.isEmpty { d.pivot = nil }
        }
    }

    /// Timeline: slide a whole drawing in time. Its motion keys travel with
    /// it, so the animation keeps its shape.
    func moveDrawing(id: UUID, toStart start: Double) {
        guard let d = drawing(id) else { return }
        let shift = start - d.start
        // A group carries everything inside it along.
        func slide(_ d: inout Drawing) {
            d.start += shift
            d.end += shift
            for k in d.keys.indices { d.keys[k].time += shift }
            if var kids = d.children {
                for i in kids.indices { slide(&kids[i]) }
                d.children = kids
            }
        }
        update(id) { slide(&$0) }
    }

    func clearVisible() {
        let ids = Set(visibleDrawings(at: player.time).map(\.id))
        guard !ids.isEmpty else { return }
        checkpoint()
        project.drawings.removeAll { ids.contains($0.id) }
        selectedDrawingID = nil
    }

    /// Moves or trims a drawing. Timeline drags call this many times per
    /// second, so the caller takes one checkpoint at the start of the drag.
    func setTiming(id: UUID, start: Double, end: Double) {
        let minimum = player.frameDuration
        update(id) { d in
            guard !d.isGroup else { return }   // a group's length follows its layers
            d.start = start
            d.end = max(end, start + minimum)
        }
    }

    /// [ key: the selected drawing now starts at the playhead.
    func setSelectedIn() {
        guard let d = selectedDrawing else { return }
        let start = player.frameStart(player.currentFrame)
        guard start < d.end - Timing.epsilon else { return }
        checkpoint()
        setTiming(id: d.id, start: start, end: d.end)
    }

    /// ] key: the selected drawing now ends after the frame under the playhead.
    func setSelectedOut() {
        guard let d = selectedDrawing else { return }
        let end = player.frameStart(player.currentFrame + 1)
        guard end > d.start + Timing.epsilon else { return }
        checkpoint()
        setTiming(id: d.id, start: d.start, end: end)
    }

    /// Up and down arrows: hop between drawings.
    func jumpToDrawing(forward: Bool) {
        let now = player.frameStart(player.currentFrame)
        let starts = project.drawings.sorted { $0.start < $1.start }
        let target = forward
            ? starts.first { $0.start > now + Timing.epsilon }
            : starts.last { $0.start < now - Timing.epsilon }
        guard let target else { return }
        selectedDrawingID = target.id
        player.pause()
        player.seek(to: target.start)
    }

    // MARK: - Notes

    /// A note starts on the frame under the playhead and stays up for
    /// `JotProject.captionHold` seconds; drag its blue bar on the timeline
    /// to move it or change how long it lasts.
    func addNote(text: String, freeze: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        checkpoint()
        let start = player.frameStart(player.currentFrame)
        var note = Note(start: start, text: trimmed)
        // A blank page already stands still, so a note on it needs no freeze
        // and stays within the page.
        let page = project.blankPage(at: start)
        let freeze = freeze && page == nil
        // A plain note cannot outlast the video. A freeze brings its own
        // time, so it always gets its full length, even at the very end.
        note.end = freeze ? start + JotProject.captionHold
            : max(start + player.frameDuration,
                  min(start + JotProject.captionHold, page.map { $0.start + $0.length } ?? player.duration))
        project.notes.append(note)
        project.notes.sort { $0.start < $1.start }
        selectedNoteID = note.id
        if freeze {
            changeFreeze(noteID: note.id) { p in
                if let i = p.notes.firstIndex(where: { $0.id == note.id }) { p.notes[i].freeze = true }
            }
        }
    }


    /// Inserts a blank white page to draw on, in front of the frame under the
    /// playhead; on the last frame, after it. Drag its bar to move it, its
    /// ends to make it longer or shorter.
    func insertBlankPage() {
        guard videoURL != nil, !isExporting else { return }
        player.pause()
        checkpoint()
        let atEnd = player.currentFrame >= player.lastFrame && player.map.pause(at: player.time) == nil
        let start = atEnd ? player.duration : player.frameStart(player.currentFrame)
        var page = Note(start: start, end: start + JotProject.captionHold, text: "")
        page.blank = true
        let id = page.id
        project.notes.append(page)
        changeFreeze(noteID: id) { p in
            if let i = p.notes.firstIndex(where: { $0.id == id }) { p.notes[i].freeze = true }
        }
        project.notes.sort { $0.start < $1.start }
        selection = []
        selectedNoteID = id
        if let page = project.notes.first(where: { $0.id == id }) { player.seek(to: page.start) }
    }

    func deleteNote(_ id: UUID) {
        checkpoint()
        // What was drawn or written on a blank page outlives it: it lands on
        // the video, starting where the page stood.
        var kept: Set<UUID> = []
        if let page = project.notes.first(where: { $0.id == id }), page.isBlank {
            func on(_ t: Double) -> Bool {
                t >= page.start - Timing.epsilon && t < page.start + page.length - Timing.epsilon
            }
            kept = Set(project.drawings.filter { on($0.start) }.map(\.id)
                + project.notes.filter { $0.id != id && on($0.start) }.map(\.id))
        }
        // Deleting a freeze removes its inserted time too.
        changeFreeze(noteID: id) { p in
            p.notes.removeAll { $0.id == id }
        }
        // Near the end of the video there may be no room left where the page
        // stood. Slide those back so they still show, whole if they can.
        let length = player.duration
        func back(_ start: Double, _ end: Double) -> Double {
            end > length + Timing.epsilon ? player.snap(max(0, start + length - end)) - start : 0
        }
        for i in project.drawings.indices where kept.contains(project.drawings[i].id) {
            let d = project.drawings[i]
            let shift = back(d.start, d.end)
            if shift != 0 { project.drawings[i] = d.retimed { min(length, $0 + shift) } }
        }
        for i in project.notes.indices where kept.contains(project.notes[i].id) {
            let n = project.notes[i]
            guard let end = n.end else { continue }
            let shift = back(n.start, end)
            if shift != 0 { (project.notes[i].start, project.notes[i].end) = (n.start + shift, min(length, end + shift)) }
        }
        fitGroups()
        if selectedNoteID == id { selectedNoteID = nil }
    }

    /// Notes as plain text, ready to paste into a chat, an email or a ticket.
    func notesAsText() -> String {
        let title = videoURL?.lastPathComponent ?? "Video"
        let rows = project.writtenNotes.map { note -> String in
            let when = note.end.map { "\(timecode(note.start)) to \(timecode($0))" } ?? timecode(note.start)
            return "[\(when)] \(note.text)"
        }
        return ([title] + rows).joined(separator: "\n")
    }

    func copyNotes() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(notesAsText(), forType: .string)
    }

    // MARK: - Export

    func presentExportVideo() {
        guard let video = videoURL, let asset = player.asset, !isExporting else { return }
        player.pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.nameFieldStringValue = video.deletingPathExtension().lastPathComponent + "_jot.mp4"
        panel.directoryURL = video.deletingLastPathComponent()
        panel.message = "Export the video with annotations burned in"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let snapshot = project
        let burn = burnNotes
        isExporting = true
        exportProgress = 0
        exportLabel = "Exporting \(url.lastPathComponent)"
        Task { @MainActor in
            do {
                try await Exporter.exportVideo(
                    asset: asset,
                    project: snapshot,
                    burnNotes: burn,
                    to: url,
                    register: { self.exportSession = $0 },
                    progress: { self.exportProgress = $0 }
                )
                self.isExporting = false
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self.isExporting = false
                if (error as? CancellationError) == nil {
                    self.alertMessage = error.localizedDescription
                }
            }
            self.exportSession = nil
        }
    }

    func cancelExport() {
        exportSession?.cancelExport()
        trackTask?.cancel()
    }

    // MARK: - Motion tracking

    private var trackTask: Task<Void, Never>?

    /// ⌘T: makes the selected drawing follow what is under it, from the
    /// current frame to the end of the drawing. See Tracker.swift.
    func trackSelected() {
        guard let id = selectedDrawingID,
              let drawing = project.drawings.first(where: { $0.id == id }),
              let asset = player.asset, !isExporting else {
            if selectedDrawingID != nil && project.drawings.first(where: { $0.id == selectedDrawingID }) == nil {
                alertMessage = "Tracking works on layers that are not inside a group. Dispatch the group first, or track the whole group."
            }
            return
        }
        player.pause()
        let size = player.videoSize
        let startFrame = player.currentFrame
        let start = player.frameStart(startFrame)
        guard drawing.isVisible(at: player.time) else {
            alertMessage = "Move the playhead onto the selected drawing first, then track."
            return
        }
        guard project.blankPage(at: start) == nil else {
            alertMessage = "A blank page has nothing to track. Move the playhead onto the video."
            return
        }
        let corners = Renderer.corners(drawing, at: start, size: size)
        guard !corners.isEmpty else { return }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let region = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)

        isExporting = true
        exportProgress = 0
        exportLabel = "Tracking motion"
        trackTask = Task { @MainActor in
            defer { self.isExporting = false; self.trackTask = nil }
            do {
                let map = self.player.map
                let samples = try await Tracker.track(
                    asset: asset, region: region, videoSize: size,
                    // The tracker reads the video file, which knows nothing
                    // of freezes and pages: go there and back in its time.
                    from: map.source(at: start), to: map.source(at: drawing.end),
                    progress: { self.exportProgress = $0 }
                ).flatMap { sample -> [Tracker.Sample] in
                    // A frozen frame gets a key where its hold begins and one
                    // where it ends, so the drawing stands still in between.
                    // Nothing lands before the playhead or past the drawing.
                    let shown = map.shown(sample.time)
                    let from = max(shown.lowerBound, start)
                    let to = min(shown.upperBound, drawing.end)
                    let times = to - from > Timing.epsilon ? [from, to] : [from]
                    return times.map { Tracker.Sample(time: $0, shift: sample.shift) }
                }
                guard samples.count > 1 else {
                    self.alertMessage = "Jot could not lock on to anything under that drawing. Try a tighter shape around something with clear detail."
                    return
                }
                self.applyTrack(drawingID: id, samples: samples, startTime: start, size: size)
            } catch is CancellationError {
                // Cancelled from the progress overlay: keep things as they were.
            } catch {
                self.alertMessage = "Tracking failed. \(error.localizedDescription)"
            }
        }
    }

    /// Turns tracked shifts into motion keys. Keys already inside the
    /// tracked span are replaced; keys before it are kept.
    func applyTrack(drawingID: UUID, samples: [Tracker.Sample], startTime: Double, size: CGSize) {
        guard let i = project.drawings.firstIndex(where: { $0.id == drawingID }) else { return }
        checkpoint()
        var drawing = project.drawings[i]
        if drawing.pivot == nil {
            let box = Renderer.bounds(drawing, size: size)
            drawing.pivot = StrokePoint(x: box.midX / size.width, y: box.midY / size.height)
        }
        let base = drawing.motion(at: startTime)
        let last = samples.last?.time ?? startTime
        drawing.keys.removeAll { $0.time >= startTime - Timing.epsilon && $0.time <= last + Timing.epsilon }
        for sample in samples {
            drawing.keys.append(TransformKey(
                time: player.frameStart(player.frameIndex(at: sample.time + Timing.epsilon)),
                dx: base.dx + sample.shift.x / size.width,
                dy: base.dy + sample.shift.y / size.height,
                rotation: base.rotation,
                scale: base.scale
            ))
        }
        drawing.keys.sort { $0.time < $1.time }
        project.drawings[i] = drawing
    }

    func presentExportFrame() {
        guard let video = videoURL, let asset = player.asset else { return }
        player.pause()
        let frame = player.currentFrame
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = video.deletingPathExtension().lastPathComponent + "_f\(frame).png"
        panel.directoryURL = video.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let snapshot = project
        let burn = burnNotes
        let time = player.time
        Task { @MainActor in
            do {
                try await Exporter.exportFrame(asset: asset, time: time, project: snapshot, burnNotes: burn, to: url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self.alertMessage = error.localizedDescription
            }
        }
    }
}
