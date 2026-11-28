# 技术说明

项目主要面向「没有内置屏的 Mac 主机（Mac mini / Mac Studio / Mac Pro）+ 第三方外接显示器」这个组合，因此亮度与显示器音量都走显示器的 DDC/CI 通道，而不是系统面向内置屏的私有 API。

README 里讲的是「能做什么」，这里记录「怎么做的」和背后的取舍，方便贡献者上手，也方便遇到奇怪问题时定位。

## 架构一览

| 模块 | 技术 | 说明 |
|---|---|---|
| 亮度 | IOKit `IOAVService` + DDC/CI | 直连显示器 I2C，一次写入约 2.7 ms |
| 显示器音量 | DDC/CI VCP `0x62` | 显示器自带音箱的音量 |
| 系统音量 | CoreAudio `'vmvc'` / `'mute'` | 读写默认输出设备的虚拟主音量 |
| 快捷键 | Carbon `RegisterEventHotKey` | 系统级注册，不需要 TCC 授权 |
| 代理读取 | SystemConfiguration `SCDynamicStoreCopyProxies` | 进程内读取，约 1 ms |
| 代理写入 | `networksetup` 子进程 | admin 组预授权，不弹窗；单次约 75 ms |
| HUD | `NSPanel`（`.nonactivatingPanel`） | 不抢焦点，跨 Space 显示 |

## 目录结构

```
Sources/
  main.swift              程序入口，创建 NSApplication
  MenuBarController.swift 状态栏项、菜单与动作分发
  Hotkeys.swift           键码、修饰键与配置文件模型
  HotkeyManager.swift     Carbon 热键注册与回调
  DDC.swift               IOAVService + DDC/CI 读写显示器
  Audio.swift             CoreAudio 系统音量与静音
  Proxy.swift             系统代理读取与切换
  HUD.swift               屏幕下方的浮动提示面板
  Log.swift               LUMEN_DEBUG=1 时启用的文件日志
  MenuBarVeil.swift       全屏播放时隐藏菜单栏：全屏判定、播放判定、偏好借用与恢复
tools/
  make-icons.swift        生成应用图标与菜单栏图标
  preview-icons.swift     生成图标对比预览图
build.sh                  构建 app bundle 并做 ad-hoc 签名
make-dmg.sh               构建并打包成可发布的 dmg
.github/workflows/        build.yml（编译校验）、release.yml（打 dmg + 发布）
icons/                    构建用的图标资源（由 tools/make-icons.swift 生成）
docs/
  technical-notes.md      实现细节与设计取舍
  images/                 README 用到的截图与渲染图
```

## 设计取舍

**为什么亮度不用 `DisplayServices`**：那套私有 API 面向内置屏。在没有内置屏的 Mac 上实测返回 `kIOReturnUnsupported`，只能走 DDC。

**为什么快捷键不用 `CGEventTap`**：`CGEventTap` 需要辅助功能授权，会弹窗。Carbon 的 `RegisterEventHotKey` 在注册热键这条路径上不需要授权。

**为什么用 ⇧ 作为默认修饰键**：`⌘F5` 是旁白开关，`⌥⌘F5` 是辅助功能快捷键，`⌥⌘F8` 是缩放。⇧F1–⇧F12 在 macOS 上没有默认绑定，既不与系统快捷键竞争，也不会挤占旁白用户的组合键。

**为什么代理写入不用进程内 API**：`SCPreferencesPathSetValue` 看起来能改，但 `SCPreferencesCommitChanges` 在非 root 进程里会静默失败（代理状态不变），所以只能交给 `networksetup`。而 `system.preferences.network` 这条授权规则对 admin 组成员是预授权的，子进程方式反而不弹窗。

**为什么代理三项一起切**：只开一半协议会让部分流量绕过代理，故障现象很难排查，所以 HTTP / HTTPS / SOCKS 作为一个整体开关。

