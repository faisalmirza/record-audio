// record-audio: record audio (system output + microphone) into one .m4a.
//
// Uses ScreenCaptureKit (macOS 15+): system audio via capturesAudio, the chosen
// microphone via captureMicrophone + microphoneCaptureDeviceID. Each source is
// written as crash-tolerant raw PCM segments (Track.swift) with their start
// offsets on a shared timeline in tracks.json; ffmpeg aligns, normalizes and
// mixes them into the final AAC .m4a (Mix.swift). --recover mixes leftovers of
// a crashed run; --transcribe runs whisper-cli per track (Transcribe.swift).
//
// Install: brew install faisalmirza/tap/record-audio. See README.md.

import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)

let debugEnabled = ProcessInfo.processInfo.environment["RECORD_AUDIO_DEBUG"] != nil
let syntheticMode = ProcessInfo.processInfo.environment["RECORD_AUDIO_SYNTHETIC"] != nil

func debugLog(_ s: String) { FileHandle.standardError.write("\(s)\n".data(using: .utf8)!) }

func warn(_ msg: String) { FileHandle.standardError.write("record-audio: \(msg)\n".data(using: .utf8)!) }

func fail(_ msg: String, code: Int32 = 1) -> Never {
    warn(msg)
    exit(code)
}

// MARK: - CLI

let recordAudioVersion = "1.0.0"

let usageText = """
usage: record-audio [options] [output.m4a]
       record-audio --recover [folder]
       record-audio --transcribe-only <file.m4a>
       record-audio --list-devices

Records system audio (other call participants) plus the microphone (you)
into one AAC .m4a file. Press Ctrl+C to stop, p or space to pause/resume.

  output.m4a            default: ~/Recordings/recording-YYYY-MM-DD_HH-MM-SS.m4a
  --mic <name|number>   microphone: part of the name, a number from
                        --list-devices, or "none". Without --mic (and without
                        --no-mic) a menu asks when stdin is a terminal.
  --no-mic              record system audio only
  --list-devices        list the input devices and exit
  --app <name>          record only this app's audio (zoom.us, Microsoft Teams,
                        Google Chrome, FaceTime, ...); part of the app name or
                        bundle id
  --stop-with-app       with --app: stop and save when that app quits
  --separate            also keep <name>.mic.m4a and <name>.system.m4a (aligned)
  --split-stereo        put me on the left channel, them on the right
  --no-normalize        do not level the tracks before mixing
  --transcribe          after saving, write <name>.md (whisper-cli; Me / Them)
  --model <path>        whisper model (default: the largest of large-v3-turbo,
                        medium, small, base in ~/.cache/whisper-cpp/models)
  --recover [folder]    mix leftover ~/Recordings/.<name>.parts folders (from a
                        crash or kill) into their .m4a; or only the given folder
  --transcribe-only <f> transcribe an existing recording (uses <name>.mic.m4a
                        and <name>.system.m4a when they exist)
  --dry-run             do the checks and the device choice, print the plan, exit
  --version             print the version and exit

Controls while recording: p or space = pause/resume (also: kill -USR1 <pid>),
q or Ctrl+C = stop and save.
"""

func usage(_ code: Int32 = 2) -> Never {
    print(usageText)
    exit(code)
}

struct Options {
    var separate = false
    var noMic = false
    var micQuery: String?
    var listDevices = false
    var recover = false
    var recoverPath: String?
    var transcribe = false
    var transcribeOnly: String?
    var model: String?
    var app: String?
    var stopWithApp = false
    var splitStereo = false
    var normalize = true
    var dryRun = false
    var output: String?
}

