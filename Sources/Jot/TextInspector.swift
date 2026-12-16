//
//  TextInspector.swift
//  The slim strip above the timeline for styling text.
//
//      Aa  Size [ 42 ] ──●──   Colour ■ ■ ■   Background ■  Opacity ──●── 80%
//
//  It ALWAYS keeps its place, even with no text selected (then it just says
//  so, dimmed). If it appeared and disappeared, the video above would jump
//  every time you clicked a label.
//
//  COLOUR here is the text's own colour, separate from the drawing colour
//  in the tool palette.
//
//  SIZE: hover over the number and scroll, or drag left and right on it, or
//  use the slider. It works on every selected text at once.
//  BACKGROUND: a rounded box behind the words, any colour, opacity 0 to 100%.
//  At 0% you get the plain outlined text.
//

import AppKit
import SwiftUI

struct TextInspector: View {
    @ObservedObject var editor: Editor
    /// Folded to a thin line to save space. Remembered between launches.
    @AppStorage("jot.textStripCollapsed") private var collapsed = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                collapsed.toggle()
            } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.secondary)
                    .frame(width: 16, height: collapsed ? 16 : 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Show the text controls" : "Fold the text controls away")
            .accessibilityLabel(collapsed ? "Show text controls" : "Hide text controls")

            if collapsed {
                compact
            } else {
                content
            }
        }
            .frame(height: collapsed ? 18 : 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.system(size: 11))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.stroke))
    }

    /// The folded strip: one thin line with just enough to know what is
    /// selected. Click the arrow to open it again.
    @ViewBuilder
    private var compact: some View {
        let texts = editor.selectedTexts
        HStack(spacing: 6) {
            Text("Text").font(.system(size: 10, weight: .semibold))
            if let first = texts.first?.mark {
                Circle().fill(first.color.color).frame(width: 7, height: 7)
                Text(String(format: "%.0f px", editor.textPixels(first)))
                    .font(.system(size: 10, design: .monospaced))
                if texts.count > 1 { Text("· \(texts.count) selected").font(.system(size: 10)) }
            }
        }
        .foregroundStyle(Theme.secondary)
        .contentShape(Rectangle())
        .onTapGesture { collapsed = false }
    }

    @ViewBuilder
    private var content: some View {
        let texts = editor.selectedTexts
        if texts.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "textformat.size")
                Text("Select text to change its size, colour and background")
            }
            .foregroundStyle(Theme.secondary.opacity(0.6))
        } else if let first = texts.first?.mark {
            let pixels = editor.textPixels(first)
            let background = first.background ?? RGBA(r: 0, g: 0, b: 0, a: 0)
            HStack(spacing: 12) {
                Image(systemName: "textformat.size")
                    .foregroundStyle(Theme.accent)
                Text(texts.count > 1 ? "\(texts.count) texts" : "Text")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.secondary)

                Text("Size").font(.system(size: 11))
                ScrubNumber(value: pixels, format: "%.0f") { delta in
                    editor.setTextSize(pixels: pixels + delta)
                }
                .frame(width: 44, height: 20)
                .help("Hover and scroll, or drag sideways, to change the size")
                Slider(value: Binding(
                    get: { pixels },
                    set: { editor.setTextSize(pixels: $0) }
                ), in: 8...300)
                .frame(width: 110)

                Divider().frame(height: 16)

                // The text's OWN colour, independent of the drawing colour.
                Text("Colour").font(.system(size: 11))
                ColorPicker("", selection: Binding(
                    get: { first.color.color },
                    set: { editor.setTextColour(RGBA($0)) }
                ), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 32)
                ForEach([RGBA(r: 1, g: 1, b: 1), RGBA.palette[2], RGBA.palette[3], RGBA.palette[4], RGBA.palette[0]], id: \.self) { swatch in
                    Button {
                        editor.setTextColour(swatch)
                    } label: {
                        Circle()
                            .fill(swatch.color)
                            .overlay(Circle().stroke(Color.white.opacity(first.color == swatch ? 0.95 : 0.3),
                                                     lineWidth: first.color == swatch ? 2 : 1))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                }

                Divider().frame(height: 16)

                Text("Background").font(.system(size: 11))
                ColorPicker("", selection: Binding(
                    get: { Color(.sRGB, red: background.r, green: background.g, blue: background.b) },
                    set: { editor.setTextBackground(colour: RGBA($0)) }
                ), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 32)
                // Quick swatches: black, white, the brand lavender.
                ForEach([RGBA(r: 0, g: 0, b: 0), RGBA(r: 1, g: 1, b: 1), RGBA(r: 0.79, g: 0.71, b: 0.95)], id: \.self) { swatch in
                    Button {
                        editor.setTextBackground(colour: swatch)
                    } label: {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(swatch.color)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.4)))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                }

                Text("Opacity").font(.system(size: 11))
                Slider(value: Binding(
                    get: { background.a },
                    set: { editor.setTextBackground(opacity: $0) }
                ), in: 0...1)
                .frame(width: 110)
                ScrubNumber(value: background.a * 100, format: "%.0f%%") { delta in
                    editor.setTextBackground(opacity: background.a + delta / 100)
                }
                .frame(width: 44, height: 20)
                .help("Hover and scroll, or drag sideways, to change the opacity")
                Spacer(minLength: 0)
            }
        }
    }
}

/// A number you change by hovering and scrolling, or by dragging
/// sideways.
struct ScrubNumber: View {
    let value: Double
    let format: String
    let onDelta: (Double) -> Void

    var body: some View {
        Text(String(format: format, value))
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.raised))
            .overlay(ScrubCatcher(onDelta: onDelta))
    }
}

/// The invisible AppKit layer that catches the scroll wheel and the drag,
/// which SwiftUI views do not report on macOS.
private struct ScrubCatcher: NSViewRepresentable {
    let onDelta: (Double) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onDelta = onDelta
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onDelta = onDelta
    }

    final class CatcherView: NSView {
        var onDelta: ((Double) -> Void)?
        private var lastX: CGFloat?

        override func scrollWheel(with event: NSEvent) {
            // Trackpads report fine-grained deltas, wheels report clicks.
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 3 : event.scrollingDeltaY
            if delta != 0 { onDelta?(Double(delta)) }
        }

        override func mouseDown(with event: NSEvent) {
            lastX = event.locationInWindow.x
        }

        override func mouseDragged(with event: NSEvent) {
            guard let lastX else { return }
            let dx = event.locationInWindow.x - lastX
            self.lastX = event.locationInWindow.x
            onDelta?(Double(dx) / 4)   // a quarter step per point: precise
        }

        override func mouseUp(with event: NSEvent) {
            lastX = nil
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}