**为什么显示器要支持重连**：初始化可能在显示器就绪之前跑（登录时、唤醒瞬间、刚插上线）。早期版本在探测失败后把可用状态固定为 false，亮度会一直失效到重启；现在每个入口都会先尝试重连，失败才放弃。

**为什么连接要被主动作废，而不是复用一次成功打开的句柄**：`IOAVService` 只在那条 DP 链路存活期间有效。显示器睡眠、唤醒、链路重训练都会让旧句柄作废，而它往往**不报错**——`IOAVServiceWriteI2C` 照样返回 0，显示器却什么都没收到，表现就是「HUD 动了，亮度没变」。所以：

- `NSApplication.didChangeScreenParametersNotification`、`NSWorkspace.screensDidWakeNotification`、`NSWorkspace.didWakeNotification` 触发时走 `invalidate(reason:)`，直接丢弃句柄重开，不再只是重读数值
- 写入失败会重开一次重试；再失败就把连接标记为不可用，留给下一次调用重新 `open()`
- 写入不再立即读回（会拖慢拖拽），而是 150ms 后在同一个串行队列上异步校验一次：显示器读数与期望值相差超过满量程 2% 就判定句柄失效，重开并补写一次
- 快捷键动作拿不到结果时，HUD 显示「显示器未连接 · 无 DDC 响应」，而不是继续弹亮度条

**为什么要逐字节校验 DDC 回复**：`IOAVServiceReadI2C` 返回 0 只代表「传输完成」，不代表内容是有效值。显示器刚唤醒时会返回垃圾帧，实测出现过 `max = 53412`（正常为 100）。旧代码只检查 `max > 0` 就接受，于是亮度缩放基准被永久污染：之后每次写入都发 `0.5 × 53412 = 26706`，显示器忽略这个越界值，UI 却照常动画。现在 `readVCPRaw` 会检查回复操作码 `0x02`、显示器结果码 `0x00`、校验和（前十字节异或后再异或主机地址 `0x50`），并要求 `max ≤ 10000` 且 `current ≤ max`，任何一项不过就当作没读到。

**为什么失败要有日志**：DDC 的错误只是一个 IOReturn 码，系统日志里查不到 app 的视角。`LUMEN_DEBUG=1` 时会往 `~/Library/Application Support/Lumen/debug.log` 记录 `open` / `writeVCP` / `readVCP` 的返回码和每次重连、校验的判定结果；不设置时完全不写文件。

**为什么 HUD 用非激活面板**：`NSPanel` + `.nonactivatingPanel` 不会抢走当前窗口的键盘焦点，调亮度时不会打断正在输入的内容。

**为什么全屏隐藏菜单栏要改系统偏好**：AppKit 没有提供「由某个 app 自己隐藏菜单栏」的 API，也没有「只在这个窗口藏、别的窗口不藏」这种粒度。系统里唯一的开关就是设置里的「自动隐藏菜单栏」（`NSGlobalDomain · _HIHideMenuBar`），所以做法只能是：判定成立时借用它，结束后把用户原本的值放回去。

顺带一个容易踩的坑：老版 macOS 用 `AppleMenuBarVisibleInFullscreen` 控制「全屏空间里是否显示菜单栏」，但新系统上这个键写进去后 `NSScreen.visibleFrame` 不变，行为上已经不生效；而 `_HIHideMenuBar` 写进去会立刻影响当前已经在屏幕上的 Space。所以代码只操作后者。

**为什么要同时用 Space 类型和窗口几何两种判断**：两种「全屏」在窗口列表里长得完全不一样。原生全屏 Space（⌃⌘F）里窗口会被塞到菜单栏下方，`2560×1296 @ y=144`，永远不等于屏幕矩形；而网页播放器自己的全屏按钮不新建 Space，只是把窗口改成 `2560×1440 @ y=0` 盖住整块屏。只看其中一种就会漏掉另一种。原生全屏用 `SkyLight` 的 `CGSCopyManagedDisplaySpaces` 读 `Current Space` 的 `type == 4`；播放器伪全屏用 `CGWindowListCopyWindowInfo` 比四边坐标（最大化窗口停在菜单栏下方，`minY` 对不上，因此不会被误判）。

