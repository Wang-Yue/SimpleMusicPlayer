import SwiftUI
import UniformTypeIdentifiers
import PlayerCore

@main
struct SimpleMusicPlayerApp: App {
  @State private var model = PlayerViewModel()

  var body: some Scene {
    WindowGroup("Simple Music Player") {
      PlayerWindow()
        .environment(model)
        .frame(minWidth: 560, minHeight: 420)
        .task {
          await model.initialize()
        }
    }
  }
}

private struct PlayerWindow: View {
  @Environment(PlayerViewModel.self) private var model

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Button {
          model.isImporting = true
        } label: {
          Label("Open", systemImage: "folder")
        }
        .keyboardShortcut("o", modifiers: [.command])
        .disabled(model.isScanning)
        .help("Open audio files, a folder, or a CUE sheet")

        Button {
          Task { await model.previous() }
        } label: {
          Image(systemName: "backward.end.fill")
        }
        .buttonStyle(.plain)
        .disabled(model.snapshot.tracks.isEmpty)
        .help("Previous track")

        Button {
          Task { await model.togglePlayback() }
        } label: {
          Image(systemName: model.snapshot.isPlaying && !model.snapshot.isPaused
            ? "pause.fill"
            : "play.fill")
            .font(.title3)
            .frame(width: 30, height: 28)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: [])
        .disabled(model.snapshot.tracks.isEmpty)
        .help(model.snapshot.isPlaying && !model.snapshot.isPaused ? "Pause" : "Play")

        Button {
          Task { await model.next() }
        } label: {
          Image(systemName: "forward.end.fill")
        }
        .buttonStyle(.plain)
        .disabled(model.snapshot.tracks.isEmpty)
        .help("Next track")

        Button {
          Task { await model.stop() }
        } label: {
          Image(systemName: "stop.fill")
        }
        .buttonStyle(.plain)
        .disabled(!model.snapshot.isPlaying)
        .help("Stop")

        if model.isScanning {
          ProgressView()
            .controlSize(.small)
        }

        Spacer(minLength: 4)
        Toggle(
          "Hog",
          isOn: Binding(
            get: { model.hogDeviceEnabled },
            set: { enabled in
              Task { await model.setHogDeviceEnabled(enabled) }
            }
          )
        )
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .help("Take exclusive control of the selected output device during playback")
        outputDeviceMenu
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)

      Divider()

      Group {
        if model.snapshot.tracks.isEmpty {
          ContentUnavailableView(
            "No Audio Open",
            systemImage: "waveform",
            description: Text("Open an audio file or folder to start playback.")
          )
        } else {
          List {
            ForEach(model.snapshot.tracks.indices, id: \.self) { index in
              let track = model.snapshot.tracks[index]
              Button {
                Task { await model.playTrack(at: index) }
              } label: {
                HStack(spacing: 10) {
                  Image(
                    systemName: model.snapshot.currentIndex == index
                      ? "speaker.wave.2.fill"
                      : "music.note"
                  )
                    .foregroundStyle(model.snapshot.currentIndex == index ? Color.accentColor : Color.secondary)
                    .frame(width: 20)
                  VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                      .lineLimit(1)
                    Text(track.artist ?? track.url.lastPathComponent)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                  Spacer()
                  Text(formatTime(track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .listRowBackground(
                model.snapshot.currentIndex == index
                  ? Color.accentColor.opacity(0.12)
                  : Color.clear
              )
            }
          }
          .listStyle(.plain)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      Divider()

      PlaybackProgressView()
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .fileImporter(
      isPresented: Binding(
        get: { model.isImporting },
        set: { model.isImporting = $0 }
      ),
      allowedContentTypes: [.audio, .folder, UTType(filenameExtension: "cue") ?? .plainText],
      allowsMultipleSelection: true
    ) { result in
      switch result {
      case .success(let urls):
        Task { await model.open(paths: urls) }
      case .failure(let error):
        model.errorMessage = error.localizedDescription
      }
    }
    .alert(
      "Playback Error",
      isPresented: Binding(
        get: { model.errorMessage != nil },
        set: { if !$0 { model.errorMessage = nil } }
      )
    ) {
      Button("OK", role: .cancel) { model.errorMessage = nil }
    } message: {
      Text(model.errorMessage ?? "")
    }
  }

  private var outputDeviceMenu: some View {
    Menu {
      if model.outputDevices.isEmpty {
        Text("No output devices")
      } else {
        ForEach(model.outputDevices) { device in
          Button {
            Task { await model.selectOutputDevice(device) }
          } label: {
            if device.id == model.selectedOutputDeviceID {
              Label(device.name, systemImage: "checkmark")
            } else {
              Text(device.name)
            }
          }
        }
      }
    } label: {
      Label(selectedOutputDeviceName, systemImage: "hifispeaker")
        .font(.caption)
        .lineLimit(1)
    }
    .menuStyle(.borderlessButton)
    .frame(maxWidth: 190, alignment: .trailing)
    .help("Select output device")
  }

  private var selectedOutputDeviceName: String {
    model.outputDevices.first(where: { $0.id == model.selectedOutputDeviceID })?.name
      ?? "Output Device"
  }
}

private struct PlaybackProgressView: View {
  @Environment(PlayerViewModel.self) private var model
  @State private var isSeeking = false
  @State private var seekValue = 0.0

  var body: some View {
    let duration = model.snapshot.currentTrack?.duration ?? 0
    HStack(spacing: 10) {
      Text(formatTime(model.playbackPosition))
        .frame(width: 48, alignment: .trailing)
        .monospacedDigit()
      Slider(
        value: $seekValue,
        in: 0...max(duration, 0.01),
        onEditingChanged: { editing in
          isSeeking = editing
          if !editing {
            Task { await model.seek(to: seekValue) }
          }
        }
      )
      .disabled(model.snapshot.currentTrack == nil)
      Text(formatTime(model.snapshot.currentTrack?.duration ?? 0))
        .frame(width: 48, alignment: .leading)
        .monospacedDigit()
    }
    .font(.caption.monospacedDigit())
    .frame(height: 22)
    .onAppear {
      seekValue = model.playbackPosition
    }
    .onChange(of: model.playbackPosition) { _, position in
      if !isSeeking { seekValue = position }
    }
    .onChange(of: model.snapshot.currentTrack?.id) { _, _ in
      isSeeking = false
      seekValue = model.playbackPosition
    }
  }
}

private func formatTime(_ seconds: TimeInterval) -> String {
  let total = max(Int(seconds), 0)
  let remainder = String(total % 60)
  return "\(total / 60):\(String(repeating: "0", count: max(2 - remainder.count, 0)) + remainder)"
}