func parseOptions(_ argv: [String]) -> Options {
    var o = Options()
    var i = 0
    func value(_ opt: String) -> String {
        i += 1
        guard i < argv.count else { warn("\(opt) needs a value"); usage() }
        return argv[i]
    }
    while i < argv.count {
        let a = argv[i]
        switch a {
        case "-h", "--help": usage(0)
        case "--version": print("record-audio \(recordAudioVersion)"); exit(0)
        case "--separate": o.separate = true
        case "--no-mic": o.noMic = true
        case "--mic": o.micQuery = value(a)
        case "--list-devices": o.listDevices = true
        case "--recover":
            o.recover = true
            if i + 1 < argv.count, !argv[i + 1].hasPrefix("-") { o.recoverPath = value(a) }
        case "--transcribe": o.transcribe = true
        case "--transcribe-only": o.transcribeOnly = value(a)
        case "--model": o.model = value(a)
        case "--app": o.app = value(a)
        case "--stop-with-app": o.stopWithApp = true
        case "--split-stereo": o.splitStereo = true
        case "--no-normalize": o.normalize = false
        case "--dry-run": o.dryRun = true
        default:
            if a.hasPrefix("-") { warn("unknown option: \(a)"); usage() }
            if o.output != nil { usage() }
            o.output = a
        }
        i += 1
    }
    if o.noMic && o.micQuery != nil { fail("use --mic or --no-mic, not both") }
    if o.stopWithApp && o.app == nil { fail("--stop-with-app needs --app <name>") }
    return o
}

let opts = parseOptions(Array(CommandLine.arguments.dropFirst()))
if debugEnabled { debugLog("options: \(opts)") }
let fm = FileManager.default
let recordingsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Recordings")
let mixOptions = MixOptions(splitStereo: opts.splitStereo, normalize: opts.normalize)

// MARK: - Helpers

/// stdin is a terminal and this process is in its foreground (reading or changing
/// the terminal from the background would stop the process with SIGTTIN/SIGTTOU).
func interactiveTerminal() -> Bool {
    isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
}

func notify(_ text: String) {
    let esc = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    run("/usr/bin/osascript", ["-e", "display notification \"\(esc)\" with title \"record-audio\""])
}

func hms(_ seconds: Int) -> String {
    String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
}

func freeBytes(_ url: URL) -> Int64? {
    (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
}

func resolveModel() -> String {
    if let m = opts.model {
        let p = (m as NSString).expandingTildeInPath
        guard fm.fileExists(atPath: p) else { fail("model not found: \(p)") }
        return p
    }
    guard let m = defaultModel() else { fail("no whisper model in ~/.cache/whisper-cpp/models (use --model <path>)\nDownload one: mkdir -p ~/.cache/whisper-cpp/models && curl -L -o ~/.cache/whisper-cpp/models/ggml-large-v3-turbo.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin") }
    return m
}

/// Mixes a .parts folder into `output` (plus --separate files and --transcribe
/// WAVs), then deletes the folder. Returns the transcript inputs, if any.
func finalize(_ parts: Parts, output: URL) -> [TranscriptInput]? {
    if let e = mix(parts, to: output, options: mixOptions) {
        fail("\(e)\nTemp files kept in \(parts.dir.path) (retry: record-audio --recover \"\(parts.dir.path)\")")
    }
    if opts.separate {
        for t in parts.tracks {
            let dest = output.deletingPathExtension().appendingPathExtension("\(t.name).m4a")
            if let e = exportTrack(t, to: dest, pcm16k: false, normalize: opts.normalize) {
                fail("\(e)\nTemp files kept in \(parts.dir.path)")
            }
            print("Saved \(t.name) track: \(dest.path)")
        }
    }
    var wavs: [TranscriptInput]?
    if opts.transcribe {
        do { wavs = try transcriptInputs(parts) } catch { warn("cannot prepare the transcription: \(error.localizedDescription)") }
    }
    try? fm.removeItem(at: parts.dir)
    return wavs
}

func transcribe(_ wavs: [TranscriptInput], recording: URL, model: String) {
    do {
        let md = try writeTranscript(wavs, recording: recording, model: model)
        print("Saved transcript: \(md.path)")
    } catch {
        warn("transcription failed: \(error.localizedDescription)")
    }
}

// MARK: - Modes without capture

if opts.listDevices {
    print("Input devices:")
    printDeviceList(inputDevices())
    exit(0)
}

if ffmpegPath == nil { fail("ffmpeg not found (brew install ffmpeg)") }
if (opts.transcribe || opts.transcribeOnly != nil) && whisperPath == nil {
    fail("whisper-cli not found (brew install whisper-cpp)")
}
let model: String? = (opts.transcribe || opts.transcribeOnly != nil) ? resolveModel() : nil

if let file = opts.transcribeOnly {
    let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath).standardizedFileURL
    guard fm.fileExists(atPath: url.path) else { fail("file not found: \(url.path)") }
    do { transcribe(try transcriptInputs(forFile: url), recording: url, model: model!) } catch { fail(error.localizedDescription) }
    exit(0)
}

