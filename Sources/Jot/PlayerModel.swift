//
//  PlayerModel.swift
//  Playback, seeking and frame stepping, wrapped around AVPlayer.
//
//  FRAME ACCURACY
//  --------------------------------------------------------------------------
//  Review tools live or die on "which frame am I looking at". AVPlayer thinks
//  in continuous time, so this class converts everything to frame numbers.
//
//  The trick: whenever we park on a frame, we seek to the MIDDLE of it, not
//  its first instant. Seeking to the exact edge between two frames can show
//  either one depending on rounding. The middle is unambiguous. Every seek uses
//  zero tolerance, so AVPlayer decodes the real frame instead of a nearby
//  keyframe.
//
//  Time is published separately from the editor so only the views that care
//  about the playhead (canvas, timeline, timecode) redraw 60 times a second.
//
//  THE REAL FRAME GRID
//  --------------------------------------------------------------------------
//  It is tempting to assume frame N starts at N ÷ fps. Real files lie. One
//  test video's first frame starts 0.021s in, and it holds 4118 frames over
//  137.7s, not the 4132 a perfect 30 fps would give. Trusting the even grid
//  made frame 0 and frame 1 show the same picture, and could burn a drawing
//  in one frame later than where it was drawn.
//
//  So on load we read the actual start time of every frame from the file's
//  sample table (`frameTimes`). That reads only the index, not the pictures,
//  so it takes milliseconds even for long files. Every frame calculation in
//  the app goes through `frameIndex`, `frameStart` and `snap` below, so they
//  all agree with what the decoder will really show and the exporter will
//  really render.
//
//  FREEZE NOTES AND THE TWO CLOCKS
//  --------------------------------------------------------------------------
//  A freeze note INSERTS time: its first frame is shown, still and silent,
//  for the note's whole length, then the video plays on from that frame.
//  So there are two clocks. The footage clock is the video file's own
//  (what AVPlayer speaks). The timeline clock is what you see and edit: the
//  footage plus every inserted hold, exactly as long as the export. `time`,
//  `duration`, the frame grid and every drawing and note live on the
//  timeline clock; `EditMap` (in Model.swift) converts between the two.
//
//  While a hold plays, AVPlayer sits paused on the held frame (so the sound
//  is silent) and a small timer walks the playhead across the hold. At its
//  end AVPlayer simply carries on.
//

import AVFoundation
import Combine
import Foundation

final class PlayerModel: ObservableObject {
    let player = AVPlayer()

    /// The playhead, on the TIMELINE clock (footage plus inserted holds).
    @Published private(set) var time: Double = 0 {
        didSet { updateFrozenNote() }
    }
    /// The timeline's length: the video plus every freeze hold.
    @Published private(set) var duration: Double = 0
    @Published private(set) var fps: Double = 30
    /// Display size, with the track's rotation applied (phone footage).
    @Published private(set) var videoSize = CGSize(width: 1920, height: 1080)
    @Published private(set) var isPlaying = false
    @Published var rate: Float = 1 {
        didSet { if isPlaying && holdTimer == nil { player.rate = rate } }
    }
    @Published var loops = false
    @Published var isMuted = false {
        didSet { player.isMuted = isMuted }
    }

    private(set) var asset: AVURLAsset?

    // MARK: Freeze notes

    /// The freeze notes, given by the editor (timeline clock).
    var freezes: [FreezeHold] = [] {
        didSet {
            guard freezes != oldValue else { return }
            rebuildTimeline()
        }
    }
    /// Where the timeline and the footage differ (see the header).
    private(set) var map = EditMap()
    /// The freeze note whose hold the playhead is in right now, if any.
    @Published private(set) var frozenNote: UUID?
    /// Walks the playhead across a hold while playing.
    private var holdTimer: Timer?
    /// How many holds playback has passed: footage time plus the holds
    /// before it gives timeline time.
    private var holdsPassed = 0

