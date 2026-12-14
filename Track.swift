// Crash-tolerant track writer.
//
// Each source is written as headerless 16-bit little-endian PCM (.raw) in
// segments. Raw PCM has no header or index to finalize, so every byte that
// reached the file is usable after a crash or kill -9. The segment layout
// (file, rate, channels, start offset on the shared timeline) is kept in
// tracks.json next to the segments; ffmpeg reads the segments with -f s16le.
//
// A new segment starts when the source sample rate changes (device switch),
// or after a gap that is too long to fill with silence.

import AVFoundation
import CoreMedia
import Foundation

/// The shared recording timeline. Only used on the sample queue.
/// Position = PTS - first PTS of any source - time spent paused.
final class Timeline {
    private(set) var t0: Double?
    private(set) var pausedSeconds = 0.0
    private(set) var paused = false
    private var pauseBegan: Double?
    private var resumePending = false
    private var latestEnd = 0.0

    /// Timeline position (seconds) of a buffer that starts at `pts` and ends at `end`.
    func position(pts: Double, end: Double) -> Double {
        if t0 == nil { t0 = pts }
        if resumePending {
            resumePending = false
            if let began = pauseBegan { pausedSeconds += max(0, pts - began) }
            pauseBegan = nil
        }
        latestEnd = max(latestEnd, end)
        return pts - t0! - pausedSeconds
    }

    func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if p {
            pauseBegan = t0 == nil ? nil : latestEnd
        } else {
            resumePending = pauseBegan != nil
        }
    }
}

struct Segment: Codable {
    var file: String
    var rate: Int
    var channels: Int
    var startMs: Int
}

final class TrackWriter {
    let name: String
    let dir: URL
    let outChannels: Int
    let timeline: Timeline
    /// Called on the sample queue after a segment was added.
    var onNewSegment: (() -> Void)?

    private(set) var segments: [Segment] = []
    private(set) var framesTotal = 0
    private(set) var error: String?

    private var handle: FileHandle?
    private var segStart = 0.0 // timeline seconds
    private var segFrames = 0
    private var segRate = 0
    private var lastSync = Date()

    // Level meter state, read from the main thread.
    private let lock = NSLock()
    private var levelPeak: Float = -.infinity
    private var levelSeen = false

    static let maxPadSeconds = 60.0 // gaps up to this are filled with silence
    static let gapTolerance = 0.25

    init(name: String, dir: URL, outChannels: Int, timeline: Timeline) {
        self.name = name
        self.dir = dir
        self.outChannels = outChannels
        self.timeline = timeline
    }

    // MARK: Input

    func append(_ sb: CMSampleBuffer) {
        guard sb.isValid, sb.numSamples > 0,
              let fmt = sb.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        let pts = CMTimeGetSeconds(sb.presentationTimeStamp)
        guard pts.isFinite else { return }
        if debugEnabled && segments.isEmpty && handle == nil {
            debugLog("\(name): rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) fmt=\(asbd.mFormatID) flags=\(asbd.mFormatFlags) bits=\(asbd.mBitsPerChannel)")
        }
        do {
            try sb.withAudioBufferList { abl, _ in
                appendPCM(abl, asbd: asbd, frames: sb.numSamples, pts: pts)
            }
        } catch {
            if debugEnabled { debugLog("\(name): no buffer list: \(error)") }
        }
    }

    /// Appends one buffer of PCM audio (float32/int16/int32, interleaved or not).
    func appendPCM(_ abl: UnsafeMutableAudioBufferListPointer, asbd: AudioStreamBasicDescription, frames: Int, pts: Double) {
        let rate = Int(asbd.mSampleRate.rounded())
        guard rate > 0, frames > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return }
        guard let (data, rms) = convert(abl, asbd: asbd, frames: frames) else { return }
        noteLevel(rms)
        if timeline.paused || error != nil { return }