/// Returns the exit code.
func recoverMode() -> Int32 {
    let dirs: [URL]
    if let p = opts.recoverPath {
        let u = URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
        dirs = u.lastPathComponent.hasSuffix(".parts") ? [u] : findPartsDirs(in: u)
    } else {
        dirs = findPartsDirs(in: recordingsDir)
    }
    if dirs.isEmpty { print("Nothing to recover."); return 0 }
    var failed = false
    for d in dirs {
        guard fm.fileExists(atPath: d.path) else { warn("not found: \(d.path)"); failed = true; continue }
        let parts: Parts
        do { parts = try Parts.load(d) } catch { warn("cannot read \(d.path): \(error.localizedDescription)"); failed = true; continue }
        if partsInUse(parts) { print("Skipped \(d.path): that recording is still running."); continue }
        if parts.tracks.isEmpty { print("Skipped \(d.path): it holds no audio (remove it with: rm -r \"\(d.path)\")"); continue }
        let out = recoveredOutput(for: parts)
        let length = parts.tracks.compactMap { $0.seconds }.max().map { hms(Int($0)) } ?? "old format"
        print("Recovering \(d.lastPathComponent) (\(parts.tracks.map { $0.name }.joined(separator: " + ")), \(length))...")
        let wavs = finalize(parts, output: out)
        print("Saved \(out.path)")
        if let w = wavs, let m = model { transcribe(w, recording: out, model: m) }
    }
    return failed ? 1 : 0
}

if opts.recover { exit(recoverMode()) }

// MARK: - Recording setup

let outputURL: URL = {
    if let a = opts.output {
        var p = (a as NSString).expandingTildeInPath
        if !p.lowercased().hasSuffix(".m4a") { p += ".m4a" }
        return URL(fileURLWithPath: p).standardizedFileURL
    }
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return recordingsDir.appendingPathComponent("recording-\(df.string(from: Date())).m4a")
}()
do {
    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
} catch { fail("cannot create directory: \(error.localizedDescription)") }
if fm.fileExists(atPath: outputURL.path) { fail("output file exists: \(outputURL.path)") }

let baseName = outputURL.deletingPathExtension().lastPathComponent
let partsDir = outputURL.deletingLastPathComponent().appendingPathComponent(".\(baseName).parts", isDirectory: true)
if fm.fileExists(atPath: partsDir.path) { fail("temp folder exists: \(partsDir.path) (run: record-audio --recover)") }

// Preflight: leftovers and disk space.
let leftovers = Set(findPartsDirs(in: recordingsDir) + findPartsDirs(in: outputURL.deletingLastPathComponent()))
    .filter { (try? Parts.load($0)).map { !partsInUse($0) } ?? true }
if !leftovers.isEmpty {
    print("Note: \(leftovers.count) unfinished recording(s) found. To save them, run: record-audio --recover")
}
if let free = freeBytes(outputURL.deletingLastPathComponent()), free < 2_000_000_000 {
    warn(String(format: "warning: only %.1f GB free disk space (a recording needs about 1 GB per hour)", Double(free) / 1e9))
}

