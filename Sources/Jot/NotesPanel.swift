//
//  NotesPanel.swift
//  Written feedback: the composer under the video, and the list on the right.
//
//  A note starts at the playhead and lasts 3 seconds; drag its blue bar on
//  the timeline's Notes row to move it or stretch it. With "Burn notes" on,
//  notes show as captions on the video and in the export.
//

import SwiftUI

/// The text box under the video.
struct NoteComposer: View {
    @ObservedObject var editor: Editor
    @ObservedObject var player: PlayerModel
    @State private var text = ""
    /// Hold this frame on screen while the note is up.
    @AppStorage("jot.freezeNewNotes") private var freezeNew = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Leave your feedback at this frame…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .font(.system(size: 13))
                    .focused($focused)
                    .onSubmit(post)

                HStack(spacing: 12) {
                    // Notes start at the playhead; drag their blue bar on
                    // the timeline to change when and how long.
                    Label(timecode(player.frameStart(player.currentFrame)), systemImage: "text.bubble")
                        .font(.system(size: 11, design: .monospaced))
                        .help("The note starts here, at the playhead")

                    Toggle(isOn: $freezeNew) {
                        Label("Freeze frame", systemImage: "snowflake").font(.system(size: 11))
                    }
                    .toggleStyle(.checkbox)
                    .help("Hold this frame on screen while the note is up, then carry on. The video gets longer by that time.")

                    Toggle("Burn notes into video", isOn: $editor.burnNotes)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .help("Show notes as captions on screen and in the export")
                }
                .foregroundStyle(Theme.secondary)
            }

            Button("Post", action: post)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || editor.videoURL == nil)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.stroke))
        .onAppear { editor.finishNote = { post() } }
    }

    private func post() {
        guard editor.videoURL != nil else { return }
        editor.addNote(text: text, freeze: freezeNew)
        text = ""
    }
}

/// The list of notes on the right.
struct NotesList: View {
    @ObservedObject var editor: Editor
    @ObservedObject var player: PlayerModel
    /// The note open for editing (double-click it here or on its timeline
    /// bar). Return or clicking away saves, Esc cancels.
    @State private var editingID: UUID?
    @State private var draft = ""
    @FocusState private var draftFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Notes").font(.headline)
                Text("\(editor.project.writtenNotes.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondary)
                Spacer()
                Button {
                    editor.copyNotes()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy all notes as text (⌥⌘C)")
                .disabled(editor.project.writtenNotes.isEmpty)
            }
            .padding(14)

            Divider().overlay(Theme.stroke)

            if editor.project.writtenNotes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 26))
                        .foregroundStyle(Theme.secondary)
                    Text("Notes you post appear here, pinned to their frame.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(editor.project.writtenNotes) { note in
                                row(note).id(note.id)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: editor.selectedNoteID) { _, id in
                        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                    }
                    // A double-click on a note's blue bar on the timeline.
                    .onChange(of: editor.noteToEdit) { _, id in
                        guard let id, let note = editor.project.writtenNotes.first(where: { $0.id == id }) else { return }
                        editor.noteToEdit = nil
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                        beginEditing(note)
                    }
                }
            }
        }
        .background(Theme.panel)
    }

    private func row(_ note: Note) -> some View {
        let selected = note.id == editor.selectedNoteID
        let showing = editor.project.captionNote(at: player.time)?.id == note.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(note.end.map { "\(timecode(note.start)) to \(timecode($0))" } ?? timecode(note.start))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.note)
                if note.isFreeze {
                    Text("hold \(String(format: "%.1f", note.length)) s")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                // The freeze tick: hold this note's first frame over its bar.
                Button {
                    editor.toggleFreeze(noteID: note.id)
                } label: {
                    Image(systemName: "snowflake")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(note.isFreeze ? Theme.note : Theme.secondary.opacity(0.5))
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(note.isFreeze
                      ? "Freeze is on: this frame holds for the note's whole bar. Click to turn off."
                      : "Freeze: hold this frame on screen for the note's whole bar")
                .accessibilityLabel(note.isFreeze ? "Freeze on" : "Freeze off")
                Button {
                    editor.deleteNote(note.id)
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.secondary)
                .help("Delete note")
            }
            if editingID == note.id {
                TextField("Note", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...8)
                    .focused($draftFocused)
                    .onSubmit { finishEditing() }
                    .onExitCommand { editingID = nil }
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.background))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.note.opacity(0.6)))
            } else {
                Text(note.text)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Theme.raised : Theme.background.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(showing ? Theme.note.opacity(0.7) : Theme.stroke)
        )
        .contentShape(Rectangle())
        // Double-click: edit the words. (Listed first so it is tried first.)
        .onTapGesture(count: 2) {
            beginEditing(note)
        }
        .onTapGesture {
            editor.selectedNoteID = note.id
            player.pause()
            player.seek(to: note.start)
        }
        .onChange(of: draftFocused) { _, focused in
            if !focused && editingID == note.id { finishEditing() }
        }
    }

    private func beginEditing(_ note: Note) {
        finishEditing()
        editor.selectedNoteID = note.id
        draft = note.text
        editingID = note.id
        DispatchQueue.main.async { draftFocused = true }
    }

    private func finishEditing() {
        guard let id = editingID else { return }
        editingID = nil
        editor.updateNoteText(id: id, text: draft)
    }
}
