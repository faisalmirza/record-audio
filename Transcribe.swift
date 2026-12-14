// Transcription: each track is transcribed on its own with whisper-cli, then
// the segments are merged by time into <name>.md ("Me" = mic, "Them" = system).
//
// Each track is cut into speech regions first (ffmpeg silencedetect), and only
// the regions go to whisper (one whisper-cli run per track, one file per region).
// This gives correct start times on a mostly silent track (whisper times are
// poor across long silence) and avoids text invented for silence.

import Foundation

let whisperPath: String? = ["/opt/homebrew/opt/whisper-cpp/bin/whisper-cli", "/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

/// The best model in ~/.cache/whisper-cpp/models (larger first), or nil.
func defaultModel() -> String? {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper-cpp/models")
    let names = ["ggml-large-v3-turbo.bin", "ggml-large-v3-turbo-q8_0.bin", "ggml-large-v3-turbo-q5_0.bin",
                 "ggml-large-v3.bin", "ggml-medium.bin", "ggml-small.bin", "ggml-base.bin"]
    return names.map { dir.appendingPathComponent($0).path }.first { FileManager.default.fileExists(atPath: $0) }
}

func err(_ msg: String) -> NSError {
    NSError(domain: "record-audio", code: 10, userInfo: [NSLocalizedDescriptionKey: msg])
}

func clock(_ ms: Int) -> String {
    let s = ms / 1000
    return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
}

/// One input for the transcript: raw 16 kHz mono s16le PCM on the recording
/// timeline, and its speaker label.
struct TranscriptInput {
    var pcm: URL
    var speaker: String
}

struct Utterance {
    var speaker: String
    var fromMs: Int
    var toMs: Int
    var text: String
}

let pcmRate = 16000
let pcmArgs = ["-ar", "\(pcmRate)", "-ac", "1", "-f", "s16le", "-c:a", "pcm_s16le"]

// MARK: - Speech regions

/// Speech regions (seconds) of a raw 16 kHz mono track.
func speechRegions(_ pcm: URL) -> [(Double, Double)] {
    guard let ffmpeg = ffmpegPath else { return [] }
    let size = (try? FileManager.default.attributesOfItem(atPath: pcm.path)[.size] as? Int) ?? 0
    let dur = Double(size) / Double(2 * pcmRate)
    guard dur > 0 else { return [] }
    let (_, log) = run(ffmpeg, ["-nostdin", "-hide_banner", "-nostats", "-f", "s16le", "-ar", "\(pcmRate)", "-ac", "1",
                                "-i", pcm.path, "-af", "silencedetect=n=-50dB:d=0.8", "-f", "null", "-"])
    var regions: [(Double, Double)] = []
    var cursor = 0.0
    for line in log.split(separator: "\n") {
        if let r = line.range(of: "silence_start: ") {
            let v = Double(line[r.upperBound...].prefix { "0123456789.-".contains($0) }) ?? cursor
            if v > cursor { regions.append((cursor, v)) }
            cursor = dur // until a silence_end says otherwise
        } else if let r = line.range(of: "silence_end: ") {
            cursor = Double(line[r.upperBound...].prefix { "0123456789.".contains($0) }) ?? cursor
        }
    }
    if cursor < dur { regions.append((cursor, dur)) }

    // Pad a little, join regions with short gaps, drop clicks.
    var merged: [(Double, Double)] = []
    for (s, e) in regions.map({ (max(0, $0.0 - 0.25), min(dur, $0.1 + 0.25)) }) {
        if let last = merged.last, s - last.1 < 1.0 {
            merged[merged.count - 1].1 = e
        } else {
            merged.append((s, e))
        }
    }
    return merged.filter { $0.1 - $0.0 >= 0.3 }
}

/// Writes part of a raw track as a 16-bit mono WAV, at least 1.2 s long
/// (whisper rejects shorter input).
func writeChunk(from pcm: FileHandle, start: Double, end: Double, to url: URL) throws {
    let from = Int(start * Double(pcmRate)) * 2
    let bytes = Int((end - start) * Double(pcmRate)) * 2
    try pcm.seek(toOffset: UInt64(from))
    var data = try pcm.read(upToCount: bytes) ?? Data()
    let minBytes = Int(1.2 * Double(pcmRate)) * 2
    if data.count < minBytes { data.append(Data(count: minBytes - data.count)) }
    var h = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; h.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; h.append(Data(bytes: &x, count: 2)) }
    h.append("RIFF".data(using: .ascii)!); u32(36 + data.count); h.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(1); u16(1); u32(pcmRate); u32(pcmRate * 2); u16(2); u16(16)
    h.append("data".data(using: .ascii)!); u32(data.count)
    try (h + data).write(to: url)
}

// MARK: - whisper

/// Whisper marks such as "[BLANK_AUDIO]", "(music)" or "*silence*".
func isNonSpeech(_ t: String) -> Bool {
    let pairs: [(Character, Character)] = [("[", "]"), ("(", ")"), ("*", "*"), ("♪", "♪")]
    return pairs.contains { t.first == $0.0 && t.last == $0.1 }
}