// Microphone choice.
let devices = inputDevices()
let micChoice: MicChoice = {
    if opts.noMic { return .none }
    if let q = opts.micQuery {
        do { return try matchMic(q, in: devices) } catch { fail(error.localizedDescription) }
    }
    if interactiveTerminal() && !syntheticMode { return micMenu(devices) }
    if let d = devices.first(where: { $0.isDefault }) ?? devices.first { return .device(d) }
    warn("warning: no input device found; recording system audio only")
    return .none
}()
var captureConfig = CaptureConfig(appQuery: opts.app)
if case .device(let d) = micChoice {
    captureConfig.micID = d.id
    captureConfig.micName = d.name
}
let useMic = captureConfig.micID != nil

if opts.dryRun {
    print("Output:     \(outputURL.path)")
    print("System:     \(opts.app.map { "audio of apps matching \"\($0)\"" } ?? "all system audio")\(opts.stopWithApp ? " (stop when the app quits)" : "")")
    print("Microphone: \(captureConfig.micName.map { "\($0) [\(captureConfig.micID!)]" } ?? "none")")
    print("Mix:        \(opts.splitStereo ? "split stereo (me left, them right)" : "centre")\(opts.normalize ? ", normalized" : "")\(opts.separate ? ", separate tracks" : "")")
    if let m = model { print("Transcribe: \(m)") }
    exit(0)
}

// MARK: - Permissions

let permissionHelp = """

    Grant the permissions to your terminal app (iTerm / Terminal) and to record-audio:
      System Settings -> Privacy & Security -> "Screen & System Audio Recording"
      System Settings -> Privacy & Security -> "Microphone"
    Enable them in both lists, then quit and restart the terminal.
    """

var screenPreflightDenied = false

func checkPermissions(withMic: Bool) {
    if !CGPreflightScreenCaptureAccess() {
        // Shows the system prompt the first time. The capture start below gives the final verdict.
        _ = CGRequestScreenCaptureAccess()
        screenPreflightDenied = true
    }
    guard withMic else { return }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: break
    case .notDetermined:
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        AVCaptureDevice.requestAccess(for: .audio) { ok = $0; sem.signal() }
        sem.wait()
        if !ok { fail("Microphone permission was denied." + permissionHelp) }
    default:
        fail("Microphone permission is not granted." + permissionHelp)
    }
}

if !syntheticMode { checkPermissions(withMic: useMic) }

// MARK: - Terminal control

var savedTermios = termios()
var termiosSaved = false

func restoreTerminal() {
    if termiosSaved { tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios) }
}

/// Single-key input (no Enter needed, no echo). Ctrl+C keeps working (ISIG stays on).
func enableKeyInput() {
    guard tcgetattr(STDIN_FILENO, &savedTermios) == 0 else { return }
    termiosSaved = true
    atexit { restoreTerminal() }
    var t = savedTermios
    t.c_lflag &= ~tcflag_t(ICANON | ECHO)
    withUnsafeMutableBytes(of: &t.c_cc) { cc in
        cc[Int(VMIN)] = 1
        cc[Int(VTIME)] = 0
    }
    tcsetattr(STDIN_FILENO, TCSANOW, &t)
}

// MARK: - Live status

let statusOnTTY = isatty(STDOUT_FILENO) == 1

final class SourceStatus {
    let label: String
    var history: [Float] = []
    var lastSound = Date()
    var warned = false
    init(_ label: String) { self.label = label }

    static let silenceDB: Float = -55
    static let silenceSeconds: Double = Double(ProcessInfo.processInfo.environment["RECORD_AUDIO_SILENCE_SECS"] ?? "") ?? 30

    func meter() -> String {
        let blocks = Array("▁▂▃▄▅▆▇█")
        let bars = history.map { db -> Character in
            let x = (Double(db) + 60) / 60 // -60 dB .. 0 dB
            return blocks[max(0, min(blocks.count - 1, Int(x * Double(blocks.count))))]
        }
        let pad = String(repeating: "▁", count: max(0, 4 - bars.count))
        let last = history.last ?? -.infinity
        let db = last > -100 ? String(format: "%3d dB", Int(last.rounded())) : " -- dB"
        return "\(label) \(pad)\(String(bars)) \(db)"
    }

