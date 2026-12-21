//
//  ToolPalette.swift
//  The floating vertical toolbar over the left edge of the video, in the
//  order you reach for things: tools, colour, width, then actions.
//

import SwiftUI

struct ToolPalette: View {
    @ObservedObject var editor: Editor
    @State private var showColours = false
    @State private var showWidth = false

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Tool.allCases) { tool in
                PaletteButton(
                    symbol: tool.symbol,
                    help: "\(tool.title) (\(String(tool.key).uppercased()))",
                    isOn: editor.tool == tool
                ) {
                    editor.tool = tool
                }
            }

            divider

            // Colour
            Button { showColours.toggle() } label: {
                Circle()
                    .fill(editor.color.color)
                    .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1.5))
                    .frame(width: 18, height: 18)
                    .frame(width: 30, height: 28)
            }
            .buttonStyle(.plain)
            .help("Colour (1 to 9)")
            .popover(isPresented: $showColours, arrowEdge: .trailing) { colourPicker }

            // Width
            Button { showWidth.toggle() } label: {
                Image(systemName: "lineweight")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 28)
            }
            .buttonStyle(.plain)
            .help("Line width and text size")
            .popover(isPresented: $showWidth, arrowEdge: .trailing) { widthPicker }

            divider

            PaletteButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)", isOn: false) {
                editor.undo()
            }
            .disabled(editor.undoStack.isEmpty)
            PaletteButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)", isOn: false) {
                editor.redo()
            }
            .disabled(editor.redoStack.isEmpty)
            PaletteButton(symbol: "rectangle.badge.plus", help: "Add a blank white page to draw on, here (B)", isOn: false) {
                editor.insertBlankPage()
            }
            PaletteButton(symbol: "trash", help: "Delete selected drawing (⌫)", isOn: false) {
                editor.deleteSelectedDrawing()
            }
            .disabled(editor.selection.isEmpty)

            // Motion tools appear once something is selected.
            if !editor.selection.isEmpty {
                divider
                PaletteButton(symbol: "plus.square.on.square", help: "Duplicate (⌘D). Option-drag also drags off a copy", isOn: false) {
                    editor.duplicateSelection()
                }
                PaletteButton(symbol: "rectangle.3.group", help: "Group selected layers (⌘G)", isOn: false) {
                    editor.groupSelection()
                }
                .disabled(!editor.canGroup)
                PaletteButton(symbol: "square.on.square.dashed", help: "Dispatch group into layers (⇧⌘G)", isOn: false) {
                    editor.ungroupSelection()
                }
                .disabled(!editor.canUngroup)
                PaletteButton(symbol: "square.split.2x2", help: "Split: every mark becomes its own layer (⌥⌘G)", isOn: false) {
                    editor.splitSelection()
                }
                .disabled(!editor.canSplitSelection)
                PaletteButton(symbol: "scope", help: "Track: follow the object under the drawing (⌘T)", isOn: false) {
                    editor.trackSelected()
                }
                .disabled(editor.selection.count != 1)
                PaletteButton(symbol: "arrow.counterclockwise.circle", help: "Clear motion: back to where it was drawn", isOn: false) {
                    editor.clearMotion()
                }
                .disabled(!editor.project.drawings.contains { editor.selection.contains($0.id) && !$0.keys.isEmpty })
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Theme.panel.opacity(0.94))
                .shadow(color: .black.opacity(0.4), radius: 8, y: 2)
        )
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.stroke))
    }

    private var divider: some View {
        Rectangle().fill(Theme.stroke).frame(width: 22, height: 1).padding(.vertical, 3)
    }

    private var colourPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 8), count: 5), spacing: 8) {
                ForEach(Array(RGBA.palette.enumerated()), id: \.offset) { index, swatch in
                    Button {
                        editor.color = swatch
                        showColours = false
                    } label: {
                        Circle()
                            .fill(swatch.color)
                            .overlay(Circle().stroke(Color.white, lineWidth: editor.color == swatch ? 2 : 0.5))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("Key \(index + 1)")
                }
            }
            ColorPicker("Custom", selection: Binding(
                get: { editor.color.color },
                set: { editor.color = RGBA($0) }
            ), supportsOpacity: false)
            .font(.caption)
        }
        .padding(12)
    }

    private var widthPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Width").font(.caption).foregroundStyle(Theme.secondary)
            Slider(value: $editor.width, in: 0.0015...0.03)
                .frame(width: 180)
            // A live preview of the stroke, at a 400-pixel-tall reference.
            Capsule()
                .fill(editor.color.color)
                .frame(width: 160, height: max(1, editor.width * 400))
                .frame(height: 14)
        }
        .padding(12)
    }
}

/// One square icon button in the palette.
private struct PaletteButton: View {
    let symbol: String
    let help: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isOn ? Color.black : Theme.text)
                .frame(width: 30, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isOn ? Theme.accent : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}
