# record-audio

Records audio only — system output (apps, or the other participants of a call) plus the
microphone (you) — into one `.m4a`. No audio driver needed (ScreenCaptureKit, macOS 15+).


## Install

```
brew install faisalmirza/tap/record-audio
```

Needs macOS 15 (Sequoia) or later and the Xcode command line tools
(`xcode-select --install`): Homebrew compiles the Swift source on your Mac.
`ffmpeg` and `whisper-cpp` come with the formula. For transcripts, download a
whisper model once:

```
mkdir -p ~/.cache/whisper-cpp/models
curl -L -o ~/.cache/whisper-cpp/models/ggml-large-v3-turbo.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
```

## Usage

```
record-audio                      # menu to choose the microphone, then record
record-audio meeting.m4a          # custom output (default ~/Recordings/recording-YYYY-MM-DD_HH-MM-SS.m4a)
record-audio --mic airpods        # choose the microphone by part of its name (or number)
record-audio --no-mic             # system audio only
record-audio --list-devices       # show the input devices and their numbers
record-audio --app zoom.us --stop-with-app   # only Zoom's audio; stop when Zoom quits
record-audio --transcribe         # also write <name>.md (Me / Them, with times)
record-audio --separate           # also keep <name>.mic.m4a and <name>.system.m4a
record-audio --split-stereo       # me on the left channel, them on the right
record-audio --recover            # save leftovers of a crashed or killed recording
record-audio --transcribe-only ~/Recordings/call-….m4a
record-audio --dry-run            # checks + device choice, print the plan, no recording
record-audio-toggle [options]     # start in the background / stop (for Alfred or a hotkey)
```

Keys while recording: **p** or **space** = pause/resume, **q** or **Ctrl+C** = stop
and save. Without a terminal: `kill -USR1 <pid>` = pause/resume, `kill -INT <pid>` = stop.
Paused time is left out of the recording. A notification shows when the file is saved.

## Microphone

With a terminal and no `--mic` / `--no-mic`, a numbered menu lists the input
devices (Enter = the system default, `0` = no microphone). Without a terminal
(`record-audio-toggle`, cron) the default device is used. The device is passed by
its ID, so a later change of the system default does not move the recording.

If the microphone disconnects (AirPods out of range), a warning is printed and
system audio keeps recording into the same file. If the capture stream stops, it
is restarted (system audio only when the microphone is gone). When the device is
back, the capture restarts with it (a gap of about a second).

## Live levels and warnings

The status line shows a level meter per source (RMS dBFS of the last 4 seconds):
`REC 00:12:34  mic ▃▅▆▅ -23 dB  sys ▂▄▁▁ -30 dB`. One line warns when a source is
below -55 dBFS for 30 s, and one line when the audio is back.

## Mix

Each track is leveled (`dynaudnorm`, at most +18 dB, silence stays silent) and
then mixed and limited to AAC 160 kbit/s. `--no-normalize` turns the leveling off.
`--split-stereo` puts you on the left channel and the others on the right.

## Transcription

`--transcribe` (or `--transcribe-only <file.m4a>` later) runs `whisper-cli` on each
track by itself, so the transcript knows who speaks: **Me** (microphone) and
**Them** (system audio). The speech regions are cut out first (ffmpeg
`silencedetect`), which gives correct times and no invented text in silences.
Language: auto-detect (Dutch, English, Urdu, …). Model: `--model <path>`, else the
largest of `ggml-large-v3-turbo`, `ggml-medium`, `ggml-small`, `ggml-base` in
`~/.cache/whisper-cpp/models`. `--transcribe-only` uses `<name>.mic.m4a` and
`<name>.system.m4a` when they exist (from `--separate`), else the mixed file (one
speaker label). Temp WAV files are deleted.

## Temp tracks and crash recovery

While recording, each source is written to `~/Recordings/.<name>.parts/` as raw
16-bit PCM (no header, nothing to finalize), plus `tracks.json` with each segment's
rate, channels and start offset. Every byte written survives a crash, `kill -9` or
a full disk. The folder is deleted after the final mix.

Disk use per hour of recording (the final `.m4a` is about 70 MB per hour):

| track | format | per hour |
|---|---|---|
| system audio | 48 kHz stereo | 690 MB |
| microphone, built-in | 48 kHz mono | 345 MB |
| microphone, AirPods | 24 kHz mono | 173 MB |

A start warns when less than 2 GB is free, and prints a hint when leftover
`.parts` folders exist. `record-audio --recover` mixes every leftover in
`~/Recordings` (or `--recover <folder>`) into its `.m4a`; if that name is taken it
writes `<name>-recovered.m4a`. A folder of a recording that is still running is
skipped. `--recover` also accepts `--transcribe`, `--separate`, `--split-stereo`.

## record-audio-toggle

`record-audio-toggle [options]` starts `record-audio [options]` in the background
(log `~/Recordings/.record-audio.log`, PID file `~/Recordings/.record-audio.pid`),
or sends SIGINT to the running one so that it saves. For Alfred or a hotkey:
"Run Script" `/opt/homebrew/bin/record-audio-toggle`. macOS may ask to allow the
launcher app (e.g. Alfred) for Screen & System Audio Recording and Microphone,
because that app starts the process.

## Permissions

macOS asks for "Screen & System Audio Recording" and "Microphone" the first
time (for the terminal app that runs `record-audio`). The Homebrew build has an
ad-hoc code signature, so after `brew upgrade record-audio` macOS can ask for
Screen & System Audio Recording again: remove the old entry in System Settings →
Privacy & Security, allow the new one, and restart the terminal.

## Build from source

```
./build.sh ./record-audio      # or: swiftc -O -o record-audio *.swift (see build.sh)
```

`build.sh` signs with a self-signed certificate "record-audio signing" in its own
keychain (made once per Mac, headless), so a local rebuild keeps the Screen &
System Audio Recording grant.

## Debug and tests

- `RECORD_AUDIO_DEBUG=1` prints the sample format of each source and the options.
- `RECORD_AUDIO_SYNTHETIC=<mic-file>:<system-file>` replaces the capture with two
  audio files played in real time (no permission needed). It tests the meters,
  pause, crash recovery, the mix and the transcript. `RECORD_AUDIO_SILENCE_SECS=5`
  shortens the silence warning time.

## License

MIT
