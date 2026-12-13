import Foundation

public struct LibraryScanResult: Sendable {
  public let tracks: [AudioTrack]
  public let warnings: [String]
}

public enum MediaLibraryError: Error, LocalizedError {
  case cannotInspectPath(URL, Error)
  case unreadableCue(URL, Error)
  case missingCueAudio(URL)
  case unreadableCueAudio(URL, Error)
  case invalidCueRange(URL, Int)

  public var errorDescription: String? {
    switch self {
    case .cannotInspectPath(let url, let error):
      "Cannot inspect \(url.path): \(error.localizedDescription)"
    case .unreadableCue(let url, let error):
      "Cannot read CUE sheet \(url.path): \(error.localizedDescription)"
    case .missingCueAudio(let url):
      "CUE sheet references missing audio: \(url.path)"
    case .unreadableCueAudio(let url, let error):
      "Cannot inspect audio referenced by CUE \(url.path): \(error.localizedDescription)"
    case .invalidCueRange(let url, let number):
      "CUE track \(number) has an invalid range in \(url.lastPathComponent)."
    }
  }
}

public enum MediaLibrary {
  public static func scan(
    paths: [URL]
  ) async throws -> LibraryScanResult {
    let files = try await Task.detached(priority: .utility) {
      try collectFiles(paths)
    }.value
    let cueURLs = files.filter { $0.pathExtension.lowercased() == "cue" }
    let mediaURLs = files.filter(AudioToolboxDecoder.supports)

    var cueTracks: [CueTrack] = []
    var cueSources = Set<URL>()
    for cueURL in cueURLs {
      do {
        let text = try String(contentsOf: cueURL, encoding: .utf8)
        let parsed = try CueSheet.parse(text, cueURL: cueURL)
        cueTracks.append(contentsOf: parsed)
        cueSources.formUnion(parsed.map(\.url))
      } catch {
        throw MediaLibraryError.unreadableCue(cueURL, error)
      }
    }

    let candidates = Set(mediaURLs).union(cueSources).sorted { $0.path < $1.path }
    var metadataByURL: [URL: AudioFileMetadata] = [:]
    var warnings: [String] = []
    for url in candidates {
      guard AudioToolboxDecoder.supports(url) else {
        if cueSources.contains(url) {
          throw MediaLibraryError.missingCueAudio(url)
        }
        continue
      }
      do {
        metadataByURL[url] = try await Task.detached {
          try AudioToolboxDecoder.metadata(for: url)
        }.value
      } catch {
        if cueSources.contains(url) {
          throw MediaLibraryError.unreadableCueAudio(url, error)
        }
        warnings.append("Skipping \(url.path): \(error.localizedDescription)")
      }
    }

    var tracks: [AudioTrack] = []
    for cueTrack in cueTracks {
      guard let metadata = metadataByURL[cueTrack.url] else {
        throw MediaLibraryError.missingCueAudio(cueTrack.url)
      }
      let end = min(cueTrack.endSeconds ?? metadata.duration, metadata.duration)
      guard cueTrack.startSeconds.isFinite,
        end.isFinite,
        cueTrack.startSeconds >= 0,
        cueTrack.startSeconds < end,
        cueTrack.startSeconds < metadata.duration
      else {
        throw MediaLibraryError.invalidCueRange(cueTrack.url, cueTrack.number)
      }
      tracks.append(
        AudioTrack(
          url: cueTrack.url,
          title: cueTrack.title ?? "Track \(zeroPadded(cueTrack.number, width: 2))",
          artist: cueTrack.performer ?? metadata.artist,
          album: metadata.album ?? cueTrack.url.deletingPathExtension().lastPathComponent,
          startTime: cueTrack.startSeconds,
          duration: end - cueTrack.startSeconds,
          sampleRate: metadata.sampleRate,
          channels: metadata.channels,
          channelLabels: metadata.channelLabels
        ))
    }

    for url in mediaURLs where !cueSources.contains(url) {
      guard let metadata = metadataByURL[url] else { continue }
      tracks.append(
        AudioTrack(
          url: url,
          title: metadata.title ?? url.deletingPathExtension().lastPathComponent,
          artist: metadata.artist,
          album: metadata.album,
          duration: metadata.duration,
          sampleRate: metadata.sampleRate,
          channels: metadata.channels,
          channelLabels: metadata.channelLabels
        ))
    }

    return LibraryScanResult(tracks: tracks, warnings: warnings.sorted())
  }

  private static func collectFiles(_ paths: [URL]) throws -> [URL] {
    var files: [URL] = []
    for input in paths {
      let attributes: [FileAttributeKey: Any]
      do {
        attributes = try FileManager.default.attributesOfItem(atPath: input.path)
      } catch {
        throw MediaLibraryError.cannotInspectPath(input, error)
      }

      if attributes[.type] as? FileAttributeType == .typeDirectory {
        let enumerator = FileManager.default.enumerator(
          at: input,
          includingPropertiesForKeys: [.isRegularFileKey],
          options: [.skipsHiddenFiles]
        )
        while let url = enumerator?.nextObject() as? URL {
          files.append(url.standardizedFileURL)
        }
      } else {
        files.append(input.standardizedFileURL)
      }
    }
    return Array(Set(files)).sorted { $0.path < $1.path }
  }

  private static func zeroPadded(_ value: Int, width: Int) -> String {
    let text = String(value)
    return String(repeating: "0", count: max(width - text.count, 0)) + text
  }
}
