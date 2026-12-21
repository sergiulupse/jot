//
//  Exporter.swift
//  Burns the annotations into a new video file, or into a single PNG.
//
//  HOW THE VIDEO EXPORT WORKS
//  --------------------------------------------------------------------------
//  AVFoundation can run a Core Image filter on every frame as it re-encodes a
//  video. Our "filter" asks: which drawings and which caption are visible at
//  this frame's time? It draws them with the same Renderer the screen uses,
//  lays that transparent image over the frame, and hands it back. The encoder
//  does the rest, audio included, untouched.
//
//  FREEZE NOTES
//  --------------------------------------------------------------------------
//  A freeze note inserts time: its first frame, repeated at a steady frame
//  rate for the note's whole length, with real silence under it; then the
//  footage carries on from that same frame. That is exactly the timeline
//  Jot shows (footage plus holds), so the `PauseMap` turns each exported
//  moment back into timeline time, and every frame gets the drawings and
//  caption of that timeline moment.
//
//  Annotations usually stay on screen for many frames in a row, so each
//  overlay is drawn once and reused until the visible set changes. A few are
//  kept at once, not all of them: a 4K overlay is about 33 MB.
//

import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Draws and remembers overlay images. Called from AVFoundation's render
/// threads, hence the lock.
final class OverlayCache: @unchecked Sendable {
    private let project: JotProject
    private let burnNotes: Bool
    private let lock = NSLock()
    private var images: [String: CIImage] = [:]

    init(project: JotProject, burnNotes: Bool) {
        self.project = project
        self.burnNotes = burnNotes
    }

    /// The overlay for a moment in the video, or nil if nothing is on screen.
    func overlay(at time: Double, size: CGSize) -> CIImage? {
        guard size.width.isFinite, size.height.isFinite,
              size.width >= 1, size.height >= 1 else { return nil }
        let visible = project.drawings(at: time)
        let note = burnNotes ? project.captionNote(at: time) : nil
        if visible.isEmpty && note == nil { return nil }

        // A layer that is animating looks different on every frame, so its
        // overlay is keyed by the exact frame time too. Still layers share
        // one cached image across all the frames they sit on.
        let animating = visible.contains { $0.isAnimated }
        // Layers inside groups come and go at their own times, so they count.
        func ids(_ d: Drawing) -> [String] {
            [d.id.uuidString] + (d.children ?? []).filter { $0.isVisible(at: time) }.flatMap(ids)
        }
        let key = visible.flatMap(ids).joined(separator: ",")
            + "|" + (note?.id.uuidString ?? "")
            + "|\(Int(size.width))x\(Int(size.height))"
            + (animating ? "|t\(time)" : "")

        lock.lock()
        if let cached = images[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let cgImage = Renderer.makeImage(size: size, draw: { ctx in
            Renderer.draw(drawings: visible, at: time, in: ctx, size: size)
            if let note { Renderer.drawCaption(note.text, in: ctx, size: size) }
        }) else { return nil }
        let image = CIImage(cgImage: cgImage)

        lock.lock()
        if images.count >= 6 { images.removeAll() }
        images[key] = image
        lock.unlock()
        return image
    }
}

/// Where each moment of the export sits on Jot's timeline.
struct PauseMap: @unchecked Sendable {
    struct Piece {
        let start: Double        // in the export
        let end: Double
        let editStart: Double    // the same moments on the timeline
        let editEnd: Double
    }
    var pieces: [Piece] = []

    /// The timeline moment shown at export time `t`. Without holds it is
    /// simply `t`.
    func timeline(at t: Double) -> Double {
        // 2 ms of slack: a held frame can be stamped a hair BEFORE its hold
        // officially starts, and must still count as the hold.
        guard let piece = pieces.last(where: { t >= $0.start - 0.002 }) else { return t }
        let span = piece.end - piece.start
        guard span > 0 else { return piece.editStart }
        // A hold is a whole number of frames, so it can be a hair longer or
        // shorter than the note; stretch to fit, never spill past its end.
        let fraction = min(max(0, (t - piece.start) / span), 1)
        return min(piece.editStart + fraction * (piece.editEnd - piece.editStart),
                   piece.editEnd - Timing.epsilon * 2)
    }
}

enum Exporter {

    /// One frame's length for an export with holds. Normally the shortest
    /// gap between frames; but in uneven footage two frames can sit a
    /// millisecond apart, and that would ask for a 1000 fps file. Then the
    /// video's average rate is used. Never faster than 120 fps.
    static func steadyFrame(_ video: AVAssetTrack) async throws -> CMTime {
        let (shortest, rate) = try await video.load(.minFrameDuration, .nominalFrameRate)
        let average = rate > 0 ? 1 / Double(rate) : 1.0 / 30
        if shortest.isValid, shortest.seconds >= max(1.0 / 121, average * 0.45) { return shortest }
        return CMTime(seconds: max(1.0 / 120, average), preferredTimescale: 600_000)
    }

