import AppKit
import XCTest

final class PlaybackTests: XCTestCase {
  func testTrackGapDoesNotKeepRelayForAnotherPlayer() {
    var track = Track()
    XCTAssertTrue(track.mayBeBetweenTracks(of: "music", pid: 7))
    track.apply(["bundleIdentifier": "music", "processIdentifier": 7], diff: false)
    XCTAssertTrue(track.mayBeBetweenTracks(of: "music", pid: 7))
    XCTAssertFalse(track.mayBeBetweenTracks(of: "music", pid: 8))
    XCTAssertFalse(track.mayBeBetweenTracks(of: "other", pid: 7))
    track.apply(["title": "A", "playing": false], diff: true)
    XCTAssertFalse(track.mayBeBetweenTracks(of: "music", pid: 7))
  }

  func testPausePreservesInterpolatedPosition() {
    let start = Date(timeIntervalSince1970: 100)
    var track = Track()
    track.apply([
      "title": "A", "playing": true, "playbackRate": 1.5,
      "elapsedTimeMicros": 2_000_000, "durationMicros": 10_000_000,
      "timestampEpochMicros": 100_000_000,
    ], diff: false, now: start.addingTimeInterval(1))
    XCTAssertEqual(track.position(at: start.addingTimeInterval(8)), 10)
    track.apply(["playing": false], diff: true, now: start.addingTimeInterval(2))
    XCTAssertEqual(track.position(at: start.addingTimeInterval(8)), 5)
    XCTAssertEqual(track.title, "A")
  }

  func testSwitchingPlayersClearsPreviousMetadata() {
    var track = Track()
    track.apply([
      "bundleIdentifier": "test.helper", "parentApplicationBundleIdentifier": "test.browser",
      "title": "A", "supportedCommands": [["id": 2, "enabled": true], ["id": 4, "enabled": false]],
    ], diff: false)
    XCTAssertEqual(track.bundle, "test.browser")
    XCTAssertEqual(track.enabled, [2])
    track.apply(["bundleIdentifier": "test.player", "title": NSNull()], diff: true)
    XCTAssertEqual(track.bundle, "test.player")
    XCTAssertFalse(track.hasTrack)
    track.apply([:], diff: false)
    XCTAssertTrue(track.bundle.isEmpty)
    XCTAssertNil(track.enabled)
  }

  func testNoTrackHidesEvenIfPlayingOrArtworkRemains() {
    let player = Player()
    player.track.pid = getpid()
    player.track.playing = true
    player.track.title = "  "
    player.track.art = NSImage(size: NSSize(width: 1, height: 1))
    XCTAssertFalse(player.shouldShow)
    player.track.title = "Track"
    XCTAssertTrue(player.shouldShow)
    player.track.playing = false
    XCTAssertTrue(player.shouldShow)
    player.track.apply(["title": NSNull()], diff: true)
    XCTAssertFalse(player.shouldShow)
  }

  func testStaleMetadataAndReusedProcessIDStayHidden() {
    let player = Player()
    player.track.title = "Old track"
    player.track.playing = true
    XCTAssertFalse(player.shouldShow)
    player.track.pid = Int32.max
    XCTAssertFalse(player.shouldShow)
    player.track.apply(["processIdentifier": getpid(), "bundleIdentifier": "test.unrelated"],
      diff: true)
    XCTAssertFalse(player.shouldShow)
  }

  func testPlayerTerminationMatchesSourceOrParentOnly() {
    var t = Track()
    t.apply(["bundleIdentifier": "music.helper", "parentApplicationBundleIdentifier": "music",
      "processIdentifier": 23, "title": "Song"], diff: false)
    XCTAssertTrue(t.belongsTo(processID: 23, bundleID: nil))
    XCTAssertTrue(t.belongsTo(processID: 17, bundleID: "music"))
    XCTAssertFalse(t.belongsTo(processID: 17, bundleID: "other"))
    t.apply(["bundleIdentifier": "other", "processIdentifier": 24, "title": "Next"], diff: false)
    XCTAssertFalse(t.belongsTo(processID: 23, bundleID: "music.helper"))
    XCTAssertTrue(t.hasTrack)
  }

  func testMetadataWithoutTitleStillIdentifiesATrack() {
    var t = Track()
    t.artist = "Artist"
    t.duration = 210
    XCTAssertTrue(t.hasTrack)
    t.apply([:], diff: false)
    XCTAssertFalse(t.hasTrack)
  }

  func testSixFrequencyBandsAndSilence() {
    let rate = 48_000.0
    for (index, frequency) in [70.0, 200, 500, 1100, 3000, 8000].enumerated() {
      let spectrum = Spectrum(rate: rate)
      let samples = (0..<2048).map { Float(0.2 * sin(2 * .pi * frequency * Double($0) / rate)) }
      spectrum.push(samples, frames: samples.count, channels: 1)
      let levels = spectrum.read()
      XCTAssertEqual(levels.count, 6)
      XCTAssertGreaterThan(levels[index], 0)
      XCTAssertEqual(levels.firstIndex(of: levels.max()!), index)
      spectrum.push([Float](repeating: 0, count: 4096), frames: 2048, channels: 2)
      XCTAssertEqual(spectrum.read(), [Float](repeating: 0, count: 6))
    }
  }
}
