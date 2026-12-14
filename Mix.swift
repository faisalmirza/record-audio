// Mixing: turns a .parts folder (raw PCM segments + tracks.json) into the
// final .m4a with ffmpeg. Used after a normal stop and by --recover.

import Foundation

struct PartsMeta: Codable {
    struct Track: Codable {
        var name: String
        var segments: [Segment]
    }
    var version: Int
    var pid: Int32
    var output: String
    var created: String
    var tracks: [Track]
}

/// One ffmpeg input of a track, placed on the timeline.
struct TrackInput {
    var path: String
    var inputArgs: [String] // format options before -i
    var startMs: Int
    var seconds: Double?
}

struct TrackSource {
    var name: String // "mic" or "system"
    var channels: Int
    var inputs: [TrackInput]
    var seconds: Double? { inputs.compactMap { i in i.seconds.map { Double(i.startMs) / 1000 + $0 } }.max() }
    var label: String { name == "mic" ? "Me" : "Them" }
}

struct Parts {
    var dir: URL
    var meta: PartsMeta?
    var tracks: [TrackSource]

    /// Loads a .parts folder. Supports the old format (system.caf / mic.caf from
    /// AVAssetWriter, no offsets) as a best effort.
    static func load(_ dir: URL) throws -> Parts {
        let fm = FileManager.default
        let metaURL = dir.appendingPathComponent("tracks.json")
        if let data = try? Data(contentsOf: metaURL) {
            let meta = try JSONDecoder().decode(PartsMeta.self, from: data)
            var tracks: [TrackSource] = []
            for t in meta.tracks {
                var inputs: [TrackInput] = []
                for s in t.segments {
                    let p = dir.appendingPathComponent(s.file).path
                    let size = (try? fm.attributesOfItem(atPath: p)[.size] as? Int) ?? 0
                    let frames = size / (2 * max(s.channels, 1))
                    guard frames > 0 else { continue }
                    inputs.append(TrackInput(path: p, inputArgs: ["-f", "s16le", "-ar", "\(s.rate)", "-ac", "\(s.channels)"],
                                             startMs: s.startMs, seconds: Double(frames) / Double(s.rate)))
                }
                if !inputs.isEmpty {
                    tracks.append(TrackSource(name: t.name, channels: t.segments.first?.channels ?? 1, inputs: inputs))
                }
            }
            return Parts(dir: dir, meta: meta, tracks: tracks)
        }
        var tracks: [TrackSource] = []
        for (name, ch) in [("system", 2), ("mic", 1)] {
            let p = dir.appendingPathComponent("\(name).caf").path
            if ((try? fm.attributesOfItem(atPath: p)[.size] as? Int) ?? 0) > 4096 {
                tracks.append(TrackSource(name: name, channels: ch, inputs: [TrackInput(path: p, inputArgs: [], startMs: 0, seconds: nil)]))
            }
        }
        return Parts(dir: dir, meta: nil, tracks: tracks)
    }
}

// MARK: - ffmpeg

@discardableResult
func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice // ffmpeg must not read the terminal (it stops in the background)
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

let ffmpegPath: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
let ffmpegBase = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]

struct MixOptions {
    var splitStereo = false
    var normalize = true
}

/// Speech-friendly level normalization per track before the mix: gentle,
/// at most +18 dB, and digital silence stays silent.
let normalizeFilter = "dynaudnorm=f=500:g=31:p=0.7:m=8"

/// Adds the inputs and filter graph lines that build one aligned track as [label].
/// Returns the next free input index.
func addTrack(_ t: TrackSource, label: String, firstInput: Int, normalize: Bool,
              args: inout [String], graph: inout [String]) -> Int {
    var idx = firstInput
    var parts: [String] = []
    let layout = t.channels == 1 ? "mono" : "stereo"
    for (j, i) in t.inputs.enumerated() {
        args += i.inputArgs + ["-i", i.path]
        let l = t.inputs.count == 1 ? "\(label)r" : "\(label)s\(j)"
        graph.append("[\(idx):a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=\(layout),adelay=\(i.startMs):all=1[\(l)]")
        parts.append("[\(l)]")
        idx += 1
    }
    var chain = parts.count == 1 ? parts[0] : parts.joined() + "amix=inputs=\(parts.count):duration=longest:normalize=0"
    if parts.count > 1 { chain += normalize ? ",\(normalizeFilter)" : ",anull" } else { chain += normalize ? normalizeFilter : "anull" }
    graph.append("\(chain)[\(label)]")
    return idx
}

