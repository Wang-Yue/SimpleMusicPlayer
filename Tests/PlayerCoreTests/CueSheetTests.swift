import Foundation
import Testing
@testable import PlayerCore

@Suite struct CueSheetTests {
  @Test func parsesTrackTimesAndPerTrackMetadata() throws {
    let cueURL = URL(fileURLWithPath: "/music/album.cue")
    let text = """
      PERFORMER "The Example"
      TITLE "An Album"
      FILE "disc one.flac" WAVE
        TRACK 01 AUDIO
          TITLE "First Song"
          INDEX 01 00:00:00
        TRACK 02 AUDIO
          TITLE "Second Song"
          INDEX 01 03:12:37
      """

    let tracks = try CueSheet.parse(text, cueURL: cueURL)

    #expect(tracks.count == 2)
    #expect(tracks[0].url.path == "/music/disc one.flac")
    #expect(tracks[0].title == "First Song")
    #expect(tracks[0].performer == "The Example")
    #expect(tracks[0].album == "An Album")
    #expect(tracks[0].startSeconds == 0)
    #expect(tracks[0].endSeconds == 192 + 37.0 / 75.0)
    #expect(tracks[1].endSeconds == nil)
  }

  @Test func ignoresDataTracksButUsesTheirIndexAsAudioBoundary() throws {
    let cueURL = URL(fileURLWithPath: "/music/disc.cue")
    let text = """
      FILE "disc.flac" WAVE
        TRACK 01 AUDIO
          INDEX 01 00:00:00
        TRACK 02 MODE1/2352
          INDEX 01 04:00:00
      """

    let tracks = try CueSheet.parse(text, cueURL: cueURL)

    #expect(tracks.count == 1)
    #expect(tracks[0].endSeconds == 240)
  }

  @Test func rejectsInvalidCueFrames() {
    let cueURL = URL(fileURLWithPath: "/music/disc.cue")
    let text = """
      FILE "disc.flac" WAVE
        TRACK 01 AUDIO
          INDEX 01 00:00:75
      """

    #expect(throws: CueSheetError.invalidTimestamp(line: 3)) {
      try CueSheet.parse(text, cueURL: cueURL)
    }
  }
}