**为什么要额外要求「真的在播放」**：只看「全屏」会误伤文档、游戏、演示文稿。播放状态读的是各进程自己发布的电源断言（`IOPMCopyAssertionsByProcess`）：Chromium 系是 `Playing audio` / `Video Wake Lock`，WebKit 是 `HTMLMediaElement playback`，IINA/mpv 是 `playback is in progress`。断言归属按进程 bundle 判定，WebKit helper 之类子进程也算给前台 app。三个条件（全屏 + 在播 + 开关打开）缺一个就不动作，拿不准时一律偏向「显示菜单栏」。

**为什么恢复要记基线**：写偏好那一刻并不知道用户原来的值，而且可能写完就被 kill。所以第一次写之前把原值（包括「本来就没这个键」）存进 `UserDefaults`，并置一个 `managed` 标记；正常退出、关掉开关、以及下次启动的最开头都会据此恢复。没记录的键在恢复时是删掉而不是编一个值——宁可交还给系统默认。

## 配置文件

路径：`~/Library/Application Support/Lumen/config.json`（首次启动时自动生成，菜单里「快捷键 → 打开配置文件…」可直接定位）。

```json
{
  "bindings": {
    "brightnessUp":   { "key": 120, "modifiers": 512 },
    "brightnessDown": { "key": 122, "modifiers": 512 },
    "volumeDown":     { "key": 96,  "modifiers": 512 },
    "volumeUp":       { "key": 97,  "modifiers": 512 },
    "toggleMute":     { "key": 118, "modifiers": 512 },
    "openPanel":      { "key": 103, "modifiers": 512 }
  },
  "brightnessStep": 0.0625,
  "volumeStep": 0.0625,
  "volumeTarget": "system",
  "hideMenuBarOnFullScreenVideo": false
}
```

- `key` 是 macOS 虚拟键码：F1=122、F2=120、F3=99、F4=118、F5=96、F6=97、F7=98、F8=100、F9=101、F10=109、F11=103、F12=111；方向键 ↑=126、↓=125、←=123、→=124
- `modifiers` 是 Carbon 修饰键掩码：⌃=4096、⌥=2048、⇧=512、⌘=256，可相加。例如 `512` = ⇧，`256` = ⌘，`6144` = ⌃⌥，`768` = ⇧⌘
- `brightnessStep` / `volumeStep` — 每次按键的变化量（1/16 = 0.0625）
- `volumeTarget` — `"system"` 或 `"monitor"`
- `hideMenuBarOnFullScreenVideo` — 全屏播放视频时是否自动收起菜单栏（默认 `false`），与菜单里的开关同步

改完在菜单里点「快捷键 → 重新载入配置」即可生效，不用重启。某个组合键已被其他程序占用时，菜单里对应条目会标出「⚠︎ 占用」。

## 图标生成

应用图标和菜单栏图标都由 `tools/make-icons.swift` 用 AppKit 代码绘制，不是提交的二进制素材——改颜色或几何后重跑脚本即可，不会出现「找不到原始设计文件」的问题。

```bash
swift tools/make-icons.swift icons warm   # 生成 PNG、iconset 和菜单栏图标
iconutil -c icns icons/AppIcon.iconset -o icons/AppIcon.icns
```

`build.sh` 会把 `icons/AppIcon.icns` 和 `icons/menubar.png` 拷进 bundle，并在 Info.plist 里声明 `CFBundleIconFile`。菜单栏图标是 template 图（纯黑 + alpha），系统会按浅色/深色菜单栏自动上色。

设计上让**左边太阳、右边声波**共用同一个圆心：太阳圆盘同时充当声波的发射源，这样一个图形同时说清「亮度」和「音量」两件事，而不是两个不相关的图标拼在一起。

