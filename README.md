# Simple Music Player

After trying many music players, I found that playback often used 30–40% CPU or
more. I made Simple Music Player as a lightweight alternative: playing music
itself should not need much CPU.

Simple Music Player is a minimal SwiftUI music player for macOS. Open audio
files, folders, or CUE sheets; folders are scanned recursively and the first
track starts playing. The interface provides playback controls, seeking, a
playlist, and an output-device selector.

Audio playback uses `AVAudioEngine` and `AVAudioPlayerNode` bound to the
selected Core Audio output device, with `AVAudioFile` and macOS AudioToolbox
providing native codec and metadata support (including FLAC). No third-party
decoder libraries or command-line tools are required.

The optional **Hog** control, next to the output-device selector, takes
exclusive control of the selected device during playback via Core Audio and
releases it when playback stops.

When the selected output device supports a track's sample rate, the player
switches the device to match it; otherwise `AVAudioEngine` resamples to the
device's active sample rate. Adjacent tracks with matching audio formats are
pre-scheduled on `AVAudioPlayerNode` for gapless playback, while format changes
trigger a brief output restart so the device can switch sample rates if
supported.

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
individual tracks (with fallback support for common CUE text encodings).

To package the macOS app bundle, run `make` (release) or `make MODE=debug`.
This creates `Simple Music Player.app` in the repository root.

Supported formats depend on the audio file types available in macOS.

## Concurrency and memory safety

Swift targets enable Swift strict memory safety. `AudioPlayer` is an actor that
coordinates playlist state, `AVAudioEngine` output, and `AVAudioPlayerNode`
segment scheduling. `unsafe` operations are limited to Core Audio device
property boundaries (enumeration, sample-rate switching, and hog mode) and
AudioToolbox metadata inspection.