    /// Updates with this second's level; returns a notice when silence starts or ends.
    func update(_ level: Float?, now: Date, paused: Bool) -> String? {
        let db = level ?? -.infinity
        history.append(max(db, -120))
        if history.count > 4 { history.removeFirst() }
        if paused { lastSound = now; return nil }
        if db > Self.silenceDB {
            lastSound = now
            if warned { warned = false; return "\(label): audio is back" }
        } else if !warned && now.timeIntervalSince(lastSound) >= Self.silenceSeconds {
            warned = true
            return "\(label): silent for \(Int(Self.silenceSeconds)) s (below \(Int(Self.silenceDB)) dBFS)"
        }
        return nil
    }
}

/// Prints a one-line notice above the status line.
func notice(_ text: String) {
    if statusOnTTY { print("\r\u{1B}[K", terminator: "") }
    print("record-audio: \(text)")
}

// MARK: - Run

try? fm.createDirectory(at: partsDir, withIntermediateDirectories: true)
let recorder = Recorder(partsDir: partsDir, outputURL: outputURL, config: captureConfig)

let (stopEvents, stopContinuation) = AsyncStream<String>.makeStream()
func requestStop(_ reason: String) { stopContinuation.yield(reason) }

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGUSR1] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    signalSources.append(src)
}

@MainActor final class Session {
    var paused = false
    var pausedTotal = 0.0
    var pauseStart: Date?
    let started = Date()
    var sources: [(SourceStatus, TrackWriter)] = []
    var micConnected = true
    var appPIDs: [pid_t] = []
    var lastLogLine = Date.distantPast

    func activeSeconds(_ now: Date = Date()) -> Int {
        Int(now.timeIntervalSince(started) - pausedTotal - (pauseStart.map { now.timeIntervalSince($0) } ?? 0))
    }

    func togglePause() {
        paused.toggle()
        recorder.setPaused(paused)
        if paused {
            pauseStart = Date()
            notice("paused (p or space to resume)")
        } else {
            if let s = pauseStart { pausedTotal += Date().timeIntervalSince(s) }
            pauseStart = nil
            notice("resumed")
        }
        tick(redrawOnly: true)
    }

    func tick(redrawOnly: Bool = false) {
        let now = Date()
        if !redrawOnly {
            for (st, tw) in sources {
                if let n = st.update(tw.takeLevel(), now: now, paused: paused) { notice(n) }
            }
            checkDevices()
            checkApps()
        }
        let state = paused ? "PAUSED" : "REC"
        let meters = sources.map { $0.0.meter() }.joined(separator: "  ")
        let line = "\(state) \(hms(activeSeconds(now)))  \(meters)"
        if statusOnTTY {
            print("\r\u{1B}[K  \(line)", terminator: "")
        } else if now.timeIntervalSince(lastLogLine) >= 60 {
            lastLogLine = now
            print(line)
        }
    }

    private var lastDeviceCheck = Date.distantPast
    private func checkDevices() {
        guard let id = captureConfig.micID, !syntheticMode, Date().timeIntervalSince(lastDeviceCheck) >= 2 else { return }
        lastDeviceCheck = Date()
        let connected = AVCaptureDevice(uniqueID: id)?.isConnected ?? false
        guard connected != micConnected else { return }
        micConnected = connected
        if connected {
            notice("microphone \"\(captureConfig.micName ?? id)\" is connected again")
            Task { @MainActor in await recorder.restartWithMic() }
        } else {
            notice("warning: microphone \"\(captureConfig.micName ?? id)\" disconnected; system audio keeps recording")
        }
    }

    private func checkApps() {
        guard opts.stopWithApp, !appPIDs.isEmpty else { return }
        if appPIDs.allSatisfy({ kill($0, 0) != 0 && errno == ESRCH }) {
            appPIDs = []
            requestStop("\(opts.app!) quit")
        }
    }
}

