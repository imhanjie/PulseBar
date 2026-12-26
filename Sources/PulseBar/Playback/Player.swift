import AppKit
import Combine
import os

let log = Logger(subsystem: "local.hanjie.PulseBar", category: "Playback")

struct Track {
  private var processBundle = ""
  private var parentBundle = ""
  var bundle: String { parentBundle.isEmpty ? processBundle : parentBundle }
  var pid: Int32 = 0
  var title = ""
  var artist = ""
  var art: NSImage?
  var playing = false
  var elapsed = 0.0
  var updated = Date()
  var rate = 1.0
  var duration = 0.0
  var enabled: Set<Int>?
  var app: NSRunningApplication? {
    if pid > 0, let process = NSRunningApplication(processIdentifier: pid),
      bundle.isEmpty || process.bundleIdentifier == bundle
    {
      return process
    }
    guard !bundle.isEmpty else { return nil }
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
  }
  var hasTrack: Bool {
    // 播放标记、进程或应用图标单独存在时，不代表有可控制的曲目。
    if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
    let hasArtist = !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return (hasArtist && art != nil) || (duration > 0 && (hasArtist || art != nil))
  }

  var hasLiveSource: Bool {
    // 不按 bundle 回退查找，避免退出后用新进程认领旧曲目。
    guard pid > 0 else { return false }
    if let process = NSRunningApplication(processIdentifier: pid) {
      return !process.isTerminated && (processBundle.isEmpty || process.bundleIdentifier == processBundle)
    }
    // 无独立应用登记的音频进程也可发布曲目。信号 0 只检查进程是否存在。
    guard kill(pid, 0) == 0 else { return false }
    return bundle.isEmpty || (!parentBundle.isEmpty && app != nil)
  }

  func belongsTo(processID: Int32, bundleID: String?) -> Bool {
    pid == processID || (!parentBundle.isEmpty && parentBundle != processBundle
      && parentBundle == bundleID)
  }

  func mayBeBetweenTracks(of bundleID: String, pid sourcePID: Int32) -> Bool {
    (pid == 0 || pid == sourcePID) && (bundle.isEmpty || bundle == bundleID)
      && (!hasTrack || pid == 0 || bundle.isEmpty)
  }
  var playerURL: URL? {
    if let url = app?.bundleURL, url.pathExtension == "app" { return url }
    guard !bundle.isEmpty else { return nil }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
  }
  func position(at date: Date) -> Double {
    let seconds = elapsed + (playing ? max(0, date.timeIntervalSince(updated)) * rate : 0)
    return max(0, min(duration, seconds))
  }
  mutating func apply(_ data: [String: Any], diff: Bool, now: Date = Date()) {
    let previous = self
    if !diff { self = Track() }
    if let value = data["bundleIdentifier"] {
      let next = value as? String ?? ""
      if next != processBundle { parentBundle = "" }
      processBundle = next
    }
    if let value = data["parentApplicationBundleIdentifier"] {
      parentBundle = value as? String ?? ""
    }
    if let value = data["processIdentifier"] { pid = (value as? NSNumber)?.int32Value ?? 0 }
    if let value = data["title"] { title = value as? String ?? "" }
    if let value = data["artist"] { artist = value as? String ?? "" }
    if let value = data["artworkData"] {
      art = (value as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
    }
    if let commands = data["supportedCommands"] as? [[String: Any]] {
      enabled = Set(
        commands.compactMap { ($0["enabled"] as? Bool) == true ? $0["id"] as? Int : nil })
    }
    if let d = data["durationMicros"] { duration = ((d as? NSNumber)?.doubleValue ?? 0) / 1e6 }
    if let value = data["playing"] { playing = value as? Bool ?? false }
    if let value = data["playbackRate"] as? Double, value > 0 { rate = value }
    if let value = data["elapsedTimeMicros"] {
      elapsed = ((value as? NSNumber)?.doubleValue ?? 0) / 1e6
      updated = now
    } else if previous.playing != playing || rate != previous.rate {
      elapsed = diff ? previous.position(at: now) : 0
      updated = now
    }
    if let t = (data["timestampEpochMicros"] as? NSNumber)?.doubleValue, t > 0 {
      updated = Date(timeIntervalSince1970: t / 1e6)
    }
  }
}

final class Player: ObservableObject {
  @Published var track = Track()
  @Published var hint: String?
  @Published var mix = false
  @Published var spatialHint: String?
  @Published private var spatialPlayers = Set(
    UserDefaults.standard.stringArray(forKey: "spatialPlayers") ?? [])
  var spatialEnabled: Bool { spatialPlayers.contains(track.bundle) }
  func setSpatial(_ enabled: Bool) {
    guard !track.bundle.isEmpty, enabled != spatialEnabled else { return }
    if enabled { spatialPlayers.insert(track.bundle) } else { spatialPlayers.remove(track.bundle) }
    UserDefaults.standard.set(spatialPlayers.sorted(), forKey: "spatialPlayers")
    spatialHint = nil
    retryAudio?()
  }
  var isPlaying: Bool { track.playing }
  var shouldShow: Bool { track.hasTrack && track.hasLiveSource }

