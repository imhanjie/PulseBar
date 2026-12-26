# PulseBar

在 macOS 菜单栏看专辑封面和六根实时频谱柱，点一下就能暂停、切歌或跳回播放器。没有正在播放的曲目时，PulseBar 会自动隐藏，不占用 Dock。

**[下载最新版 DMG](https://github.com/imhanjie/PulseBar/releases/latest/download/PulseBar.dmg)** · [所有版本与校验文件](https://github.com/imhanjie/PulseBar/releases) · [空间音频](#空间音频)

支持 macOS 14.2 及以上版本，安装包同时包含 Apple 芯片和 Intel 架构。主要使用网易云音乐和 AirPods 测试。其他播放器能否显示曲目、控制播放或单独转播，取决于它们接入 macOS 媒体控制和音频输出的方式。

## 安装

1. 从 [GitHub Releases](https://github.com/imhanjie/PulseBar/releases/latest) 下载 `PulseBar.dmg`。需要校验时，同时下载同一版本的 `PulseBar.dmg.sha256`。
2. 双击打开 DMG，把 **PulseBar** 拖进 **Applications（应用程序）**，然后推出磁盘映像。更新前请先退出旧版。
3. 从「应用程序」打开 PulseBar。它没有主窗口，先在网易云音乐播放一首歌，就能在菜单栏看到封面和频谱。
4. 首次使用时按系统提示允许访问系统音频。频谱不动时，右键菜单栏胶囊，选择「音频权限设置…」，在「隐私与安全性 → 屏幕与系统音频录制」中允许 PulseBar，再按提示重启应用或选择「重新连接频谱」。

### 首次打开被拦截

GitHub 发布版使用临时签名，**未经 Apple 公证**。如果 macOS 提示无法验证开发者，请先确认安装包来源。你可以在「终端」中校验下载到默认「下载」目录的两个文件，结果应为 `PulseBar.dmg: OK`。

```sh
cd ~/Downloads && shasum -a 256 -c PulseBar.dmg.sha256
```

确认信任这个版本后，尝试打开一次，再到「系统设置 → 隐私与安全性」找到 PulseBar，点「仍要打开」。参见 [Apple 的打开说明](https://support.apple.com/zh-cn/102445)。

也可以在完成安装并确认来源和校验结果后，在「终端」执行以下命令。第一行仅移除这份 PulseBar 的下载隔离标记，第二行启动应用。

```sh
xattr -dr com.apple.quarantine "/Applications/PulseBar.app"
open "/Applications/PulseBar.app"
```

若校验失败、来源不明或系统提示含有恶意软件，请停止安装。无需关闭系统的 Gatekeeper。由于发布版使用临时签名，更新后 macOS 可能再次请求音频权限。

## 日常使用

- **左键单击胶囊**展开播放面板。点击封面或曲名回到播放器。
- **右键单击胶囊**查看频谱来源、重新连接音频、打开权限设置或退出。
- **暂停**时保留当前曲目。播放器退出或系统没有可用曲目时，胶囊会隐藏，并停止音频采集。下一次播放时自动恢复。

频谱颜色取自封面，柱高来自本机的音频分析。无法单独获取播放器音频时，频谱可能使用系统混音。PulseBar 不会保存或上传采集的音频。

## 空间音频

1. 将兼容的 AirPods Pro 或 AirPods Max 设为 Mac 的声音输出，在网易云音乐开始播放。
2. 点击菜单栏胶囊，打开面板底部的「空间音频」。
3. 展开 macOS 的耳机菜单，在「空间化立体声」中选择「固定」或「头部跟踪」。可用模式取决于设备和系统，[查看 Apple 的使用说明](https://support.apple.com/zh-cn/guide/airpods/dev00eb7e0a3/web)。

开关默认关闭，按播放器分别记忆。开启后，PulseBar 在本机转播当前播放器的双声道音频，由 macOS 完成空间化。频谱跟随播放时钟，转播本身有额外延迟，观看视频时可能出现音画不同步。只能取得系统混音时无法开启转播。关闭开关或退出 PulseBar 即可恢复原声。

如果网易云音乐在前台时耳机菜单显示「不可用」，尝试切换到其他应用，稍等一秒后重新打开耳机菜单。也可以右键胶囊选择「重新连接空间音频」。

## 开发与发版

使用 Xcode 27 或更新版本打开 `PulseBar.xcodeproj`，选择 PulseBar 和 My Mac，按 ⌘R 运行、⌘U 测试。也可以在项目根目录执行以下命令。

```sh
./script/build_and_run.sh
```

默认使用临时签名。需要在本机使用开发证书时，在仓库根目录新建已被 Git 忽略的 `Signing.local.xcconfig`，填入自己的团队 ID。

```xcconfig
CODE_SIGN_STYLE = Automatic
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

本地执行 `./script/build_dmg.sh v1.0.0` 会运行测试并在 `dist/` 生成临时签名的通用版 DMG 和 SHA-256 校验文件，不会发布或替换已安装的应用。

每次向 GitHub 推送新 tag，[发布工作流](.github/workflows/release.yml) 都会测试、打包并创建对应的 Release。推荐使用 `v主版本.次版本.修订号`。例如，提交并推送代码后发布下一个版本：

```sh
git tag -a v1.0.1 -m "Release v1.0.1"
git push origin v1.0.1
```

形如 `v1.1.0-beta.1` 的标签会生成预发布版。在 GitHub 网页发布 Release 时，工作流也会为该标签补充安装包。如果构建机分配失败，可以在 Actions → Release → Run workflow 中填写已有标签重试发布，无需删除或重打标签。留空只验证构建。

## 第三方组件

PulseBar 使用 [MediaRemote Adapter](Vendor/mediaremote-adapter/README.md) 读取播放信息和发送控制命令。它依赖 macOS 的私有 MediaRemote 接口，系统更新可能影响兼容性。组件的 [BSD 3-Clause 许可证](Vendor/mediaremote-adapter/LICENSE) 随应用分发。