Task { @MainActor in
    let session = Session()
    recorder.onNotice = { notice($0) }
    recorder.onFatal = { msg in notice(msg); requestStop(msg) }
    signalSources[0].setEventHandler { requestStop("interrupt") }
    signalSources[1].setEventHandler { requestStop("terminate") }
    signalSources[2].setEventHandler { session.togglePause() }
    signalSources.forEach { $0.resume() }

    do {
        try await recorder.start()
    } catch {
        let ns = error as NSError
        var msg = "cannot start capture: \(error.localizedDescription) (\(ns.domain) \(ns.code))"
        if screenPreflightDenied || (ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userDeclined.rawValue) {
            msg += "\nScreen & System Audio Recording permission is not granted." + permissionHelp
        }
        try? fm.removeItem(at: partsDir)
        fail(msg)
    }

    print("Recording to \(outputURL.path)")
    var what = opts.app == nil ? "system audio" : "audio of \(recorder.apps.map { $0.applicationName }.joined(separator: ", "))"
    if useMic { what += " + microphone (\(captureConfig.micName ?? "default"))" }
    if syntheticMode { what += " [synthetic test source]" }
    let keys = interactiveTerminal() ? "p/space = pause, q or Ctrl+C = stop" : "Ctrl+C = stop, kill -USR1 \(getpid()) = pause"
    print("Sources: \(what). \(keys).")
    session.appPIDs = recorder.apps.map { $0.processID }
    session.sources = [(SourceStatus("sys"), recorder.system)]
    if recorder.micActive { session.sources.insert((SourceStatus("mic"), recorder.mic), at: 0) }

    var keySource: DispatchSourceRead?
    if interactiveTerminal() {
        enableKeyInput()
        let ks = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        ks.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 64)
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n <= 0 { ks.cancel(); return }
            for b in buf[0..<n] {
                switch b {
                case UInt8(ascii: "p"), UInt8(ascii: "P"), UInt8(ascii: " "): session.togglePause()
                case UInt8(ascii: "q"), UInt8(ascii: "Q"): requestStop("q")
                default: break
                }
            }
        }
        ks.resume()
        keySource = ks
    }

    let ticker = DispatchSource.makeTimerSource(queue: .main)
    ticker.schedule(deadline: .now(), repeating: 1)
    ticker.setEventHandler { MainActor.assumeIsolated { session.tick() } }
    ticker.resume()

    var reason = "interrupt"
    for await r in stopEvents { reason = r; break }
    ticker.cancel()
    keySource?.cancel()
    restoreTerminal()
    if session.paused { session.togglePause() }
    let recorded = session.activeSeconds()
    print(statusOnTTY ? "\nStopping (\(reason))..." : "Stopping (\(reason))...")

    await recorder.stop()
    for t in [recorder.system, recorder.mic] where t.error != nil {
        warn("\(t.name) track error: \(t.error!)")
    }
    if recorder.micActive && recorder.mic.framesTotal == 0 {
        warn("warning: no microphone audio was captured.")
    }
    let parts: Parts
    do { parts = try Parts.load(partsDir) } catch { fail("cannot read \(partsDir.path): \(error.localizedDescription)") }
    if parts.tracks.isEmpty {
        try? fm.removeItem(at: partsDir)
        fail("no audio was captured.")
    }

    let wavs = finalize(parts, output: outputURL)
    print("Saved \(outputURL.path) (\(hms(recorded)))")
    notify("Saved \(outputURL.lastPathComponent) (\(hms(recorded)))")
    if let w = wavs, let m = model {
        signal(SIGINT, SIG_DFL) // the recording is safe; Ctrl+C may now abort the transcription
        transcribe(w, recording: outputURL, model: m)
        notify("Transcript saved: \(outputURL.deletingPathExtension().lastPathComponent).md")
    }
    exit(0)
}

dispatchMain()