    /// Footage frame start times (the file's own clock), and its length.
    private var sourceFrameTimes: [Double] = []
    private var sourceDuration: Double = 0
    /// When each TIMELINE frame begins, ascending: the footage frames, with
    /// a steady run of held frames inserted at every freeze.
    private(set) var frameTimes: [Double] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    init() {
        player.actionAtItemEnd = .pause
        // While playing footage, AVPlayer tells us its time 60 times a
        // second; we turn it into timeline time. While paused (or inside a
        // hold) we set `time` ourselves, so we ignore it then.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 60),
            queue: .main
        ) { [weak self] cmTime in
            guard let self, self.isPlaying, self.holdTimer == nil else { return }
            let footage = cmTime.seconds
            // Reached the frame of the next freeze? Hold it.
            if self.holdsPassed < self.map.pauses.count,
               footage >= self.map.pauses[self.holdsPassed].source - 1e-6 {
                let next = self.map.pauses[self.holdsPassed]
                self.beginHold(index: self.holdsPassed, from: next.start)
                return
            }
            // Never step back into the hold just left (the held frame's
            // middle can sit a hair before the freeze moment).
            let floor = self.holdsPassed > 0 ? self.map.pauses[self.holdsPassed - 1].end : 0
            self.time = max(floor, footage + self.map.offset(afterHolds: self.holdsPassed))
        }
    }

    // MARK: Loading

    /// Reads the video's size, frame rate and length, then hands it to AVPlayer.
    @MainActor
    func load(url: URL) async throws {
        pause()
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw JotError.noVideoTrack
        }
        let (natural, transform, nominal) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate
        )
        let length = try await asset.load(.duration)

        // A phone video shot upright is stored sideways with a rotation flag.
        // Applying the transform gives the size as it is actually displayed.
        let oriented = natural.applying(transform)
        videoSize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
        fps = nominal > 0 ? Double(nominal) : 30
        sourceDuration = length.seconds.isFinite ? length.seconds : 0
        self.asset = asset

        // The real frame grid (see the header). If the file cannot give us
        // its sample table, fall back to the even grid.
        let canCursor = (try? await track.load(.canProvideSampleCursors)) ?? false
        var times = canCursor ? Self.readFrameTimes(track) : []
        // The sample table speaks in the file's internal "media" time. An
        // edit list then shifts that onto the playback timeline (encoders do
        // this to hide B-frame delay). Apply the same shift the player does.
        // It can also hide frames: a clip trimmed without re-encoding still
        // carries the footage before its start, which must not be counted.
        if !times.isEmpty, let segments = try? await track.load(.segments) {
            let shown = segments.filter { !$0.isEmpty }.flatMap { Self.shownFrames(times, in: $0.timeMapping) }
            if !shown.isEmpty { times = shown.sorted() }
        }
        if times.count < 2 {
            let count = max(1, Int((sourceDuration * fps).rounded(.down)))
            times = (0..<count).map { Double($0) / fps }
        }
        sourceFrameTimes = times
        rebuildTimeline(reseek: false)

        let item = AVPlayerItem(asset: asset)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.didReachEnd()
        }
        player.replaceCurrentItem(with: item)
        player.isMuted = isMuted
        seek(toFrame: 0)
    }

    /// Rebuilds the timeline clock from the freeze notes: the map, the
    /// frame grid and the length. Keeps the playhead where it is.
    private func rebuildTimeline(reseek: Bool = true) {
        map = EditMap(holds: freezes)
        duration = sourceDuration + map.total
        frameTimes = Self.timelineFrames(source: sourceFrameTimes, map: map, step: sourceFrameDuration, end: sourceDuration)
        updateFrozenNote()
        guard reseek, player.currentItem != nil else { return }
        let wasPlaying = isPlaying
        if wasPlaying { stopHoldTimer(); player.pause() }
        seek(to: min(time, duration))
        if wasPlaying { startPlayback() }
    }

    /// The timeline's frames: footage frames moved later by the holds before
    /// them, and inside each hold one held frame per footage frame length
    /// (the same steady rate the export writes).
    private static func timelineFrames(source: [Double], map: EditMap, step: Double, end: Double) -> [Double] {
        guard !map.pauses.isEmpty else { return source }
        var out: [Double] = []
        out.reserveCapacity(source.count + Int(map.total / max(step, 0.001)) + map.pauses.count)
        var i = 0
        var offset = 0.0
        for hold in map.pauses {
            // Footage frames that begin before the frozen moment.
            while i < source.count, source[i] < hold.source - Timing.epsilon {
                out.append(source[i] + offset)
                i += 1
            }
            // The hold itself.
            let copies = max(1, Int((hold.length / step).rounded()))
            for k in 0..<copies {
                let t = hold.start + hold.length * Double(k) / Double(copies)
                if out.last.map({ t > $0 + Timing.epsilon }) ?? true { out.append(t) }
            }
            offset = hold.offsetBefore + hold.length
            // The footage resumes on the frozen frame itself (unless this hold
            // comes after the last frame: then there is nothing to resume).
            if hold.source < end - Timing.epsilon, out.last.map({ hold.end > $0 + Timing.epsilon }) ?? true { out.append(hold.end) }
            while i < source.count, source[i] <= hold.source + Timing.epsilon { i += 1 }
        }
        while i < source.count {
            out.append(source[i] + offset)
            i += 1
        }
        return out
    }

    private func updateFrozenNote() {
        let note = map.pause(at: time)?.note
        if frozenNote != note { frozenNote = note }
    }

    // MARK: Frames

    /// Average length of one FOOTAGE frame.
    private var sourceFrameDuration: Double {
        guard sourceFrameTimes.count > 1, let first = sourceFrameTimes.first, let last = sourceFrameTimes.last else {
            return 1 / fps
        }
        return (last - first) / Double(sourceFrameTimes.count - 1)
    }

    /// Average length of one frame. Used only where "about one frame" is
    /// enough, like the shortest a drawing may be trimmed to.
    var frameDuration: Double { sourceFrameDuration }

    /// Which frame a time falls inside: the last frame starting at or
    /// before it. A binary search, so it stays instant on long films.
    func frameIndex(at seconds: Double) -> Int {
        Self.index(in: frameTimes, at: seconds, fps: fps)
    }

    private static func index(in times: [Double], at seconds: Double, fps: Double) -> Int {
        guard !times.isEmpty else { return max(0, Int((seconds * fps + 1e-6).rounded(.down))) }
        var low = 0
        var high = times.count - 1
        if seconds + 1e-6 < times[0] { return 0 }
        while low < high {
            let mid = (low + high + 1) / 2
            if times[mid] <= seconds + 1e-6 { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The instant a frame begins. One past the last frame means "the end
    /// of the video", which is where a drawing on the last frame ends.
    func frameStart(_ index: Int) -> Double {
        guard !frameTimes.isEmpty else { return Double(index) / fps }
        if index <= 0 { return frameTimes[0] }
        if index < frameTimes.count { return frameTimes[index] }
        let last = frameTimes[frameTimes.count - 1]
        let beyond = Double(index - frameTimes.count + 1)
        return max(last + beyond * frameDuration, index == frameTimes.count ? duration : 0)
    }

    /// Rounds a time to the nearest frame edge. Used when dragging bars.
    func snap(_ seconds: Double) -> Double {
        let index = frameIndex(at: seconds)
        let here = frameStart(index)
        let next = frameStart(index + 1)
        return (seconds - here) < (next - seconds) ? here : next
    }

    var currentFrame: Int { frameIndex(at: time) }

    var lastFrame: Int {
        max(0, frameTimes.count - 1)
    }

    /// The frames one stretch of an edit list really shows, on the playback
    /// timeline. The frame already running when the stretch starts counts
    /// from that start.
    private static func shownFrames(_ media: [Double], in mapping: CMTimeMapping) -> [Double] {
        let from = mapping.source.start.seconds, to = mapping.source.end.seconds
        let shift = mapping.target.start.seconds - from
        guard shift.isFinite, to.isFinite else { return media }
        var out = media.filter { $0 > from + Timing.epsilon && $0 < to - Timing.epsilon }.map { $0 + shift }
        if media.contains(where: { $0 <= from + Timing.epsilon }) { out.insert(from + shift, at: 0) }
        return out
    }

    /// Reads every frame's presentation time from the track's sample table.
    /// Walks the index only; no picture is decoded.
    private static func readFrameTimes(_ track: AVAssetTrack) -> [Double] {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { return [] }
        // Rewind to the very first frame in display order.
        while cursor.stepInPresentationOrder(byCount: -1) == -1 {}
        var times: [Double] = []
        repeat {
            let seconds = cursor.presentationTimeStamp.seconds
            if seconds.isFinite { times.append(seconds) }
        } while cursor.stepInPresentationOrder(byCount: 1) == 1 && times.count < 5_000_000
        return times.sorted()
    }

    // MARK: Transport

    func seek(toFrame index: Int) {
        let clamped = min(max(0, index), lastFrame)
        let target = (frameStart(clamped) + frameStart(clamped + 1)) / 2
        let wasHolding = holdTimer != nil
        stopHoldTimer()
        time = target
        showFootage(at: target)
        // Scrubbing while playing: carry on playing from the new place.
        if isPlaying {
            if wasHolding || map.pause(at: target) != nil { player.pause() }
            startPlayback()
        }
    }

    func seek(to seconds: Double) {
        seek(toFrame: frameIndex(at: seconds))
    }

    /// Points AVPlayer at the footage frame that belongs at a timeline time.
    private func showFootage(at timeline: Double) {
        var footage = map.source(at: timeline)
        if map.pause(at: timeline) != nil {
            // Inside a hold: the MIDDLE of the frozen frame, never its edge.
            let i = Self.index(in: sourceFrameTimes, at: footage + Timing.epsilon, fps: fps)
            let next = i + 1 < sourceFrameTimes.count ? sourceFrameTimes[i + 1] : sourceDuration
            footage = (sourceFrameTimes.isEmpty ? footage : (sourceFrameTimes[i] + next) / 2)
        }
        player.seek(
            to: CMTime(seconds: footage, preferredTimescale: 600_000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    /// Moves by a number of frames. Pauses first, since stepping while
    /// playing makes no sense.
    func step(_ frames: Int) {
        if isPlaying { pause() }
        seek(toFrame: currentFrame + frames)
    }

    func play() {
        guard player.currentItem != nil else { return }
        if currentFrame >= lastFrame { seek(toFrame: 0) }
        isPlaying = true
        startPlayback()
    }

    /// Starts moving from `time`: a hold if the playhead is inside one,
    /// otherwise the footage.
    private func startPlayback() {
        if let i = map.pauses.firstIndex(where: { time >= $0.start - Timing.epsilon && time < $0.end - Timing.epsilon }) {
            beginHold(index: i, from: time)
            return
        }
        holdsPassed = map.pauses.filter { $0.end <= time + Timing.epsilon }.count
        player.rate = rate
    }

    /// Shows a freeze note's frame, still and silent, and walks the
    /// playhead across its hold; then the footage plays on.
    private func beginHold(index: Int, from start: Double) {
        let hold = map.pauses[index]
        player.pause()
        holdsPassed = index
        time = start
        showFootage(at: start)
        let began = Date()
        let speed = Double(max(0.1, rate))
        stopHoldTimer()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = start + Date().timeIntervalSince(began) * speed
            if now >= hold.end - 1e-6 {
                self.stopHoldTimer()
                self.holdsPassed = index + 1
                if hold.source >= self.sourceDuration - Timing.epsilon {
                    self.didReachEnd()             // it came after the last frame
                } else {
                    self.time = hold.end
                    self.player.rate = self.rate   // on from the frozen frame
                }
            } else {
                self.time = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    private func stopHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = nil
    }

    /// Pauses and parks cleanly on the frame we stopped in.
    func pause() {
        stopHoldTimer()
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        seek(toFrame: frameIndex(at: time))
    }

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    private func didReachEnd() {
        // The footage is over, but a page added after it still has to play.
        if isPlaying, holdsPassed < map.pauses.count {
            beginHold(index: holdsPassed, from: map.pauses[holdsPassed].start)
            return
        }
        if loops {
            seek(toFrame: 0)   // still playing, so it carries on from there
        } else {
            isPlaying = false
            seek(toFrame: lastFrame)
        }
    }
}
