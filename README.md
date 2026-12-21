# Jot

Open a video, draw on any frame, export a new video with your notes on it.

A free, open-source video feedback app for macOS. Built with Claude Code.

If it helps you - great! I will add more features in the future, you don't have to credit anybody.

<img src="docs/jot.jpg" alt="Jot with a video open, an arrow and a box drawn on it, and a frozen note on the timeline" width="900">

## Install

Requires macOS 14 or later on Apple Silicon.

Download the `.dmg` from [Releases](../../releases), open it, drag **Jot** to Applications.

### First launch

The app is not notarized by Apple, so macOS blocks the first launch.

1. On the warning, click **Done**.
2. Open **System Settings > Privacy & Security**, scroll to **Security**, click **Open Anyway**.
3. Click **Open Anyway** again.
4. Enter your administrator password, click **OK**.

This is only needed once. The **Open Anyway** button disappears about an hour after the warning; if it is missing, open the app again. On macOS 15 and later, right-click > Open no longer works.

To skip the warning, build from source (below), or run:

```bash
xattr -dr com.apple.quarantine "/Applications/Jot.app"
```

## Features

- Pen, highlighter, straight lines (click, move, click), arrows (straight or curved), boxes, ellipses and text, drawn straight on the video
- Every drawing is a bar on the timeline: drag it to move it, drag its ends to change how long it stays
- Written notes, shown as captions, that can be edited, moved and stretched
- **Freeze frame**: a note can hold its frame on screen so there is time to read it, then the video carries on. Frozen time is yellow on the timeline
- **Blank pages** (B): add an empty white page anywhere in the video and draw on it, for as long as you like. Delete the page and the drawings stay, on the video
- Animate any drawing (K): move, turn or resize it at two moments and it glides between them
- Track: a drawing follows whatever is under it
- Frame-by-frame drawing with onion skin
- Layers: move them up and down to choose what covers what
- Groups, hide and show, duplicate, copy and paste, snapping, undo
- Pen pressure from graphics tablets
- Export the video with everything on it, the current frame as PNG, or the notes as plain text
- Saves by itself to a small `.jot` file next to the video. The original video is never changed
- Works offline. No account, nothing is uploaded

## Keyboard

| Key | Action |
|---|---|
| Space | play / pause |
| ← → | one frame (one second with Shift) |
| ↑ ↓ | previous / next drawing |
| V | select, move, rotate, scale |
| P H I A R O T E | pen, highlighter, line, arrow, box, ellipse, text, eraser |
| 1 to 9 | colours |
| K | animate on / off |
| N | next stroke starts a new drawing |
| B | add a blank page |
| F / S / L | frame-by-frame mode / onion skin / loop |
| [ ] | selected drawing starts / ends at the playhead |
| Delete | delete selected drawing |
| ⌘O | open a video |
| ⌘S / ⇧⌘S / ⇧⌘O | save / save project as / open project |
| ⌘E / ⇧⌘E | export video / current frame as PNG |
| ⌥⌘C | copy notes as text |
| ⌘D / Option-drag | duplicate in place / drag off a copy |
| ⌘G / ⇧⌘G | group / ungroup |
| ⌘] / ⌘[ | move layer up / down (with ⌥: to top / bottom) |
| ⌘T | track |
| ⌘Z | undo |

## Build from source

Requires macOS 14+ and Xcode or the Command Line Tools.

```bash
git clone https://github.com/sergiulupse/jot.git
cd jot && ./build.sh
```

Options: `debug`, `--no-run`, `--icon`, `--dmg`.

## Known limits

- One video at a time
- Opens what macOS can play: MP4, MOV, M4V. No MKV or WebM
- A `.jot` file remembers where its video was, including the folder path. Keep that in mind before sharing one
- macOS only

## License

MIT. See [LICENSE](LICENSE). Bug reports welcome.
