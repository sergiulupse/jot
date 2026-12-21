//
//  JotApp.swift
//  The entry point: one window, the menu commands, and Finder integration.
//
//  The editor and player live in `Shared` rather than as SwiftUI state on the
//  App. The playhead changes 60 times a second; if the App observed it, the
//  whole menu bar would be rebuilt 60 times a second too. Views that need the
//  playhead observe it themselves.
//

import AppKit
import SwiftUI

enum Shared {
    static let player = PlayerModel()
    static let editor = Editor(player: player)
}

@main
struct JotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Jot", id: "main") {
            EditorView(editor: Shared.editor, player: Shared.player)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 1360, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Video…") { Shared.editor.presentOpenPanel() }
                    .keyboardShortcut("o")
                Button("Open Project…") { Shared.editor.presentOpenProject() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save") { Shared.editor.save(force: true) }
                    .keyboardShortcut("s")
                Button("Save Project As…") { Shared.editor.presentSaveAs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("Export Video with Annotations…") { Shared.editor.presentExportVideo() }
                    .keyboardShortcut("e")
                Button("Export Current Frame as PNG…") { Shared.editor.presentExportFrame() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button("Copy Notes as Text") { Shared.editor.copyNotes() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { Shared.editor.performUndo() }
                    .keyboardShortcut("z")
                Button("Redo") { Shared.editor.performRedo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandMenu("Draw") {
                Button("New Drawing") { Shared.editor.newDrawing() }
                Button("Add Blank Page (B)") { Shared.editor.insertBlankPage() }
                Button("Clear Drawings at Playhead") { Shared.editor.clearVisible() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
                Divider()
                Button("Select All Drawings on Screen") { Shared.editor.selectAllVisible() }
                Button("Duplicate Selection") { Shared.editor.duplicateSelection() }
                    .keyboardShortcut("d")
                Button("Copy Drawings (⌘C)") { Shared.editor.copySelection() }
                Button("Paste Drawings at Playhead (⌘V)") { Shared.editor.pasteAtPlayhead() }
                Button("Track Motion of Selected Drawing") { Shared.editor.trackSelected() }
                    .keyboardShortcut("t")
                Button("Clear Motion of Selection") { Shared.editor.clearMotion() }
                Button("Group Selected Layers") { Shared.editor.groupSelection() }
                    .keyboardShortcut("g")
                Button("Dispatch Group into Layers") { Shared.editor.ungroupSelection() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Split Selection into Separate Layers") { Shared.editor.splitSelection() }
                    .keyboardShortcut("g", modifiers: [.command, .option])
                Divider()
                Button("Move Layer Up") { Shared.editor.moveLayers(.up) }
                    .keyboardShortcut("]")
                Button("Move Layer Down") { Shared.editor.moveLayers(.down) }
                    .keyboardShortcut("[")
                Button("Move Layer to Top") { Shared.editor.moveLayers(.top) }
                    .keyboardShortcut("]", modifiers: [.command, .option])
                Button("Move Layer to Bottom") { Shared.editor.moveLayers(.bottom) }
                    .keyboardShortcut("[", modifiers: [.command, .option])
                Divider()
                Button("Toggle Frame-by-Frame Mode") { Shared.editor.frameMode.toggle() }
                Button("Toggle Onion Skin") { Shared.editor.onionSkin.toggle() }
            }
            CommandGroup(replacing: .help) {}
        }
    }
}

/// Handles videos opened from outside the app: double-click in Finder,
/// drop on the Dock icon, or `open -a Jot clip.mp4`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        Task { @MainActor in await Shared.editor.open(url: url) }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Tooltips come up almost at once instead of after the system's long
    /// wait (milliseconds). Set before the first window, for this app only.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 150])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        // Developer check: `Jot --selftest in.mp4 out.mp4` draws sample
        // annotations, exports, and quits. Proves the burn-in pipeline end to
        // end without touching the mouse.
        let args = CommandLine.arguments
        if let flag = args.firstIndex(of: "--selftest"), args.count > flag + 2 {
            let input = URL(fileURLWithPath: args[flag + 1])
            let output = URL(fileURLWithPath: args[flag + 2])
            Task { @MainActor in await SelfTest.run(input: input, output: output) }
        }
        if let flag = args.firstIndex(of: "--selftest-blank"), args.count > flag + 2 {
            let video = URL(fileURLWithPath: args[flag + 1])
            let output = URL(fileURLWithPath: args[flag + 2])
            Task { @MainActor in await SelfTest.blankPages(video: video, output: output) }
        }
        if let flag = args.firstIndex(of: "--selftest-track"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.trackWithHolds(video: video) }
        }
        if let flag = args.firstIndex(of: "--selftest-line"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.lineTool(video: video) }
        }
        if args.contains("--selftest-order") { SelfTest.layerOrder() }
        if let flag = args.firstIndex(of: "--selftest-edits"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.freezeEdits(video: video) }
        }
        if let flag = args.firstIndex(of: "--selftest-chain"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.freezeChain(video: video) }
        }
        if let flag = args.firstIndex(of: "--selftest-ripple"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.freezeRipple(video: video) }
        }
        if let flag = args.firstIndex(of: "--selftest-freeze"), args.count > flag + 1 {
            let video = URL(fileURLWithPath: args[flag + 1])
            Task { @MainActor in await SelfTest.freezePlayback(video: video) }
        }
        if let flag = args.firstIndex(of: "--export-video"), args.count > flag + 2 {
            let video = URL(fileURLWithPath: args[flag + 1])
            let output = URL(fileURLWithPath: args[flag + 2])
            Task { @MainActor in await SelfTest.exportProject(video: video, output: output) }
        }
        if let flag = args.firstIndex(of: "--render-frame"), args.count > flag + 3 {
            let video = URL(fileURLWithPath: args[flag + 1])
            let seconds = Double(args[flag + 2]) ?? 0
            let output = URL(fileURLWithPath: args[flag + 3])
            Task { @MainActor in await SelfTest.renderFrame(video: video, seconds: seconds, output: output) }
        }
        if let flag = args.firstIndex(of: "--selftest-motion"), args.count > flag + 2 {
            let input = URL(fileURLWithPath: args[flag + 1])
            let output = URL(fileURLWithPath: args[flag + 2])
            Task { @MainActor in await SelfTest.runMotion(input: input, output: output) }
        }
    }

    /// Last chance to save before quitting; stays open if that fails and
    /// you would rather not lose the work.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Shared.editor.secureWork() ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