    /// Builds the export timeline with every freeze note's hold inserted.
    /// Returns nil when there are no holds (the source is used as it is).
    static func pausedTimeline(asset: AVAsset, project: JotProject) async throws -> (AVAsset, PauseMap, AVAudioMix?)? {
        let edit = EditMap(holds: project.freezes)
        guard !edit.pauses.isEmpty,
              let video = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let (transform, range) = try await video.load(.preferredTransform, .timeRange)
        let frame = try await steadyFrame(video)
        let total = range.end

        let comp = AVMutableComposition()
        guard let outVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        outVideo.preferredTransform = transform
        var audioPairs: [(AVAssetTrack, AVMutableCompositionTrack, CMTimeRange)] = []
        for track in audio {
            guard let out = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            audioPairs.append((track, out, try await track.load(.timeRange)))
        }

        let scale: CMTimeScale = 600_000
        var cursor = CMTime.zero      // how far into the source we are
        var at = CMTime.zero          // how far into the export we are
        var offset = 0.0              // hold time on the timeline so far
        var map = PauseMap()

        /// Copies a stretch of the source, picture and sound, as it is.
        func copy(_ span: CMTimeRange) throws {
            guard span.duration.seconds > 0 else { return }
            try outVideo.insertTimeRange(span, of: video, at: at)
            for (track, out, available) in audioPairs {
                let part = span.intersection(available)
                if part.duration.seconds > 0 {
                    try out.insertTimeRange(part, of: track, at: at + (part.start - span.start))
                }
            }
            map.pieces.append(.init(start: at.seconds, end: (at + span.duration).seconds,
                                    editStart: span.start.seconds + offset,
                                    editEnd: span.end.seconds + offset))
            at = at + span.duration
        }

        for hold in edit.pauses {
            // (Sound can run past the last picture; the picture's end counts.)
            let frameTime = min(CMTime(seconds: hold.source, preferredTimescale: scale), total)
            guard frameTime >= cursor, frameTime <= total else { continue }
            // On the very last frame there may be a hair less than one frame
            // of footage left; step back so a whole frame can be copied.
            let still = max(range.start, min(frameTime, total - frame))
            try copy(CMTimeRange(start: cursor, end: frameTime))
            cursor = frameTime
            // The hold: the same frame repeated for every frame of the note's
            // length, so the file keeps a steady frame rate (one frame
            // stretched to seconds plays, but editors and uploaders dislike it).
            let copies = max(1, Int((hold.length / frame.seconds).rounded()))
            let length = CMTimeMultiply(frame, multiplier: Int32(copies))
            for i in 0..<copies {
                try outVideo.insertTimeRange(CMTimeRange(start: still, duration: frame), of: video,
                                             at: at + CMTimeMultiply(frame, multiplier: Int32(i)))
            }
            for (_, out, _) in audioPairs {
                out.insertEmptyTimeRange(CMTimeRange(start: at, duration: length))
            }
            map.pieces.append(.init(start: at.seconds, end: (at + length).seconds,
                                    editStart: hold.start, editEnd: hold.end))
            at = at + length
            offset = hold.offsetBefore + hold.length
        }
        try copy(CMTimeRange(start: cursor, end: total))

        // The sound must be REAL silence during the holds, not a gap: some
        // players and browsers skip gaps and would play the sound
        // straight through, out of step with the picture. Sending the sound
        // through a mix makes the exporter render it, which writes actual
        // silent samples into every gap.
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioPairs.map { _, out, _ in
            let p = AVMutableAudioMixInputParameters(track: out)
            p.setVolume(1, at: .zero)
            return p
        }
        return (comp, map, audioPairs.isEmpty ? nil : mix)
    }

    /// Two paths to one file, seen through links and letter case.
    private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let x = try? a.resourceValues(forKeys: key).fileResourceIdentifier,
           let y = try? b.resourceValues(forKeys: key).fileResourceIdentifier {
            return x.isEqual(y)
        }
        return a.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path
    }

