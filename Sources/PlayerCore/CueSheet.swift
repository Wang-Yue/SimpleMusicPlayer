import Foundation

public struct CueTrack: Sendable, Equatable {
  public let number: Int
  public let url: URL
  public let title: String?
  public let performer: String?
  public let album: String?
  public let startSeconds: TimeInterval
  public let endSeconds: TimeInterval?
}

public enum CueSheetError: Error, LocalizedError, Equatable {
  case missingFile(line: Int)
  case malformedTrack(line: Int)
  case malformedIndex(line: Int)
  case invalidTimestamp(line: Int)
  case missingTrackIndex(number: Int)

  public var errorDescription: String? {
    switch self {
    case .missingFile(let line):
      "CUE line \(line): TRACK appears before FILE."
    case .malformedTrack(let line):
      "CUE line \(line): malformed TRACK declaration."
    case .malformedIndex(let line):
      "CUE line \(line): malformed INDEX declaration."
    case .invalidTimestamp(let line):
      "CUE line \(line): invalid INDEX 01 timestamp."
    case .missingTrackIndex(let number):
      "CUE track \(number) has no INDEX 01."
    }
  }
}

public enum CueSheet {
  private struct Entry {
    var number: Int
    var url: URL
    var title: String?
    var performer: String?
    var isAudio: Bool
    var startSeconds: TimeInterval?
  }

  public static func parse(_ text: String, cueURL: URL) throws -> [CueTrack] {
    var entries: [Entry] = []
    var currentFile: URL?
    var albumPerformer: String?
    var albumTitle: String?
    var currentEntryIndex: Int?

    for (offset, rawLine) in text.split(whereSeparator: \.isNewline).enumerated() {
      let lineNumber = offset + 1
      let tokens = tokenize(String(rawLine))
      guard let command = tokens.first?.uppercased() else { continue }
      let arguments = Array(tokens.dropFirst())

      switch command {
      case "FILE":
        guard let filename = arguments.first else {
          throw CueSheetError.missingFile(line: lineNumber)
        }
        currentFile = URL(
          fileURLWithPath: filename,
          relativeTo: cueURL.deletingLastPathComponent()
        ).standardizedFileURL
        currentEntryIndex = nil
      case "TRACK":
        guard arguments.count >= 2,
          let number = Int(arguments[0]), number > 0,
          let file = currentFile
        else {
          throw CueSheetError.malformedTrack(line: lineNumber)
        }
        entries.append(
          Entry(
            number: number,
            url: file,
            title: nil,
            performer: albumPerformer,
            isAudio: arguments[1].uppercased() == "AUDIO",
            startSeconds: nil
          ))
        currentEntryIndex = entries.indices.last
      case "TITLE":
        guard let value = arguments.first else { continue }
        if let index = currentEntryIndex {
          entries[index].title = value
        } else {
          albumTitle = value
        }
      case "PERFORMER":
        guard let value = arguments.first else { continue }
        if let index = currentEntryIndex {
          entries[index].performer = value
        } else {
          albumPerformer = value
        }
      case "INDEX":
        guard arguments.count >= 2, arguments[0] == "01" else { continue }
        guard let index = currentEntryIndex else {
          throw CueSheetError.malformedIndex(line: lineNumber)
        }
        guard let seconds = timestamp(arguments[1]) else {
          throw CueSheetError.invalidTimestamp(line: lineNumber)
        }
        entries[index].startSeconds = seconds
      default:
        continue
      }
    }

    var tracks: [CueTrack] = []
    for index in entries.indices {
      let entry = entries[index]
      guard let startSeconds = entry.startSeconds else {
        throw CueSheetError.missingTrackIndex(number: entry.number)
      }
      guard entry.isAudio else { continue }
      tracks.append(CueTrack(
        number: entry.number,
        url: entry.url,
        title: entry.title,
        performer: entry.performer,
        album: albumTitle,
        startSeconds: startSeconds,
        endSeconds: nextStart(after: index, in: entries)
      ))
    }
    return tracks
  }

  private static func nextStart(after index: Int, in entries: [Entry]) -> TimeInterval? {
    let entry = entries[index]
    guard index + 1 < entries.endIndex else { return nil }
    for next in entries[(index + 1)...] where next.url == entry.url {
      return next.startSeconds
    }
    return nil
  }

  private static func timestamp(_ value: String) -> TimeInterval? {
    let components = value.split(separator: ":")
    guard components.count == 3,
      let minutes = Int(components[0]),
      let seconds = Int(components[1]),
      let frames = Int(components[2]),
      minutes >= 0, (0..<60).contains(seconds), (0..<75).contains(frames)
    else {
      return nil
    }
    return TimeInterval(minutes * 60 + seconds) + TimeInterval(frames) / 75
  }

  private static func tokenize(_ line: String) -> [String] {
    var tokens: [String] = []
    var token = ""
    var insideQuotes = false

    for character in line {
      if character == "\"" {
        insideQuotes.toggle()
      } else if character.isWhitespace && !insideQuotes {
        if !token.isEmpty {
          tokens.append(token)
          token = ""
        }
      } else {
        token.append(character)
      }
    }
    if !token.isEmpty {
      tokens.append(token)
    }
    return tokens
  }
}
