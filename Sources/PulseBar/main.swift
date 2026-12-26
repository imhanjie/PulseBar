import AppKit
import Combine
import CoreAudio
import SwiftUI
import os

final class App: NSObject, NSApplicationDelegate {
  private let player = Player()
  private var subscriptions = Set<AnyCancellable>()
  private let capture = AudioTap()
  private let pill = Pill()
  private let popover = PlayerWindow()
  private var item: NSStatusItem!
  private var timer: Timer?
  private var playingPID: Int32?
  private var currentBundle = ""
  private var requestedSpatial = false
  private var restoringAtLaunch = true
  private var spatialPaused = false
  private var menuRefresh: DispatchWorkItem?
  private var missingTrack: DispatchWorkItem?
  private var session = UUID()
  private let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
  private var sleeping = false
  private var pending: DispatchWorkItem?
  private var lastSignal = 0.0
  private var reporting = true
  private var frames = 0
  private var changes = 0
  private var previous = [Float]()
  private let audioHint = "未收到音频。请在“屏幕与系统音频录制”中允许 PulseBar 访问系统音频，然后重试。"

  func applicationDidFinishLaunching(_ notification: Notification) {
    // 开发脚本重启时也走正常退出流程，释放旧的静音采集和渲染器。
    // 空处理器在 exec 时恢复默认行为，避免子进程也忽略 SIGTERM。
    signal(SIGTERM, { _ in })
    termination.setEventHandler { NSApp.terminate(nil) }
    termination.resume()
    // 27.3 的状态按钮在指定长度两侧各加 1 pt，保持可点击区域和胶囊同宽。
    item = NSStatusBar.system.statusItem(withLength: Pill.size.width - 2)
    item.autosaveName = "PulseBar"
    item.isVisible = false
    guard let button = item.button else { return }
    pill.attach(to: button)
    button.target = self
    button.action = #selector(clicked)
    if #available(macOS 27, *) {
      // 展开期间由菜单栏保持系统高亮，箭头图层只负责绘制图标。
      item.expandedInterfaceDelegate = self
      button.sendAction(on: [.rightMouseUp])
    } else {
      button.sendAction(on: [.leftMouseDown, .rightMouseUp])
    }
    button.setAccessibilityLabel("PulseBar 播放控制")
    popover.onClose = { [weak self] in
      self?.pill.expanded = false
      if #available(macOS 27, *) { self?.item.expandedInterfaceSession?.cancel() }
    }
    player.changed = { [weak self] in self?.update() }
    player.retryAudio = { [weak self] in self?.manualReconnect() }
    player.$hint.sink { [weak self] _ in
      DispatchQueue.main.async { self?.popover.layout() }
    }.store(in: &subscriptions)
    var output = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &output, .main) {
      [weak self] _, _ in
      guard let self, !self.sleeping, self.player.spatialEnabled else { return }
      self.reconnect()
    }
    player.start()
    if CommandLine.arguments.contains("--verify-panel") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        self.clicked()
        // 在淡入动画结束后检查，避免等待期间点击其他窗口导致自检误判。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
          let size = self.popover.contentSize
          log.notice(
            "Panel visible: \(self.popover.isShown) size: \(Int(size.width),privacy:.public) x \(Int(size.height),privacy:.public)"
          )
          self.popover.close()
        }
      }
    }
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(playerTerminated(_:)),
      name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    center.addObserver(self, selector: #selector(playerLeftForeground(_:)),
      name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
    center.addObserver(
      self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    center.addObserver(
      self, selector: #selector(suspendCapture), name: NSWorkspace.willSleepNotification,
      object: nil)
  }

  @objc private func playerLeftForeground(_ notification: Notification) {
    guard capture.isSpatial,
      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      app.processIdentifier == playingPID || app.bundleIdentifier == currentBundle else { return }
    scheduleMenuRefresh()
  }

  private func scheduleMenuRefresh() {
    menuRefresh?.cancel()
    let id = session
    let task = DispatchWorkItem { [weak self] in
      guard let self, self.session == id, self.capture.isSpatial, !self.spatialPaused,
        let front = NSWorkspace.shared.frontmostApplication,
        front.processIdentifier != self.playingPID, front.bundleIdentifier != self.currentBundle
      else { return }
      self.capture.refreshSpatialSelection()
    }
    menuRefresh = task
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: task)
  }

  @objc private func playerTerminated(_ notification: Notification) {
    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    else { return }
    let isCurrent = player.track.belongsTo(processID: app.processIdentifier, bundleID: app.bundleIdentifier)
    guard isCurrent || playingPID == app.processIdentifier else { return }
    // 系统可能仍在发布刚退出的播放器的曲目，立即撤掉旧会话。
    if isCurrent { player.track = Track() }
    stopCapture()
    update(allowTrackGap: false)
  }

  private func update(allowTrackGap: Bool = true) {
    let t = player.track
    // 切歌时播放信息会短暂清空。仅在未发现新播放器时给旧会话一次宽限期。
    if allowTrackGap, capture.isSpatial, let playingPID,
      t.mayBeBetweenTracks(of: currentBundle, pid: playingPID) {
      guard missingTrack == nil else { return }
      let id = session
      let task = DispatchWorkItem { [weak self] in
        guard let self, self.session == id else { return }
        self.update(allowTrackGap: false)
      }
      missingTrack = task
      DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
      return
    }
    missingTrack?.cancel()
    missingTrack = nil
    guard player.shouldShow else {
      if playingPID != nil || capture.spectrum != nil { stopCapture() }
      currentBundle = ""
      popover.close()
      if item.isVisible {
        item.isVisible = false
        log.notice("Status item hidden: no active track")
      }
      pill.cover = nil
      return
    }
    updateCapture()
    if !item.isVisible {
      item.isVisible = true
      log.notice("Status item visible: active track")
    }
    pill.cover = t.art ?? t.app?.icon
    if popover.isShown { DispatchQueue.main.async { [weak self] in self?.popover.layout() } }
  }

  private func updateCapture() {
    guard !sleeping else { return }
    let t = player.track
    if currentBundle != t.bundle {
      stopCapture()
      currentBundle = t.bundle
      player.spatialHint = nil
    }
    // 保留 mutedWhenTapped，防止恢复播放时原声早于媒体状态通知到达耳机。
    if capture.isSpatial, player.spatialEnabled, playingPID == t.pid {
      let paused = !t.playing
      if spatialPaused != paused {
        spatialPaused = paused
        capture.setPaused(spatialPaused)
        lastSignal = ProcessInfo.processInfo.systemUptime
        // 暂停后让已经送进耳机的尾音播放完，再停止刷新频谱。
        if !spatialPaused { startClock() }
      }
      return
    }
    let pid = t.playing ? t.pid : nil
    let wantsSpatial = player.spatialEnabled && t.playing
    if player.spatialEnabled && !t.playing {
      player.spatialHint = "继续播放时自动启用"
    }
    guard pid != playingPID || wantsSpatial != requestedSpatial else { return }
    stopCapture()
    guard let pid else { return }
    requestedSpatial = wantsSpatial
    playingPID = pid
    let id = session
    let task = DispatchWorkItem { [weak self] in
      guard let self, self.session == id else { return }
      if self.restoringAtLaunch && wantsSpatial {
        self.begin(pid, spatial: false)
        self.restoreSpatial(pid, probe: SpatialRestore())
      } else {
        if self.player.track.playing { self.restoringAtLaunch = false }
        self.begin(pid, spatial: wantsSpatial)
      }
    }
    pending = task
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
  }
  private func restoreSpatial(_ pid: Int32, probe: SpatialRestore) {
    guard playingPID == pid, requestedSpatial, player.spatialEnabled, player.track.playing else { return }
    var probe = probe
    let route: SpatialRoute?
    do {
      route = try AudioTap.spatialRoute(for: pid)
    } catch SpatialError.headphones {
      // 默认输出变化通知会重新触发恢复。
      player.spatialHint = "等待 AirPods 连接，当前使用播放器原声。"
      return
    } catch {
      route = nil
    }
    if probe.ready(route, at: ProcessInfo.processInfo.systemUptime) {
      log.notice("Spatial route stable, restoring relay for PID \(pid, privacy: .public)")
      begin(pid, spatial: true)
      return
    }
    player.spatialHint = "正在等待播放器和耳机输出稳定。"
    let id = session
    let task = DispatchWorkItem { [weak self] in
      guard let self, self.session == id else { return }
      self.restoreSpatial(pid, probe: probe)
    }
    pending = task
    DispatchQueue.main.asyncAfter(deadline: .now() + (route == nil ? 1 : 0.32), execute: task)
  }

  private func begin(_ pid: Int32, spatial wantsSpatial: Bool) {
    guard playingPID == pid else { return }
    let id = session
    do {
      let onFailure: () -> Void = { [weak self] in
        guard let self, self.session == id else { return }
        self.disableSpatial("转播中断，已恢复播放器原声。")
      }
      do {
        guard try capture.start(pid: pid, allowSystemMix: player.track.playing,
          spatialFailure: wantsSpatial ? onFailure : nil) else {
          playingPID = nil
          return
        }
        if wantsSpatial {
          restoringAtLaunch = false
          player.spatialHint = "在 AirPods 菜单中选择“固定”或“头部追踪”"
        }
      } catch SpatialError.player where restoringAtLaunch && wantsSpatial {
        // 从原声采集切换到转播的间隙，播放器可能刚好暂停或更换了输出。
        reconnect()
        return
      } catch SpatialError.headphones {
        player.spatialHint = "等待 AirPods 连接，当前使用播放器原声。"
        _ = try capture.start(pid: pid, allowSystemMix: true)
      }
      player.mix = capture.systemMix
      log.notice(
        "Audio started. Mix: \(self.capture.systemMix) artwork: \(self.player.track.art != nil) height: \(self.item.button?.bounds.height ?? 0)"
      )
    } catch {
      log.error("Tap failed: \(String(describing:error),privacy:.public)")
      if wantsSpatial {
        disableSpatial("无法转播当前音轨，已恢复原声。请检查音频权限及耳机输出。")
        return
      }
      player.hint = audioHint
      return
    }
    startClock()
  }

  private func disableSpatial(_ message: String) {
    player.setSpatial(false)
    player.spatialHint = message
  }

  private func startClock() {
    timer?.invalidate()
    lastSignal = ProcessInfo.processInfo.systemUptime
    frames = 0
    changes = 0
    reporting = true
    let clock = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
    clock.tolerance = 0.003
    timer = clock
    RunLoop.main.add(clock, forMode: .common)
  }
  private func tick() {
    let now = ProcessInfo.processInfo.systemUptime
    guard let frame = capture.spectrum?.display(at: now) else { return }
    let levels = frame.levels
    if spatialPaused {
      // 播放时钟可能随设备断开而停止，避免空转。
      if frame.drained || now - lastSignal > 2 {
        timer?.invalidate()
        timer = nil
        pill.refresh(nil)
      } else {
        pill.refresh(levels)
      }
      return
    }
    if levels.contains(where: { $0 > 0.005 }) {
      lastSignal = now
      if player.hint == audioHint { player.hint = nil }
      if reporting {
        frames += 1
        if previous != levels { changes += 1 }
        previous = levels
        if frames == 150 {
          log.notice(
            "Spectrum verified. Updates in 150 signal frames: \(self.changes) draws without hover: \(self.pill.drawsWithoutHover) artwork: \(self.player.track.art != nil)"
          )
          reporting = false
        }
      }
    } else if player.track.playing && now - lastSignal > 8 && player.hint == nil {
      if capture.isSpatial && frames == 0 {
        disableSpatial("未收到音乐信号，已恢复播放器原声。")
        return
      }
      if !capture.isSpatial {
        player.hint = audioHint
        log.notice("No audio signal for 8 seconds")
      }
    }

    pill.refresh(levels)
  }
  @objc private func suspendCapture() {
    sleeping = true
    stopCapture()
  }
  @objc private func wake() {
    sleeping = false
    reconnect()
  }
  private func stopCapture() {
    session = UUID()
    menuRefresh?.cancel()
    menuRefresh = nil
    missingTrack?.cancel()
    missingTrack = nil
    pending?.cancel()
    pending = nil
    timer?.invalidate()
    timer = nil
    capture.stop()
    spatialPaused = false
    requestedSpatial = false
    playingPID = nil
    pill.refresh(nil)
    player.hint = nil
  }
  @objc private func manualReconnect() {
    restoringAtLaunch = false
    reconnect()
  }
  private func reconnect() {
    stopCapture()
    update()
  }
  @objc private func clicked() {
    guard item.isVisible, let button = item.button else { return }
    if popover.isShown {
      popover.close()
      return
    }
    if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.type == .rightMouseDown
      || NSEvent.pressedMouseButtons & 2 != 0
      || NSApp.currentEvent?.modifierFlags.contains(.control) == true
    {
      let menu = NSMenu()
      func row(_ title: String, _ action: Selector) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
      }
      row("打开播放器", #selector(openPlayer))
      if player.isPlaying {
        menu.addItem(.separator())
        menu.addItem(
          withTitle: player.mix ? "频谱来源 · 系统混音" : "频谱来源 · 当前播放器", action: nil, keyEquivalent: "")
        row(player.spatialEnabled ? "重新连接空间音频" : "重新连接频谱", #selector(manualReconnect))
      }
      row("音频权限设置…", #selector(privacy))
      row("菜单栏设置…", #selector(settings))
      menu.addItem(.separator())
      row("退出 PulseBar", #selector(quit))
      if #available(macOS 27, *) { item.expandedInterfaceSession?.cancel() }
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    } else {
      pill.expanded = true
      let content = Panel(
        player: player, signal: pill.signal, close: { [weak self] in self?.popover.close() })
      popover.show(content, at: button)
    }
  }
  @objc private func privacy() { openAudioSettings() }
  @objc private func settings() { openMenuSettings() }
  @objc private func openPlayer() { player.openPlayer() }
  @objc private func quit() { NSApp.terminate(nil) }
  func applicationWillTerminate(_ notification: Notification) {
    player.stop()
    stopCapture()
    log.notice("Playback session closed")
  }
}

@available(macOS 27, *)
extension App: NSStatusItemExpandedInterfaceDelegate {
  func statusItem(
    _ statusItem: NSStatusItem,
    didBegin session: NSStatusItemExpandedInterfaceSession
  ) {
    clicked()
  }
  func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
    popover.close()
  }
}

if CommandLine.arguments.dropFirst().first == "--refresh-spatial-selection" {
  SpatialOutput.refreshFromHelper()
  exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.run()
