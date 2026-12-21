//
//  EditorView.swift
//  The main window: video with the drawing sheet and tool palette, the
//  timeline, the transport bar, the note composer, and the notes list.
//
//  KEYBOARD (when you are not typing in a text field)
//  --------------------------------------------------------------------------
//  Space          play / pause
//  ← →            one frame back / forward
//  ⌥← ⌥→          one animation step (the hold length) in frame mode
//  ⇧← ⇧→          one second
//  ↑ ↓            previous / next drawing
//  V              select: move, rotate, scale drawings (auto-keys motion)
//  ⌘A             select every drawing on screen
//  ⌘D             duplicate the selection (Option-drag: drag off a copy)
//  ⌘C ⌘V          copy drawings, paste them starting at the playhead
//  ⌘T             track: the selected drawing follows the object under it
//  K              Animate on / off (red: moves set keys on this frame)
//  ⌘S ⇧⌘S ⇧⌘O     save now / save project as / open project
//  P H A R O T E  pen, highlighter, arrow, box, ellipse, text, eraser
//  1 to 9         colours
//  N              start a new drawing with the next stroke
//  F              frame-by-frame mode on / off
//  S              onion skin on / off
//  L              loop on / off
//  [ ]            selected drawing starts / ends at the playhead
//  ⌫              delete selected drawing
//  Esc            deselect
//

