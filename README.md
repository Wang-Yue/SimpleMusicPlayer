# Simple Music Player

After trying many music players, I found that playback often used 30–40% CPU or
more. I made Simple Music Player as a lightweight alternative: playing music
itself should not need much CPU.

Simple Music Player is a minimal SwiftUI music player for macOS. Open audio
files, folders, or CUE sheets; folders are scanned recursively and the first
track starts playing. The interface provides playback controls, seeking, a
playlist, and an output-device selector. Decoding runs ahead into a shared PCM
ring buffer so adjacent tracks at the same sample rate can be fed continuously
to the output.

Audio output uses a Core Audio HAL Output Audio Unit.
The optional **Hog** control, next to the output-device selector, takes
exclusive control of the selected device during playback and releases it when
playback stops.
Audio input uses macOS AudioToolbox, including its native FLAC support. No
third-party decoder libraries or command-line tools are required.

Playback preserves the source sample rate and carries channel labels from the
decoder into the HAL Output Audio Unit. When source and device layouts have the
same number of channels, the unit maps channels by their speaker labels; when
channel counts differ, Core Audio handles the layout conversion. The player
does not perform software sample-rate conversion or apply gain. The selected
output device is switched to the track's rate when needed and supported. Tracks with different sample rates
or channel layouts have a brief output restart, so gapless playback across
those changes is not guaranteed. Output is sent as 64-bit floating-point PCM;
downstream device or hardware processing may still affect the final digital
signal.

## Requirements

- macOS 27 or later
- Swift 6.2 or later
- macOS AudioToolbox codecs for the selected file formats

## Build and run

Use Swift Package Manager:

```sh
swift build
swift test
swift run simple-music-player
```

Choose **Open…** to select audio files, folders, or CUE sheets. You can also
pass file or folder paths to `simple-music-player` when launching it. Folder
scans are recursive, and audio files referenced by CUE sheets are played as
individual tracks.

To package the macOS app bundle, run `make` (release) or `make MODE=debug`.
This creates `Simple Music Player.app` in the repository root.

Supported formats depend on the audio file types available in macOS.

## Concurrency and memory safety

Swift targets enable Swift strict memory safety. AudioToolbox owns file
decoding and conversion to the player's interleaved Float64 PCM format at the
source sample rate. Unsafe operations are limited to AudioToolbox/Core Audio
buffer and property boundaries. The render callback uses an atomic
single-producer/single-consumer PCM ring and does not allocate audio buffers
on the real-time thread.
