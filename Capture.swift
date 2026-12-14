// Capture: ScreenCaptureKit stream (system audio + microphone) feeding the
// track writers, plus a synthetic source for tests without capture permission.

import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

struct CaptureConfig {
    var micID: String? // AVCaptureDevice.uniqueID; nil = no microphone
    var micName: String?
    var appQuery: String? // --app
}

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "record-audio.samples")
    let timeline = Timeline()
    let system: TrackWriter
    let mic: TrackWriter
    let partsDir: URL
    let outputURL: URL
    let config: CaptureConfig

    /// Called on the main actor when capture cannot continue.
    var onFatal: ((String) -> Void)?
    /// Called on the main actor with a one-line notice for the user.
    var onNotice: ((String) -> Void)?

    // Stream state: main actor only.
    private var stream: SCStream?
    private var stopping = false
    private var restarts = 0
    private(set) var micActive = false
    private(set) var apps: [SCRunningApplication] = []
    private var synthetic: SyntheticSource?

    init(partsDir: URL, outputURL: URL, config: CaptureConfig) {
        self.partsDir = partsDir
        self.outputURL = outputURL
        self.config = config
        system = TrackWriter(name: "system", dir: partsDir, outChannels: 2, timeline: timeline)
        mic = TrackWriter(name: "mic", dir: partsDir, outChannels: 1, timeline: timeline)
        super.init()
        system.onNewSegment = { [weak self] in self?.writeMeta() }
        mic.onNewSegment = { [weak self] in self?.writeMeta() }
    }

    // MARK: Metadata (sample queue)

    /// tracks.json: everything --recover needs to rebuild the recording.
    func writeMeta() {
        let meta = PartsMeta(
            version: 2, pid: getpid(), output: outputURL.path,
            created: ISO8601DateFormatter().string(from: Date()),
            tracks: [system, mic].filter { !$0.segments.isEmpty }.map {
                PartsMeta.Track(name: $0.name, segments: $0.segments)
            })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(meta) {
            try? data.write(to: partsDir.appendingPathComponent("tracks.json"), options: .atomic)
        }
    }

    // MARK: SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: system.append(sb)
        case .microphone: mic.append(sb)
        case .screen: break // discarded
        @unknown default: break
        }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.streamStopped(s, error: error) }
    }

    @MainActor private func streamStopped(_ s: SCStream, error: Error) {
        // Expected after a user stop or a planned restart.
        guard !stopping, s === stream else { return }
        stream = nil
        let ns = error as NSError
        onNotice?("capture stopped: \(error.localizedDescription) (\(ns.domain) \(ns.code))")
        Task { @MainActor in await self.restartAfterError() }
    }

    @MainActor private func restartAfterError() async {
        while restarts < 5 && !stopping {
            restarts += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let withMic = config.micID != nil && micDeviceConnected()
            do {
                try await startStream(withMic: withMic)
                onNotice?("capture restarted (\(withMic ? "system audio + microphone" : "system audio only")); the recording continues")
                return
            } catch {
                onNotice?("restart failed: \(error.localizedDescription)")
            }
        }
        if !stopping { onFatal?("capture could not be restarted") }
    }

    // MARK: Control (main actor)

    func micDeviceConnected() -> Bool {
        guard let id = config.micID else { return false }
        return AVCaptureDevice(uniqueID: id)?.isConnected ?? false
    }

    @MainActor func start() async throws {
        if let spec = ProcessInfo.processInfo.environment["RECORD_AUDIO_SYNTHETIC"] {
            let src = try SyntheticSource(spec: spec, recorder: self)
            synthetic = src
            micActive = src.hasMic
            src.start()
            return
        }
        if let q = config.appQuery { apps = try await Self.findApps(q) }
        try await startStream(withMic: config.micID != nil)
    }

    @MainActor private func startStream(withMic: Bool) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "record-audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display found"])
        }
        let filter: SCContentFilter
        if config.appQuery != nil {
            // Audio of the matched apps only. Look them up again after a restart.
            if stream == nil && restarts > 0, let q = config.appQuery { apps = (try? await Self.findApps(q)) ?? apps }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.captureMicrophone = withMic
        if withMic { cfg.microphoneCaptureDeviceID = config.micID }
        // Keep video cost minimal: tiny frames, one frame per minute at most.
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 60, timescale: 1)
        cfg.queueDepth = 3
        cfg.showsCursor = false

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if withMic { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        try await s.startCapture()
        stream = s
        micActive = withMic
    }

    /// Restarts the stream with the microphone (used when the device comes back).
    @MainActor func restartWithMic() async {
        guard !stopping, synthetic == nil, let old = stream, !micActive, micDeviceConnected() else { return }
        stream = nil
        try? await old.stopCapture()
        do {
            try await startStream(withMic: true)
            onNotice?("microphone is back; capture restarted with the microphone")
        } catch {
            onNotice?("could not restart with the microphone: \(error.localizedDescription)")
            await restartAfterError()
        }
    }

    func setPaused(_ p: Bool) {
        queue.async { self.timeline.setPaused(p) }
    }

    @MainActor func stop() async {
        stopping = true
        synthetic?.stop()
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        // Drain the sample queue, then close the tracks on it.
        queue.sync {
            _ = system.finish()
            _ = mic.finish()
            writeMeta()
        }
    }

    // MARK: Apps

    static func findApps(_ query: String) async throws -> [SCRunningApplication] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let q = query.lowercased()
        let all = content.applications.filter { !$0.applicationName.isEmpty }
        var hits = all.filter { $0.applicationName.lowercased() == q || $0.bundleIdentifier.lowercased() == q }
        if hits.isEmpty {
            hits = all.filter { $0.applicationName.lowercased().contains(q) || $0.bundleIdentifier.lowercased().contains(q) }
        }
        if hits.isEmpty {
            let names = Set(all.map { $0.applicationName }).sorted().joined(separator: ", ")
            throw NSError(domain: "record-audio", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "no running app matches \"\(query)\". Running apps: \(names)"])
        }
        return hits
    }
}