import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @ObservedObject var editor: Editor
    @ObservedObject var player: PlayerModel

    /// Where the text tool was clicked, in normalised video coordinates.
    @State private var textAnchor: CGPoint?
    @State private var textValue = ""
    /// Set when the box is editing existing text rather than adding new.
    @State private var editingText: TextEditTarget?
    /// Width of the text box being typed in, as a fraction of frame width.
    @State private var textBoxWidth: Double = 0.45
    @FocusState private var textFocused: Bool
    @State private var keyMonitor: Any?
    @State private var dropTargeted = false
    /// The window's height, so the timeline can take up to a third of it.
    @State private var windowHeight: CGFloat = 900

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                stage
                if editor.videoURL != nil {
                    // Always present, so the video never jumps when you
                    // select a label; it dims when no text is selected.
                    TextInspector(editor: editor)
                    TimelineView(editor: editor, player: player, maxLanesHeight: windowHeight * 0.3)
                        .padding(.horizontal, 4)
                    transport
                    NoteComposer(editor: editor, player: player)
                }
            }
            .padding(12)

            if editor.videoURL != nil {
                NotesList(editor: editor, player: player)
                    .frame(width: 300)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Theme.stroke).frame(width: 1)
                    }
            }
        }
        .background(Theme.background)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { windowHeight = geo.size.height }
                .onChange(of: geo.size.height) { _, height in windowHeight = height }
        })
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .onAppear(perform: installKeyMonitor)
        .onDisappear(perform: removeKeyMonitor)
        .alert("Jot", isPresented: Binding(
            get: { editor.alertMessage != nil },
            set: { if !$0 { editor.alertMessage = nil } }
        )) {
            Button("OK") { editor.alertMessage = nil }
        } message: {
            Text(editor.alertMessage ?? "")
        }
        .overlay { if editor.isExporting { exportOverlay } }
        .navigationTitle(editor.videoURL?.lastPathComponent ?? "Jot")
    }

    // MARK: - Stage (video + canvas + palette)

    private var stage: some View {
        GeometryReader { geo in
            let videoRect = AVMakeRect(
                aspectRatio: player.videoSize,
                insideRect: CGRect(origin: .zero, size: geo.size)
            )
            ZStack(alignment: .topLeading) {
                Color.black
                if editor.videoURL != nil {
                    PlayerLayerView(player: player.player)
                    AnnotationCanvas(editor: editor, player: player, onTextRequest: { anchor in
                        commitText()
                        textAnchor = anchor
                        textValue = ""
                        // A sensible box: just under half the
                        // frame, never running off the right edge.
                        textBoxWidth = min(0.45, max(0.12, 0.98 - anchor.x))
                        DispatchQueue.main.async { textFocused = true }
                    }, onTextEdit: { target in
                        commitText()
                        editingText = target
                        editor.editingTextMarkID = target.mark.id   // hide it while the box is open
                        textAnchor = target.screenAnchor
                        textValue = target.mark.text ?? ""
                        // Older text has no box yet: give it one exactly as
                        // wide as it is now, so nothing re-wraps by surprise.
                        textBoxWidth = target.mark.boxWidth ?? {
                            let size = player.videoSize
                            return Double(Renderer.textBounds(target.mark, size: size).width / size.width) + 0.005
                        }()
                        DispatchQueue.main.async { textFocused = true }
                    })
                    if let anchor = textAnchor {
                        textField(at: anchor, in: videoRect)
                    }
                } else {
                    emptyState.frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .overlay(alignment: .leading) {
                if editor.videoURL != nil {
                    ToolPalette(editor: editor).padding(12)
                }
            }
            .overlay(alignment: .topTrailing) {
                if editor.frameMode {
                    Label("Frame by frame  ·  on \(editor.holdFrames)s", systemImage: "square.stack.3d.down.right")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Theme.frameKey.opacity(0.9)))
                        .foregroundStyle(.black)
                        .padding(12)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(dropTargeted ? Theme.accent
                        : (editor.animateMode && editor.videoURL != nil ? Color.red : Color.clear),
                        lineWidth: 3)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "pencil.and.scribble")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("Drop a video here")
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.text)
            Text("or press ⌘O. Draw on any frame, write notes, export with everything burned in.")
                .foregroundStyle(Theme.secondary)
            Button("Open Video…") { editor.presentOpenPanel() }
                .controlSize(.large)
                .padding(.top, 6)
        }
    }

    /// The text box: a real multi-line editor drawn at the
    /// size the text will be, wrapping at the box width.
    ///   Return        new line / new paragraph
    ///   ⌘Return       done (so does clicking anywhere else)
    ///   Esc           cancel, nothing changes
    private func textField(at anchor: CGPoint, in rect: CGRect) -> some View {
        // Editing existing text: match its own colour and size. New text:
        // use the palette's current colour and width.
        let width = editingText?.mark.width ?? editor.width
        let scale = editingText?.scale ?? 1
        let colour = (editingText?.mark.color ?? editor.color).color
        let fontSize = max(10, width * 6 * rect.height * scale)
        // The column the words wrap in: exactly the box width the renderer
        // will use, so what you type is how it will look.
        let column = max(40, textBoxWidth * rect.width * scale)
        let inset: CGFloat = 5   // the editor's own margin either side
        let font = Font.system(size: fontSize, weight: .bold)

        // An invisible copy of the text sets the size, and the editor is laid
        // on top of it at exactly that size, so the box hugs the words and
        // grows downward line by line as you type. (On its own, an editor
        // stretches to fill every bit of height it is offered.)
        return Text(textValue.isEmpty ? " " : textValue + " ")
            .font(font)
            .padding(.horizontal, inset)
            .padding(.vertical, 2)
            .frame(width: column + inset * 2, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .overlay {
                TextEditor(text: $textValue)
                    .font(font)
                    .foregroundStyle(colour)
                    .scrollContentBackground(.hidden)
                    .scrollDisabled(true)
                    .focused($textFocused)
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.contains(.command) else { return .ignored }   // plain Return: new line
                        commitText()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        cancelText()
                        return .handled
                    }
            }
        .frame(width: column + inset * 2, alignment: .topLeading)
        .background(Color.black.opacity(0.35))
        .overlay(Rectangle().stroke(colour.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .overlay(alignment: .bottomTrailing) {
            Text("⌘↩ done · esc cancel")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.7))
                .padding(.horizontal, 4)
                .background(Color.black.opacity(0.6))
                .offset(y: 14)
        }
        .offset(x: rect.minX + anchor.x * rect.width - inset,
                y: rect.minY + anchor.y * rect.height)
        .onChange(of: textFocused) { _, isFocused in
            if !isFocused { commitText() }
        }
    }

    /// Esc: leave everything exactly as it was.
    private func cancelText() {
        textAnchor = nil
        textValue = ""
        editingText = nil
        editor.editingTextMarkID = nil
    }

    private func commitText() {
        guard let anchor = textAnchor else { return }
        textAnchor = nil
        let text = textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        textValue = ""
        editor.editingTextMarkID = nil
        if let target = editingText {
            // Editing: replace the words in place. Emptying it deletes it.
            editingText = nil
            editor.updateText(drawingID: target.drawingID, markID: target.mark.id, text: text, boxWidth: textBoxWidth)
            return
        }
        guard !text.isEmpty else { return }
        let mark = Mark(
            kind: .text,
            color: editor.color,
            width: editor.width,
            points: [StrokePoint(x: anchor.x, y: anchor.y)],
            text: text,
            boxWidth: textBoxWidth
        )
        editor.commit(mark: mark, at: player.time)
    }

    // MARK: - Transport bar

    /// The full bar, or in a small window a compact one that leaves out what
    /// can be read elsewhere, so nothing is ever squashed.
    private var transport: some View {
        ViewThatFits(in: .horizontal) {
            transportBar(compact: false)
            transportBar(compact: true)
        }
    }

    private func transportBar(compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 14) {
            iconButton(player.isPlaying ? "pause.fill" : "play.fill", help: "Play / pause (Space)") {
                player.togglePlay()
            }
            Menu("\(rateLabel(player.rate))×") {
                ForEach([0.25, 0.5, 1, 1.5, 2] as [Float], id: \.self) { rate in
                    Button("\(rateLabel(rate))×") { player.rate = rate }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Playback speed")

            iconButton("backward.frame.fill", help: "Previous frame (←)") { player.step(-1) }
            iconButton("forward.frame.fill", help: "Next frame (→)") { player.step(1) }
            iconButton("repeat", help: "Loop (L)", isOn: player.loops) { player.loops.toggle() }
            iconButton("rectangle.badge.plus", help: "Add a blank white page to draw on, here (B)") {
                editor.insertBlankPage()
            }
            animateButton(compact: compact)
            // Right under the layer rows: one step up or down the stack.
            HStack(spacing: 2) {
                moveButton("arrow.up", "Move layer up (⌘])", .up)
                moveButton("arrow.down", "Move layer down (⌘[)", .down)
            }
            iconButton(player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", help: "Mute") {
                player.isMuted.toggle()
            }

            Spacer(minLength: 0)

            Text(timecode(player.frameStart(player.currentFrame)) + (compact ? "" : " / \(timecode(player.duration))"))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.text)
            if !compact {
                Text("f \(player.currentFrame)  ·  \(String(format: "%g", (player.fps * 100).rounded() / 100)) fps")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
            }

            Spacer(minLength: 0)

            saveStatus(compact: compact)

            // Hold length for the next drawing, in the current mode.
            if editor.frameMode {
                Stepper(value: $editor.holdFrames, in: 1...12) {
                    Text("on \(editor.holdFrames)s").font(.system(size: 11, design: .monospaced))
                }
                .help("How many frames each animation key holds")
                Toggle("Onion", isOn: $editor.onionSkin)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .help("Show the previous key in red and the next in green (S)")
            } else {
                Stepper(value: $editor.holdSeconds, in: 0.5...30, step: 0.5) {
                    Text("hold \(String(format: "%g", editor.holdSeconds))s").font(.system(size: 11, design: .monospaced))
                }
                .help("How long a new drawing stays on screen")
            }

            Toggle(isOn: $editor.frameMode) {
                Label("Frames", systemImage: "square.stack.3d.down.right")
            }
            .toggleStyle(.button)
            .labelStyle(BarLabel(iconOnly: compact))
            .help("Frame-by-frame drawing (F)")
            .accessibilityLabel("Frames")

            Button {
                editor.presentExportVideo()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .labelStyle(BarLabel(iconOnly: compact))
            .tint(Theme.accent.opacity(0.85))
            .foregroundStyle(.black)
            .help("Export video with annotations (⌘E)")
            .accessibilityLabel("Export")
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }

    /// The red record button. Off: grey outline. On: solid red, and the
    /// video gets a red frame so you never forget it is recording keys.
    private func animateButton(compact: Bool) -> some View {
        Button {
            editor.animateMode.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(editor.animateMode ? Color.red : Color.clear)
                    .overlay(Circle().stroke(editor.animateMode ? Color.red : Theme.secondary, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                if !compact {
                    Text("Animate").font(.system(size: 11, weight: .semibold))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(editor.animateMode ? Color.white : Theme.text)
            .background(Capsule().fill(editor.animateMode ? Color.red.opacity(0.85) : Theme.raised))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Animate (K): when on, moving, turning or resizing a layer sets a key on this frame. When off, it just moves the layer.")
        .accessibilityLabel(editor.animateMode ? "Animate on" : "Animate off")
    }

    /// "Saved 14:32" or "Unsaved changes". Click to show the project file.
    private func saveStatus(compact: Bool) -> some View {
        let label: String
        if editor.hasUnsavedChanges {
            label = "Unsaved changes"
        } else if let saved = editor.lastSaved {
            label = "Saved " + saved.formatted(date: .omitted, time: .shortened)
        } else {
            label = "Not saved yet"
        }
        return Button {
            if let url = editor.projectURL, FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                editor.save(force: true)
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(editor.hasUnsavedChanges ? Theme.frameKey : Color.green.opacity(0.8))
                    .frame(width: 6, height: 6)
                if !compact {
                    // Always as wide as its longest text, so the bar holds
                    // still while you work.
                    Text("Unsaved changes").hidden()
                        .overlay(alignment: .leading) { Text(label) }
                        .font(.system(size: 11))
                }
            }
            .frame(minHeight: 16)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .foregroundStyle(Theme.secondary)
        }
        .buttonStyle(.plain)
        .help(label + "\n" + (editor.projectURL.map { "Project file: \($0.path)\nClick to show it in Finder. ⌘S saves, ⇧⌘S saves elsewhere." } ?? ""))
    }

    private func rateLabel(_ rate: Float) -> String {
        String(format: "%g", rate)
    }

    private func iconButton(_ symbol: String, help: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isOn ? Theme.accent : Theme.text)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    /// Greyed out when nothing is selected or it is already at that end.
    private func moveButton(_ symbol: String, _ help: String, _ move: LayerMove) -> some View {
        let possible = editor.canMoveLayers(move)
        return iconButton(symbol, help: help) { editor.moveLayers(move) }
            .disabled(!possible)
            .opacity(possible ? 1 : 0.35)
    }

    // MARK: - Export overlay

    private var exportOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
            VStack(spacing: 12) {
                Text(editor.exportLabel).font(.headline)
                ProgressView(value: editor.exportProgress)
                    .frame(width: 280)
                Text("\(Int(editor.exportProgress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondary)
                Button("Cancel") { editor.cancelExport() }
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        }
    }

    // MARK: - Drag and drop

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in await editor.open(url: url) }
        }
        return true
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        editor.finishText = { commitText() }
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the key was ours, so it does not beep or reach
    /// anything else.
    private func handleKey(_ event: NSEvent) -> Bool {
        // Never steal keys from a text field being typed in.
        if NSApp.keyWindow?.firstResponder is NSTextView { return false }
        guard editor.videoURL != nil, !editor.isExporting else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌘A: select every drawing on screen (text fields keep their own ⌘A,
        // because this whole function steps aside while one is focused).
        if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "a": editor.selectAllVisible(); return true
            // Copy and paste of drawings. Handled here, not in the menu, so
            // ⌘C / ⌘V in the notes and text boxes keep working on text.
            case "c" where !editor.selection.isEmpty: editor.copySelection(); return true
            case "v" where editor.canPaste: editor.pasteAtPlayhead(); return true
            default: break
            }
        }
        if mods.contains(.command) || mods.contains(.control) { return false }

        switch event.keyCode {
        case 49: player.togglePlay(); return true                                    // space
        case 123: player.step(-stepSize(mods)); return true                            // ←
        case 124: player.step(stepSize(mods)); return true                             // →
        case 126: editor.jumpToDrawing(forward: false); return true                    // ↑
        case 125: editor.jumpToDrawing(forward: true); return true                     // ↓
        case 51, 117: editor.deleteSelectedDrawing(); return true                      // ⌫ ⌦
        case 53 where editor.lineStarted: editor.lineStarted = false; return true      // esc: drop the line
        case 53: editor.selectedDrawingID = nil; editor.selectedNoteID = nil; return true  // esc
        default: break
        }

        guard let character = event.charactersIgnoringModifiers?.lowercased().first else { return false }
        if let tool = Tool.allCases.first(where: { $0.key == character }) {
            editor.tool = tool
            return true
        }
        if let digit = character.wholeNumberValue, (1...RGBA.palette.count).contains(digit) {
            editor.color = RGBA.palette[digit - 1]
            return true
        }
        switch character {
        case "n": editor.newDrawing()
        case "b": editor.insertBlankPage()
        case "f": editor.frameMode.toggle()
        case "s": editor.onionSkin.toggle()
        case "l": player.loops.toggle()
        case "k": editor.animateMode.toggle()
        case "[": editor.setSelectedIn()
        case "]": editor.setSelectedOut()
        default: return false
        }
        return true
    }

    private func stepSize(_ mods: NSEvent.ModifierFlags) -> Int {
        if mods.contains(.shift) { return max(1, Int(player.fps.rounded())) }
        if mods.contains(.option) { return editor.holdFrames }
        return 1
    }
}

/// Icon and words, or just the icon when the bar is short of room.
private struct BarLabel: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            if !iconOnly { configuration.title }
        }
    }
}