/// Mixes all tracks into one AAC .m4a.
func mix(_ parts: Parts, to output: URL, options: MixOptions) -> String? {
    guard let ffmpeg = ffmpegPath else { return "ffmpeg not found" }
    guard !parts.tracks.isEmpty else { return "no audio in \(parts.dir.path)" }
    var args = ffmpegBase
    var graph: [String] = []
    var next = 0
    var outs: [String] = []
    for (k, t) in parts.tracks.enumerated() {
        next = addTrack(t, label: "t\(k)", firstInput: next, normalize: options.normalize, args: &args, graph: &graph)
        let pan: String
        switch (t.name, options.splitStereo) {
        case ("mic", false): pan = "pan=stereo|c0=c0|c1=c0"
        case ("mic", true): pan = "pan=stereo|c0=c0|c1=0*c0"
        case (_, false): pan = "anull"
        default: pan = "pan=stereo|c0=0*c0|c1=0.5*c0+0.5*c1"
        }
        graph.append("[t\(k)]\(pan)[p\(k)]")
        outs.append("[p\(k)]")
    }
    let combine = outs.count > 1 ? outs.joined() + "amix=inputs=\(outs.count):duration=longest:normalize=0," : outs[0]
    graph.append("\(combine)alimiter=limit=0.97:level=disabled[out]")
    args += ["-filter_complex", graph.joined(separator: ";"), "-map", "[out]",
             "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", output.path]
    let (code, out) = run(ffmpeg, args)
    return code == 0 ? nil : "ffmpeg mix failed (exit \(code)):\n\(out)"
}

/// Writes one aligned track: AAC .m4a (for --separate) or raw 16 kHz mono PCM (for whisper).
func exportTrack(_ t: TrackSource, to dest: URL, pcm16k: Bool, normalize: Bool) -> String? {
    guard let ffmpeg = ffmpegPath else { return "ffmpeg not found" }
    var args = ffmpegBase
    var graph: [String] = []
    _ = addTrack(t, label: "x", firstInput: 0, normalize: normalize && !pcm16k, args: &args, graph: &graph)
    args += ["-filter_complex", graph.joined(separator: ";"), "-map", "[x]"]
    args += pcm16k ? pcmArgs + [dest.path] : ["-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", dest.path]
    let (code, out) = run(ffmpeg, args)
    return code == 0 ? nil : "ffmpeg failed for the \(t.name) track (exit \(code)):\n\(out)"
}

// MARK: - Leftovers / recovery

/// Hidden ".<name>.parts" folders in `dir`.
func findPartsDirs(in dir: URL) -> [URL] {
    let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    return items.filter {
        let n = $0.lastPathComponent
        return n.hasPrefix(".") && n.hasSuffix(".parts") && ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

/// True when the recording that owns the folder is still running.
func partsInUse(_ parts: Parts) -> Bool {
    guard let pid = parts.meta?.pid, pid > 0, pid != getpid(), kill(pid, 0) == 0 else { return false }
    let (_, cmd) = run("/bin/ps", ["-p", "\(pid)", "-o", "command="])
    return cmd.contains("record-audio")
}

/// Output path for a recovered folder; never overwrites a file.
func recoveredOutput(for parts: Parts) -> URL {
    let fm = FileManager.default
    var url: URL
    if let o = parts.meta?.output {
        url = URL(fileURLWithPath: o)
    } else {
        var n = parts.dir.lastPathComponent
        n.removeFirst() // leading "."
        n = String(n.dropLast(".parts".count))
        url = parts.dir.deletingLastPathComponent().appendingPathComponent("\(n).m4a")
    }
    let base = url.deletingPathExtension()
    var k = 1
    while fm.fileExists(atPath: url.path) {
        url = URL(fileURLWithPath: base.path + (k == 1 ? "-recovered" : "-recovered\(k)") + ".m4a")
        k += 1
    }
    return url
}