    static func exportVideo(
        asset: AVAsset,
        project: JotProject,
        burnNotes: Bool,
        to url: URL,
        register: @escaping (AVAssetExportSession) -> Void,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        let cache = OverlayCache(project: project, burnNotes: burnNotes)
        // With freeze notes, export a timeline with the holds put in.
        let (output, map, audioMix): (AVAsset, PauseMap, AVAudioMix?) =
            try await pausedTimeline(asset: asset, project: project) ?? (asset, PauseMap(), nil)

        // Runs once per frame. The source frame already has the track's
        // rotation applied, so its size matches what the player shows.
        //
        // The frame's area comes from `renderSize`, NOT from the source
        // image's extent: some files hand over a
        // frame whose extent is infinite, and sizing an overlay from that
        // crashes. renderSize is always the real output size.
        let composition = AVMutableVideoComposition(asset: output) { request in
            let extent = CGRect(origin: .zero, size: request.renderSize)
            let time = map.timeline(at: request.compositionTime.seconds)
            let source = project.blankPage(at: time) != nil
                ? CIImage(color: .white).cropped(to: extent)
                : request.sourceImage.cropped(to: extent)
            if let overlay = cache.overlay(at: time, size: extent.size) {
                let placed = overlay.transformed(
                    by: CGAffineTransform(translationX: extent.minX, y: extent.minY)
                )
                request.finish(with: placed.composited(over: source).cropped(to: extent), context: nil)
            } else {
                request.finish(with: source, context: nil)
            }
        }

        // With holds, time the output by a steady frame rate instead of by
        // the source frames. Otherwise the exporter merges a held frame's
        // repeats back into one frame lasting seconds, which plays but which
        // editing apps and uploaders handle badly.
        if !map.pieces.isEmpty,
           let track = try await asset.loadTracks(withMediaType: .video).first {
            composition.frameDuration = try await steadyFrame(track)
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }

        guard let session = AVAssetExportSession(
            asset: output,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw JotError.exportFailed("this video cannot be re-encoded on this Mac.")
        }

        // Never write over the video being read, whatever name was picked:
        // it would be destroyed before the export finished.
        if let source = (asset as? AVURLAsset)?.url, isSameFile(source, url) {
            throw JotError.exportFailed("that is the original video. Choose another name.")
        }
        // Encode to a temporary file beside the destination and swap it in
        // only when it is complete, so a failed or cancelled export never
        // costs the file that was there before.
        let fm = FileManager.default
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                              appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: work) }
        let partial = work.appendingPathComponent(url.lastPathComponent)
        session.outputURL = partial
        session.outputFileType = url.pathExtension.lowercased() == "mov" ? .mov : .mp4
        session.videoComposition = composition
        session.audioMix = audioMix
        session.shouldOptimizeForNetworkUse = true
        await MainActor.run { register(session) }

        // Report progress ten times a second while the encoder works.
        let poller = Task {
            while !Task.isCancelled {
                let value = Double(session.progress)
                await progress(value)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await session.export()
        poller.cancel()

        switch session.status {
        case .completed:
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: partial)
            } else {
                try fm.moveItem(at: partial, to: url)
            }
            await progress(1)
        case .cancelled:
            throw CancellationError()
        default:
            if let error = session.error as NSError? {
                // The full chain, for diagnosis (Console / terminal).
                NSLog("Jot export failed: %@", String(describing: error))
            }
            throw JotError.exportFailed(session.error?.localizedDescription ?? "unknown reason.")
        }
    }

    /// The current frame at full resolution, annotations included, as PNG.
    static func exportFrame(
        asset: AVAsset,
        time: Double,
        project: JotProject,
        burnNotes: Bool,
        to url: URL
    ) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // `time` is on the timeline; the picture comes from the footage
        // under it (inside a hold, the frozen frame).
        let edit = EditMap(holds: project.freezes)
        var pictureTime = edit.pause(at: time).map { $0.source + 0.001 } ?? edit.source(at: time)
        // A hold at the very end freezes the last frame; stay inside it.
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            let range = try await video.load(.timeRange)
            pictureTime = max(range.start.seconds, min(pictureTime, range.end.seconds - 0.002))
        }
        let (frame, _) = try await generator.image(at: CMTime(seconds: pictureTime, preferredTimescale: 600_000))

        let size = CGSize(width: frame.width, height: frame.height)
        let visible = project.drawings(at: time)
        let note = burnNotes ? project.captionNote(at: time) : nil

        guard let overlay = Renderer.makeImage(size: size, draw: { ctx in
            Renderer.draw(drawings: visible, at: time, in: ctx, size: size)
            if let note { Renderer.drawCaption(note.text, in: ctx, size: size) }
        }) else { throw JotError.cannotRender }

        // Both images are upright, so a plain (unflipped) context stacks them.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: frame.width,
                height: frame.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { throw JotError.cannotRender }
        let rect = CGRect(origin: .zero, size: size)
        if project.blankPage(at: time) != nil {
            ctx.setFillColor(.white)
            ctx.fill(rect)
        } else {
            ctx.draw(frame, in: rect)
        }
        ctx.draw(overlay, in: rect)
        guard let merged = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw JotError.cannotRender }
        CGImageDestinationAddImage(destination, merged, nil)
        guard CGImageDestinationFinalize(destination) else { throw JotError.cannotRender }
    }
}