        let duration = Double(frames) / Double(rate)
        let pos = timeline.position(pts: pts, end: pts + duration)
        if handle != nil && rate == segRate {
            let gap = pos - (segStart + Double(segFrames) / Double(segRate))
            if gap > Self.gapTolerance && gap <= Self.maxPadSeconds {
                writeSilence(frames: Int(gap * Double(segRate)))
            } else if gap > Self.maxPadSeconds || gap < -0.5 {
                closeSegment()
            }
        } else {
            closeSegment()
        }
        if handle == nil { openSegment(at: pos, rate: rate) }
        write(data, frames: frames)
    }

    // MARK: Segments

    private func openSegment(at pos: Double, rate: Int) {
        let file = String(format: "%@-%03d.raw", name, segments.count + 1)
        let url = dir.appendingPathComponent(file)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let h = try? FileHandle(forWritingTo: url) else {
            error = "cannot create \(url.path)"
            return
        }
        handle = h
        segStart = max(0, pos)
        segFrames = 0
        segRate = rate
        segments.append(Segment(file: file, rate: rate, channels: outChannels, startMs: Int((segStart * 1000).rounded())))
        onNewSegment?()
    }

    private func write(_ data: Data, frames: Int) {
        guard let h = handle else { return }
        do {
            try h.write(contentsOf: data)
            segFrames += frames
            framesTotal += frames
            if Date().timeIntervalSince(lastSync) > 10 { // limit loss on power failure
                try? h.synchronize()
                lastSync = Date()
            }
        } catch {
            self.error = "write failed: \(error.localizedDescription)"
            closeSegment()
        }
    }

    private func writeSilence(frames: Int) {
        var left = frames
        while left > 0 && error == nil {
            let n = min(left, segRate) // one second at a time
            write(Data(count: n * outChannels * 2), frames: n)
            left -= n
        }
    }

    func closeSegment() {
        if let h = handle {
            try? h.synchronize()
            try? h.close()
        }
        handle = nil
    }

    /// Closes the open segment. Returns true if any audio was written.
    func finish() -> Bool {
        closeSegment()
        return framesTotal > 0
    }

    // MARK: Levels

    private func noteLevel(_ rms: Float) {
        let db = rms > 0 ? 20 * log10(rms) : -.infinity
        lock.lock()
        levelPeak = max(levelPeak, db)
        levelSeen = true
        lock.unlock()
    }

    /// Highest buffer RMS (dBFS) since the last call; nil when no audio arrived.
    func takeLevel() -> Float? {
        lock.lock()
        defer { lock.unlock() }
        let r: Float? = levelSeen ? levelPeak : nil
        levelPeak = -.infinity
        levelSeen = false
        return r
    }

    // MARK: Conversion

    /// Converts to interleaved Int16 with `outChannels` channels (mono = average
    /// of all source channels). Returns the data and the RMS of the output (0...1).
    private func convert(_ abl: UnsafeMutableAudioBufferListPointer, asbd: AudioStreamBasicDescription, frames: Int) -> (Data, Float)? {
        let srcCh = max(Int(asbd.mChannelsPerFrame), 1)
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bytes = Int(asbd.mBitsPerChannel) / 8
        guard abl.count > 0, [2, 4, 8].contains(bytes), !(isFloat && bytes == 2) else { return nil }
        let stride = nonInterleaved ? 1 : srcCh
        var n = frames
        for b in abl {
            guard b.mData != nil else { return nil }
            n = min(n, Int(b.mDataByteSize) / (bytes * stride))
        }
        guard n > 0 else { return nil }

        @inline(__always) func sample(_ c: Int, _ f: Int) -> Float {
            let ch = min(c, srcCh - 1)
            let buf = nonInterleaved ? abl[min(ch, abl.count - 1)] : abl[0]
            let idx = nonInterleaved ? f : f * srcCh + ch
            let p = UnsafeRawPointer(buf.mData!)
            switch (isFloat, bytes) {
            case (true, 4): return p.load(fromByteOffset: idx * 4, as: Float.self)
            case (true, 8): return Float(p.load(fromByteOffset: idx * 8, as: Double.self))
            case (false, 2): return Float(p.load(fromByteOffset: idx * 2, as: Int16.self)) / 32768
            default: return Float(p.load(fromByteOffset: idx * 4, as: Int32.self)) / 2147483648
            }
        }

        var out = Data(count: n * outChannels * 2)
        var sumSq: Float = 0
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for f in 0..<n {
                for oc in 0..<outChannels {
                    var v: Float
                    if outChannels == 1 {
                        v = 0
                        for c in 0..<srcCh { v += sample(c, f) }
                        v /= Float(srcCh)
                    } else {
                        v = sample(oc, f)
                    }
                    v = max(-1, min(1, v))
                    sumSq += v * v
                    dst[f * outChannels + oc] = Int16((v * 32767).rounded()).littleEndian
                }
            }
        }
        return (out, (sumSq / Float(n * outChannels)).squareRoot())
    }
}
