import SwiftUI

private func clock(_ sec: Double) -> String {
  let s = Int(max(0, sec))
  if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
  return String(format: "%d:%02d", s / 60, s % 60)
}

struct Timeline: View {
  @ObservedObject var player: Player
  @State private var drag: Double?

  var body: some View {
    let duration = player.track.duration
    TimelineView(.periodic(from: .now, by: 0.25)) { context in
      let position = drag ?? player.track.position(at: context.date)
      HStack(spacing: 8) {
        Text(clock(position)).fixedSize()
        GeometryReader { g in
          let width = g.size.width
          let x = width * min(1, position / max(duration, 0.001))
          ZStack(alignment: .leading) {
            Color.white.opacity(0.10)
            Color.white.opacity(0.50).frame(width: x)
          }
          .frame(height: drag == nil ? 10 : 13)
          .clipShape(Capsule())
          .frame(maxHeight: .infinity)
          .contentShape(Rectangle())
          .gesture(
            DragGesture(minimumDistance: 0).onChanged {
              drag = duration * max(0, min(1, $0.location.x / max(1, width)))
            }.onEnded { _ in
              if let drag { player.seek(drag) }
              drag = nil
            }
          )
          .allowsHitTesting(player.track.enabled?.contains(24) ?? true)
          .accessibilityElement()
          .accessibilityLabel("音轨位置")
          .accessibilityValue(clock(position))
          .accessibilityAdjustableAction { direction in
            player.seek(max(0, min(duration, position + (direction == .increment ? 10 : -10))))
          }
        }.frame(height: 29)
        Text("−" + clock(duration - position)).fixedSize()
      }.font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(
        .white.opacity(0.55))
    }.onChange(of: player.track.title) { drag = nil }
  }
}

private struct Wave: View {
  @ObservedObject var signal: BarSignal
  var body: some View {
    Canvas { ctx, size in
      for (i, level) in signal.levels.enumerated() {
        let h = 2.4 + level * [17.5, 20, 23, 23, 21.5, 17.5][i]
        let bar = CGRect(x: 1.5 + CGFloat(i) * 3.9, y: (size.height - h) / 2, width: 2.4, height: h)
        ctx.fill(
          Path(roundedRect: bar, cornerRadius: 1.2),
          with: .color(Color(nsColor: signal.color(at: i))))
      }
    }.frame(width: 25, height: 26).accessibilityHidden(true)
  }
}

struct Panel: View {
  @ObservedObject var player: Player
  let signal: BarSignal
  var close: () -> Void
  private var track: Track { player.track }
  var body: some View {
    VStack(spacing: 0) {
      Button {
        close()
        player.openPlayer()
      } label: {
        HStack(spacing: 10) {
          ZStack {
            RoundedRectangle(cornerRadius: 12.5).fill(.white.opacity(0.09))
            if let art = track.art {
              Image(nsImage: art).resizable().scaledToFill()
            } else if let icon = track.app?.icon {
              Image(nsImage: icon).resizable().scaledToFit().padding(4)
            } else {
              Image(systemName: "music.note").font(.title)
            }
          }.frame(width: 55, height: 55).clipShape(
            RoundedRectangle(cornerRadius: 12.5, style: .continuous))
          VStack(alignment: .leading, spacing: 0) {
            Text(track.title.isEmpty ? (player.isPlaying ? "正在播放" : "未在播放") : track.title)
              .font(.system(size: 13, weight: .bold))
            Text(
              track.artist.isEmpty
                ? (track.app?.localizedName ?? "正在播放") : track.artist
            )
            .font(.system(size: 13, weight: .regular)).foregroundStyle(.white.opacity(0.55))
          }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
          Wave(signal: signal)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityIdentifier("openPlayer")
        .accessibilityHint("打开当前播放器")
      if track.duration > 0 { Timeline(player: player).padding(.top, 4) }
      HStack(spacing: 26.5) {
        transport(5, "backward.fill", "上一个", CGSize(width: 28.5, height: 16))
        let toggle = (track.enabled?.contains(2) ?? true) ? 2 : (player.isPlaying ? 1 : 0)
        transport(
          toggle, player.isPlaying ? "pause.fill" : "play.fill", player.isPlaying ? "暂停" : "播放",
          CGSize(width: player.isPlaying ? 21 : 24, height: 27))
        transport(4, "forward.fill", "下一个", CGSize(width: 28.5, height: 16))
      }.padding(.top, -2)
      if let hint = player.hint {
        VStack(spacing: 7) {
          Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
          HStack {
            Button("音频权限设置…") { openAudioSettings() }
            Button("重试") { player.retryAudio?() }
          }
        }
      }
      Divider().overlay(.white.opacity(0.09)).padding(.top, 4)
      Toggle(isOn: Binding(get: { player.spatialEnabled }, set: player.setSpatial)) {
        Text("空间音频")
          .font(.system(size: 13, weight: .medium))
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .toggleStyle(.switch).controlSize(.small)
      .accessibilityIdentifier("spatialAudio")
      .accessibilityHint(Text(player.spatialHint ?? ""))
      .disabled(track.bundle.isEmpty || track.pid <= 0)
      .padding(.top, 10).padding(.bottom, 5)
    }.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 7)
      .frame(width: 286).foregroundStyle(.white.opacity(0.85)).environment(\.colorScheme, .dark)
  }
  private func transport(_ cmd: Int, _ symbol: String, _ name: String, _ size: CGSize) -> some View
  {
    Button {
      player.send(["send", String(cmd)])
    } label: {
      Group {
        if symbol == "pause.fill" {
          Canvas { context, size in
            for x in [0.35, 12.35] {
              context.fill(
                Path(
                  roundedRect: CGRect(x: x, y: 0.5, width: 8.3, height: 27.25), cornerRadius: 2.1),
                with: .foreground)
            }
          }.frame(width: 21, height: 28)
        } else {
          Image(systemName: symbol).resizable().fontWeight(.bold).frame(
            width: size.width, height: size.height)
        }
      }
      .frame(width: 48.5, height: 49).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(name)
      .disabled(track.bundle.isEmpty || !(track.enabled?.contains(cmd) ?? true))
  }
}

func openAudioSettings() {
  NSWorkspace.shared.open(
    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
}
func openMenuSettings() {
  NSWorkspace.shared.open(
    URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!)
}
