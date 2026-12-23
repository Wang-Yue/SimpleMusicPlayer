import AVFoundation
import Foundation

public struct LibraryScanResult: Sendable {
  public let tracks: [AudioTrack]
  public let warnings: [String]
}

public enum MediaLibraryError: Error, LocalizedError {
  case cannotInspectPath(URL, Error)
  case unreadableCue(URL, Error)
  case invalidMetadata(URL)

  public var errorDescription: String? {
    switch self {
    case .cannotInspectPath(let url, let error):
      "Cannot inspect \(url.path): \(error.localizedDescription)"
    case .unreadableCue(let url, let error):
      "Cannot read CUE sheet \(url.path): \(error.localizedDescription)"
    case .invalidMetadata(let url):
      "Could not read valid audio metadata for \(url.lastPathComponent)."
    }
  }
}

public enum MediaLibrary {
  struct AudioMetadata: Sendable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: TimeInterval
    let sampleRate: Double
    let channels: Int
  }

  public static let supportedExtensions: Set<String> = [
    "3g2", "3gp", "3gp2", "3gpp", "aac", "ac3", "adts", "aif", "aiff",
    "aifc", "amr", "au", "awb", "caf", "caff", "ec3", "eac3", "fla",
    "flac", "latm", "loas", "m1a", "m2a", "m4a", "m4b", "m4p", "m4r",
    "mp1", "mp2", "mp3", "mp4", "mpa", "mpeg", "oga", "ogg", "opus",
    "sd2", "snd", "wav", "wave", "xhe",
  ]

  public static func supports(_ url: URL) -> Bool {
    supportedExtensions.contains(url.pathExtension.lowercased())
  }

  static func metadata(for url: URL) async throws -> AudioMetadata {
    let file = try AVAudioFile(forReading: url)
    let format = file.fileFormat
    let sampleRate = format.sampleRate
    let channels = Int(format.channelCount)
    let frames = file.length
    guard sampleRate.isFinite, sampleRate > 0, channels > 0, frames > 0 else {
      throw MediaLibraryError.invalidMetadata(url)
    }
    let duration = Double(frames) / sampleRate

    let asset = AVURLAsset(url: url)
    let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []
    let title = await stringTag(.commonIdentifierTitle, in: commonMetadata)
    let artist = await stringTag(.commonIdentifierArtist, in: commonMetadata)
    let album = await stringTag(.commonIdentifierAlbumName, in: commonMetadata)

    return AudioMetadata(
      title: title,
      artist: artist,
      album: album,
      duration: duration,
      sampleRate: sampleRate,
      channels: channels
    )
  }

  private static func stringTag(
    _ identifier: AVMetadataIdentifier,
    in items: [AVMetadataItem]
  ) async -> String? {
    guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first else {
      return nil
    }
    return try? await item.load(.stringValue)
  }

  public static func scan(
    paths: [URL]
  ) async throws -> LibraryScanResult {
    let files = try await Task.detached(priority: .utility) {
      try collectFiles(paths)
    }.value
    let cueURLs = files.filter { $0.pathExtension.lowercased() == "cue" }
    let mediaURLs = files.filter(supports)

    var cueTracks: [CueTrack] = []
    var cueSources = Set<URL>()
    var warnings: [String] = []
    for cueURL in cueURLs {
      do {
        let text = try readCueText(at: cueURL)
        let parsed = try CueSheet.parse(text, cueURL: cueURL)
        cueTracks.append(contentsOf: parsed)
        cueSources.formUnion(parsed.map(\.url))
      } catch {
        warnings.append("Skipping CUE \(cueURL.lastPathComponent): \(error.localizedDescription)")
      }
    }

    let candidates = Set(mediaURLs).union(cueSources).sorted { $0.path < $1.path }
    var metadataByURL: [URL: AudioMetadata] = [:]
    for url in candidates {
      guard supports(url) else {
        if cueSources.contains(url) {
          warnings.append("CUE references unsupported audio: \(url.lastPathComponent)")
        }
        continue
      }
      do {
        metadataByURL[url] = try await metadata(for: url)
      } catch {
        warnings.append("Skipping \(url.path): \(error.localizedDescription)")
      }
    }

    var tracks: [AudioTrack] = []
    for cueTrack in cueTracks {
      guard let metadata = metadataByURL[cueTrack.url] else {
        warnings.append("CUE track \(cueTrack.number) references missing audio: \(cueTrack.url.lastPathComponent)")
        continue
      }
      let end = min(cueTrack.endSeconds ?? metadata.duration, metadata.duration)
      guard cueTrack.startSeconds.isFinite,
        end.isFinite,
        cueTrack.startSeconds >= 0,
        cueTrack.startSeconds < end,
        cueTrack.startSeconds < metadata.duration
      else {
        warnings.append("CUE track \(cueTrack.number) has an invalid range in \(cueTrack.url.lastPathComponent).")
        continue
      }
      tracks.append(
        AudioTrack(
          url: cueTrack.url,
          title: cueTrack.title ?? "Track \(zeroPadded(cueTrack.number, width: 2))",
          artist: cueTrack.performer ?? metadata.artist,
          album: cueTrack.album ?? metadata.album ?? cueTrack.url.deletingPathExtension().lastPathComponent,
          startTime: cueTrack.startSeconds,
          duration: end - cueTrack.startSeconds,
          sampleRate: metadata.sampleRate,
          channels: metadata.channels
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
          channels: metadata.channels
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

  private static func readCueText(at url: URL) throws -> String {
    let data = try Data(contentsOf: url)
    let gb18030 = String.Encoding(
      rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
      )
    )
    let encodings: [String.Encoding] = [
      .utf8,
      .utf16,
      .shiftJIS,
      gb18030,
      .windowsCP1252,
      .isoLatin1,
    ]
    for encoding in encodings {
      if let text = String(data: data, encoding: encoding) {
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
      }
    }
    throw MediaLibraryError.unreadableCue(url, CocoaError(.fileReadInapplicableStringEncoding))
  }

  private static func zeroPadded(_ value: Int, width: Int) -> String {
    let text = String(value)
    return String(repeating: "0", count: max(width - text.count, 0)) + text
  }
}