`swift tools/preview-icons.swift icons docs/images/icon-preview.png` 会输出各候选在实际尺寸（220 / 64 / 32 / 16）下的对比图，对应 README「更多」一节里那张图。

## 构建与签名

```bash
./build.sh                      # 产出 build/Lumen.app
./make-dmg.sh                   # 再打包成 build/Lumen-<version>.dmg
cp -R build/Lumen.app /Applications/
```

- 用 `swiftc -O -whole-module-optimization` 编译。`build.sh` 默认把 `arm64` 与 `x86_64` 各编一份，再用 `lipo` 合成通用二进制；`LUMEN_ARCHS=arm64` 可以只编单架构，`LUMEN_VERSION=1.4.1` 可以覆盖版本号（CI 就是用它把 tag 写进 Info.plist）
- `make-dmg.sh` 会把 app 和指向 `/Applications` 的软链接放进一个暂存目录，用 `hdiutil` 压成 UDZO 镜像，卷名 `Lumen`
- 签名是 `codesign --sign -`（ad-hoc），没有公证。自行构建的 app 直接运行即可；从浏览器下载的 dmg 带 quarantine 属性，需要右键→「打开」或 `xattr -dr com.apple.quarantine /Applications/Lumen.app`
- 依赖 Xcode Command Line Tools 的 `swiftc`：`xcode-select --install`
- Info.plist 里 `LSUIElement = true`，因此 app 不显示 Dock 图标

## 持续集成

- `.github/workflows/build.yml`：往 `main` 推或开 PR 时跑一遍 `./build.sh`，只做编译校验
- `.github/workflows/release.yml`：推 `v*` tag 时跑 `./make-dmg.sh`，校验镜像后把 dmg 作为 artifact 上传，并用 `softprops/action-gh-release` 发布 Release（自动生成 release notes）。手动触发（`workflow_dispatch`）则只出 artifact、不建 Release
- 两个 workflow 都跑在 `macos-15`（arm64）runner 上。因为同时交叉编译 `x86_64`，通用二进制在 Intel 上也能跑；`macos-14` 在本仓库不可用（会直接报 `configuration is not supported` 并秒取消）
- 版本号只有一个来源：打 tag 时取 tag（`v1.4.1` → `1.4.1`），否则用 `build.sh` 里的默认值。两者不一致时以 tag 为准，所以发版前先改 `build.sh` 的 `VERSION`

## 已知限制

- **内置屏**：亮度与显示器音量的通路是外接屏的 DDC/CI，MacBook 内置屏不在覆盖范围内
- **DDC 兼容性**：并非所有显示器都实现 DDC/CI，部分型号需要先在显示器 OSD 里打开「DDC/CI」选项；个别型号对亮度以外的 VCP 码支持有限
- **单显示器**：程序会选中第一台应答 DDC 读请求的外接屏，多屏场景下暂不支持逐个选择
- **Fn 键**：不少外接 Windows 键盘的 Fn 不会上报给 macOS——单独按收不到事件，事件层也不出现 `maskSecondaryFn`，`Fn+F1` 与 `F1` 的 HID 用法相同。因此只能绑定真实修饰键（⇧ / ⌃ / ⌥ / ⌘）
- **代理依赖 `networksetup`**：该命令位于 `/usr/sbin/networksetup`，程序按绝对路径调用；如果系统未来调整该工具的行为，代理开关需要跟着改
- **全屏隐藏菜单栏是全局开关**：借用的是系统级的「自动隐藏菜单栏」，所以隐藏期间如果切到别的桌面，那个桌面也会一起收起菜单栏。它靠播放断言判断「在播」，遇到不发布任何断言的播放器（部分本地播放器）不会被识别
- **原生全屏 Space 的判据依赖私有 API**：`CGSCopyManagedDisplaySpaces` 来自 `SkyLight`，系统改动可能让它失效；读不到时只会退回几何判据，功能少一半但不会出错