// MARK: - Synthetic source (tests)

/// RECORD_AUDIO_SYNTHETIC="<mic-file>:<system-file>" feeds two audio files (either
/// may be empty) through the normal track path in real time, then silence.
/// This tests levels, pause, crash recovery, mixing and transcription without
/// capture permission.
final class SyntheticSource {
    private struct Feed {
        let writer: TrackWriter
        let buffer: AVAudioPCMBuffer
        var delivered = 0
    }

    private var feeds: [Feed] = []
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var startHost = 0.0
    let hasMic: Bool

    init(spec: String, recorder: Recorder) throws {
        queue = recorder.queue
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { throw NSError(domain: "record-audio", code: 3, userInfo: [NSLocalizedDescriptionKey: "RECORD_AUDIO_SYNTHETIC must be <mic-file>:<system-file>"]) }
        for (path, writer) in zip(parts, [recorder.mic, recorder.system]) where !path.isEmpty {
            let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { continue }
            try f.read(into: buf)
            feeds.append(Feed(writer: writer, buffer: buf))
        }
        hasMic = !parts[0].isEmpty
    }

    func start() {
        startHost = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func tick() {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        for i in feeds.indices {
            let src = feeds[i].buffer
            let fmt = src.format
            let rate = fmt.sampleRate
            let due = Int((now - startHost) * rate) - feeds[i].delivered
            guard due > 0, let chunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(due)),
                  let dst = chunk.floatChannelData, let from = src.floatChannelData else { continue }
            chunk.frameLength = AVAudioFrameCount(due)
            let off = feeds[i].delivered
            let avail = max(0, min(due, Int(src.frameLength) - off))
            for c in 0..<Int(fmt.channelCount) {
                dst[c].update(repeating: 0, count: due)
                if avail > 0 { dst[c].update(from: from[c] + off, count: avail) }
            }
            let pts = startHost + Double(off) / rate
            feeds[i].writer.appendPCM(UnsafeMutableAudioBufferListPointer(chunk.mutableAudioBufferList),
                                      asbd: fmt.streamDescription.pointee, frames: due, pts: pts)
            feeds[i].delivered += due
        }
    }
}