  var changed: (() -> Void)?
  var retryAudio: (() -> Void)?
  private var stream: Process?
  private var closing = false
  private func command(_ args: [String]) throws -> Process {
    guard let script = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
      let framework = Bundle.main.privateFrameworksURL?.appendingPathComponent("MediaRemoteAdapter.framework"),
      FileManager.default.fileExists(atPath: framework.appendingPathComponent("MediaRemoteAdapter").path)
    else { throw CocoaError(.fileNoSuchFile) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    p.arguments = [script.path, framework.path] + args
    return p
  }
  func start() {
    let pipe = Pipe()
    do {
      let p = try command(["stream", "--micros", "--debounce=70", "--allow-missing-title"])
      p.standardOutput = pipe
      try p.run()
      stream = p
    } catch {
      log.error("Player connection failed: \(error.localizedDescription, privacy: .public)")
      hint = "无法连接系统播放器"
      return
    }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var buffer = Data()
      while true {
        let data = pipe.fileHandleForReading.availableData
        if data.isEmpty { break }
        buffer.append(data)
        while let lineEnd = buffer.firstIndex(of: 10) {
          let line = buffer[..<lineEnd]
          buffer.removeSubrange(...lineEnd)
          guard let item = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let payload = item["payload"] as? [String: Any]
          else { continue }
          let diff = item["diff"] as? Bool ?? false
          DispatchQueue.main.async { [weak self] in
            guard let self, !self.closing else { return }
            var next = self.track
            next.apply(payload, diff: diff)
            self.track = next
            self.changed?()
          }
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.closing else { return }
        self.track = Track()
        self.changed?()
        self.hint = "正在重新连接播放器…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
          guard let self, !self.closing else { return }
          self.hint = nil
          self.start()
        }
      }
    }
  }
  func stop() {
    closing = true
    if stream?.isRunning == true { stream?.terminate() }
  }
  func send(_ args: [String]) {
    do {
      let p = try command(args)
      p.terminationHandler = { [weak self] task in
        if task.terminationStatus != 0 {
          DispatchQueue.main.async { self?.hint = "播放器未接受操作" }
        }
      }
      try p.run()
    } catch { hint = "无法发送播放指令" }
  }
  func openPlayer() {
    guard let url = track.playerURL else {
      track.app?.activate(options: [])
      return
    }
    // 播放器关掉主窗口后仍可在后台播放，单独激活进程无法要求它重新打开窗口。
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
      if let error { log.error("Open player failed: \(error.localizedDescription)") }
    }
  }
  func seek(_ seconds: Double) {
    send(["seek", String(Int(seconds * 1e6))])
    track.elapsed = seconds
    track.updated = .now
  }
}
