import CoreAudio
import Foundation
import os

private struct AudioFailure: Error {
  var code: OSStatus
}
private func check(_ result: OSStatus) throws {
  if result != noErr { throw AudioFailure(code: result) }
}
private func property<T>(
  _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T, pid: pid_t? = nil
) throws -> T {
  var address = AudioObjectPropertyAddress(
    mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
  var result = initial
  var count = UInt32(MemoryLayout<T>.size)
  try withUnsafeMutableBytes(of: &result) { buf in
    if var p = pid {
      try check(AudioObjectGetPropertyData(object, &address, 4, &p, &count, buf.baseAddress!))
    } else {
      try check(AudioObjectGetPropertyData(object, &address, 0, nil, &count, buf.baseAddress!))
    }
  }
  return result
}

final class AudioTap {
  private var tap: AudioObjectID = 0
  private var device: AudioObjectID = 0
  private var io: AudioDeviceIOProcID?
  private let queue = DispatchQueue(label: "local.hanjie.PulseBar.audio", qos: .userInteractive)
  private(set) var spectrum: Spectrum?
  private(set) var systemMix = false
  private var spatial: SpatialOutput?
  var isSpatial: Bool { spatial != nil }
  func setPaused(_ paused: Bool) { spatial?.setPaused(paused) }
  func refreshSpatialSelection() { spatial?.refreshSpatialSelection() }

  static func outputProcess(_ pid: pid_t) -> AudioObjectID? {
    guard pid > 0,
      let process = try? property(
        AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject,
        UInt32(0), pid: pid), process != 0,
      (try? property(process, kAudioProcessPropertyIsRunningOutput, UInt32(0))) == 1
    else { return nil }
    return process
  }

  private static func deviceString(_ id: AudioObjectID, _ key: AudioObjectPropertySelector) throws -> String {
    let value = try property(id, key, Optional<Unmanaged<CFString>>.none)
    guard let value else { throw SpatialError.headphones }
    return value.takeRetainedValue() as String
  }

  // AirPods Max 通过 USB-C 连接时，播放器的实际输出流和菜单栏所选设备可能不同。
  static func spatialRoute(for pid: pid_t) throws -> SpatialRoute {
    guard pid != getpid(), let process = outputProcess(pid) else { throw SpatialError.player }
    let output = try property(AudioObjectID(kAudioObjectSystemObject),
      kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
    let transport = try property(output, kAudioDevicePropertyTransportType, UInt32(0))
    let model = try? deviceString(output, kAudioDevicePropertyModelUID)
    guard transport == kAudioDeviceTransportTypeBluetooth ||
      transport == kAudioDeviceTransportTypeBluetoothLE ||
      (transport == kAudioDeviceTransportTypeUSB && model?.localizedCaseInsensitiveContains("AirPods") == true)
    else { throw SpatialError.headphones }
    let uid = try deviceString(output, kAudioDevicePropertyDeviceUID)
    let rate = try property(output, kAudioDevicePropertyNominalSampleRate, Float64(0))
    guard rate.isFinite, rate > 0 else { throw SpatialError.player }
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(process, &address, 0, nil, &size))
    guard size == MemoryLayout<AudioDeviceID>.size else { throw SpatialError.player }
    var actual = AudioDeviceID(0)
    try check(AudioObjectGetPropertyData(process, &address, 0, nil, &size, &actual))
    if actual == output { return SpatialRoute(process: process, source: uid, output: uid, rate: rate) }
    guard try property(actual, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeUSB,
      try deviceString(actual, kAudioDevicePropertyModelUID).localizedCaseInsensitiveContains("AirPods Max")
    else { throw SpatialError.player }
    return SpatialRoute(process: process, source: try deviceString(actual, kAudioDevicePropertyDeviceUID),
      output: uid, rate: rate)
  }

  func start(pid: pid_t, allowSystemMix: Bool, spatialFailure: (() -> Void)? = nil) throws -> Bool {
    stop()
    do {
      let description: CATapDescription
      var output: SpatialRoute?
      if spatialFailure != nil {
        let route = try Self.spatialRoute(for: pid)
        output = route
        description = CATapDescription(processes: [route.process], deviceUID: route.source, stream: 0)
        systemMix = false
      } else if let process = Self.outputProcess(pid) {
        description = CATapDescription(stereoMixdownOfProcesses: [process])
        systemMix = false
      } else {
        guard allowSystemMix else { return false }
        // 浏览器可能由独立的辅助进程输出音频。
        description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        systemMix = true
      }
      description.isPrivate = true
      description.name = "PulseBar"
      description.muteBehavior = output == nil ? .unmuted : .mutedWhenTapped
      try check(AudioHardwareCreateProcessTap(description, &tap))
      let fmt = try property(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
      guard fmt.mSampleRate > 0, fmt.mBitsPerChannel == 32,
        fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0
      else { throw AudioFailure(code: -1) }
      let analyzer = Spectrum(rate: fmt.mSampleRate)
      if let output, let spatialFailure {
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mChannelsPerFrame == 2,
          fmt.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
          abs(fmt.mSampleRate - output.rate) < 0.5 else { throw SpatialError.format }
        spatial = try SpatialOutput(
          rate: fmt.mSampleRate, device: output.output, analyzer: analyzer, fail: spatialFailure)
      }
      let audio = spatial?.audio
      let config: [String: Any] = [
        kAudioAggregateDeviceNameKey: "PulseBar",
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
          [
            kAudioSubTapUIDKey: description.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true,
          ] as [String: Any]
        ],
      ]
      try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device))
      try check(
        AudioDeviceCreateIOProcIDWithBlock(&io, device, queue) { _, input, _, _, _ in
          if let audio {
            audio.write(input)
            return
          }
          let b = input.pointee.mBuffers
          guard let data = b.mData, b.mNumberChannels > 0 else { return }
          let channels = Int(b.mNumberChannels)
          analyzer.push(
            data.assumingMemoryBound(to: Float.self), frames: Int(b.mDataByteSize) / 4 / channels,
            channels: channels)
        })
      if let spatial, let spatialFailure {
        spatial.prepare { [weak self, weak spatial] in
          // 准备期间可能切换了播放器、输出设备或关闭了转播。
          guard let self, let spatial, self.spatial === spatial else { return }
          let status = AudioDeviceStart(self.device, self.io)
          guard status == noErr else {
            log.error("Spatial tap start failed: \(status, privacy: .public)")
            spatialFailure()
            return
          }
          spatial.start()
        }
      } else {
        try check(AudioDeviceStart(device, io))
      }
      spectrum = analyzer
      return true
    } catch {
      stop()
      throw error
    }
  }
  func stop() {
    spatial?.stop()
    spatial = nil
    if let io {
      AudioDeviceStop(device, io)
      AudioDeviceDestroyIOProcID(device, io)
      self.io = nil
    }
    if device != 0 {
      AudioHardwareDestroyAggregateDevice(device)
      device = 0
    }
    if tap != 0 {
      AudioHardwareDestroyProcessTap(tap)
      tap = 0
    }
    spectrum = nil
  }
  deinit { stop() }
}
