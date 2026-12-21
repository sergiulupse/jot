//
//  Tracker.swift
//  Makes a drawing follow something moving in the shot.
//
//  HOW IT WORKS
//  --------------------------------------------------------------------------
//  Select a drawing and press Track (or ⌘T). Jot takes the area the drawing
//  covers on the current frame, and asks Apple's Vision framework to follow
//  whatever is inside that area, frame by frame, to the end of the drawing.
//  For every frame Vision answers "it moved this far", and Jot turns that
//  into a motion key. The drawing now rides along with the object.
//
//  TIP: draw a circle or box around the thing you want to follow. Arrows and
//  text in the same drawing ride along too. Vision follows what is INSIDE
//  the box, so a tight box around something with texture tracks best.
//
//  Tracking follows position only; rotation and scale stay as you keyed
//  them at the start. If Vision loses the object (it leaves the frame, is
//  hidden, or blurs too much), tracking stops there and keeps the keys so far.
//
//  Everything runs on Apple's own frameworks, no model download, on the Mac.
//

import AVFoundation
import CoreMedia
import ImageIO
import Vision

enum Tracker {

    struct Sample {
        let time: Double
        /// How far the object has moved since the first frame, in pixels of
        /// the displayed (upright) video.
        let shift: CGPoint
    }

    /// Follows `region` (pixels, top-left origin, upright video of
    /// `videoSize`) from `start` to `end`. Calls `progress` with 0...1.
    static func track(
        asset: AVAsset,
        region: CGRect,
        videoSize: CGSize,
        from start: Double,
        to end: Double,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> [Sample] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw JotError.noVideoTrack
        }
        let transform = try await track.load(.preferredTransform)
        let orientation = orientationFor(transform)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        // Ask from a hair AFTER the first frame begins. The reader hands over
        // whichever frame is on screen at that instant, so a hair before
        // would give the previous frame, and the whole track would lag by one.
        // The same hair off the end keeps the frame after the drawing out.
        let hair = 0.0005
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: max(0, start + hair), preferredTimescale: 600_000),
            end: CMTime(seconds: max(start + 2 * hair, end - hair), preferredTimescale: 600_000)
        )
        guard reader.startReading() else {
            throw JotError.exportFailed(reader.error?.localizedDescription ?? "could not read the video.")
        }
        defer { reader.cancelReading() }

        // Vision measures from the BOTTOM-left, as fractions of the picture.
        // Keep the box a sensible size: too small and there is nothing to
        // recognise, the whole frame and there is nothing to follow.
        let clamped = region
            .insetBy(dx: min(0, (region.width - 24) / 2), dy: min(0, (region.height - 24) / 2))
            .intersection(CGRect(origin: .zero, size: videoSize))
        guard !clamped.isNull, clamped.width > 4, clamped.height > 4 else { return [] }
        let initial = CGRect(
            x: clamped.minX / videoSize.width,
            y: 1 - clamped.maxY / videoSize.height,
            width: clamped.width / videoSize.width,
            height: clamped.height / videoSize.height
        )

        var observation = VNDetectedObjectObservation(boundingBox: initial)
        let handler = VNSequenceRequestHandler()
        var samples: [Sample] = []
        let origin = CGPoint(x: initial.midX, y: initial.midY)
        let span = max(0.001, end - start)

        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { continue }
            // The first frame is stamped with the hair above; it really is `start`.
            let time = samples.isEmpty ? start : CMSampleBufferGetPresentationTimeStamp(buffer).seconds

            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = .accurate
            try handler.perform([request], on: pixels, orientation: orientation)
            guard let result = request.results?.first as? VNDetectedObjectObservation,
                  result.confidence > 0.3 else { break }   // lost it: stop here
            observation = result

            let centre = CGPoint(x: result.boundingBox.midX, y: result.boundingBox.midY)
            samples.append(Sample(
                time: time,
                shift: CGPoint(x: (centre.x - origin.x) * videoSize.width,
                               y: -(centre.y - origin.y) * videoSize.height)   // flip back to y-down
            ))
            await progress(min(1, (time - start) / span))
        }
        return samples
    }

    /// Tells Vision which way up the stored pixels are, so a sideways-stored
    /// phone video is tracked upright, in the same space Jot draws in.
    private static func orientationFor(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a, t.b, t.c, t.d) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        default: return .up
        }
    }
}