/// Transcribes the speech regions of one track.
func transcribeTrack(_ input: TranscriptInput, model: String) throws -> [Utterance] {
    guard let bin = whisperPath else { throw err("whisper-cli not found (brew install whisper-cpp)") }
    let regions = speechRegions(input.pcm)
    guard !regions.isEmpty else { return [] }
    let dir = input.pcm.deletingLastPathComponent()
    let fh = try FileHandle(forReadingFrom: input.pcm)
    defer { try? fh.close() }
    var chunks: [(URL, Int)] = []
    for (i, (s, e)) in regions.enumerated() {
        let url = dir.appendingPathComponent("\(input.speaker)-\(i).wav")
        try writeChunk(from: fh, start: s, end: e, to: url)
        chunks.append((url, Int((s * 1000).rounded())))
    }
    let (code, out) = run(bin, ["-m", model, "-l", "auto", "-oj", "-np"] + chunks.map { $0.0.path })

    var result: [Utterance] = []
    var parsed = 0
    for (url, startMs) in chunks {
        let json = URL(fileURLWithPath: url.path + ".json")
        guard let data = try? Data(contentsOf: json),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segs = root["transcription"] as? [[String: Any]] else { continue }
        parsed += 1
        for s in segs {
            let text = ((s["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let off = s["offsets"] as? [String: Any]
            let from = (off?["from"] as? Int) ?? 0
            let to = (off?["to"] as? Int) ?? from
            if text.isEmpty || isNonSpeech(text) { continue }
            result.append(Utterance(speaker: input.speaker, fromMs: startMs + from, toMs: startMs + to, text: text))
        }
    }
    if parsed == 0 { throw err("whisper-cli failed (exit \(code)):\n\(out.suffix(2000))") }
    return result
}

/// Transcribes the inputs and writes the merged Markdown transcript next to the
/// recording. Deletes the temp audio.
func writeTranscript(_ inputs: [TranscriptInput], recording: URL, model: String) throws -> URL {
    defer {
        // The PCM files live in a private temp folder: remove it with them.
        for d in Set(inputs.map { $0.pcm.deletingLastPathComponent() }) { try? FileManager.default.removeItem(at: d) }
    }
    var all: [Utterance] = []
    for i in inputs {
        print("Transcribing \(i.speaker == "Me" ? "microphone" : i.speaker == "Them" ? "system audio" : "recording") track...")
        all += try transcribeTrack(i, model: model)
    }
    all.sort { ($0.fromMs, $0.speaker) < ($1.fromMs, $1.speaker) }

    // Join consecutive segments of the same speaker into one paragraph.
    var paras: [Utterance] = []
    for u in all {
        if var last = paras.last, last.speaker == u.speaker, u.fromMs - last.toMs < 3000 {
            last.text += " " + u.text
            last.toMs = max(last.toMs, u.toMs)
            paras[paras.count - 1] = last
        } else {
            paras.append(u)
        }
    }

    let name = recording.deletingPathExtension().lastPathComponent
    var md = "# Transcript: \(name)\n\n"
    md += "- Recording: `\(recording.lastPathComponent)`\n"
    md += "- Model: `\((model as NSString).lastPathComponent)` (whisper.cpp, language auto-detect)\n"
    let speakers = Set(inputs.map { $0.speaker })
    if speakers.contains("Me") || speakers.contains("Them") {
        md += "- Speakers: **Me** = microphone, **Them** = system audio (other participants)\n"
    }
    md += "\n"
    if paras.isEmpty { md += "_No speech was recognized._\n" }
    for p in paras {
        md += "**\(p.speaker)** [\(clock(p.fromMs))]: \(p.text)\n\n"
    }
    let dest = recording.deletingPathExtension().appendingPathExtension("md")
    try md.write(to: dest, atomically: true, encoding: .utf8)
    return dest
}

// MARK: - Inputs

func makeTempDir() throws -> URL {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("record-audio-\(getpid())-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    return tmp
}

/// Transcript inputs from a .parts folder (made before the folder is deleted).
func transcriptInputs(_ parts: Parts) throws -> [TranscriptInput] {
    let tmp = try makeTempDir()
    var res: [TranscriptInput] = []
    for t in parts.tracks {
        let pcm = tmp.appendingPathComponent("\(t.name).pcm")
        if let e = exportTrack(t, to: pcm, pcm16k: true, normalize: false) { throw err(e) }
        res.append(TranscriptInput(pcm: pcm, speaker: t.label))
    }
    return res
}

/// Transcript inputs for --transcribe-only: <name>.mic.m4a / <name>.system.m4a
/// from --separate when they exist, else the mixed file.
func transcriptInputs(forFile file: URL) throws -> [TranscriptInput] {
    guard let ffmpeg = ffmpegPath else { throw err("ffmpeg not found") }
    let fm = FileManager.default
    let base = file.deletingPathExtension()
    var sources: [(URL, String)] = []
    for (ext, speaker) in [("mic", "Me"), ("system", "Them")] {
        let u = base.appendingPathExtension("\(ext).m4a")
        if fm.fileExists(atPath: u.path) { sources.append((u, speaker)) }
    }
    if sources.isEmpty { sources = [(file, "Call")] }
    let tmp = try makeTempDir()
    var res: [TranscriptInput] = []
    for (i, (u, speaker)) in sources.enumerated() {
        let pcm = tmp.appendingPathComponent("\(i).pcm")
        let (code, out) = run(ffmpeg, ffmpegBase + ["-i", u.path] + pcmArgs + [pcm.path])
        if code != 0 { throw err("ffmpeg failed for \(u.path):\n\(out)") }
        res.append(TranscriptInput(pcm: pcm, speaker: speaker))
    }
    return res
}
