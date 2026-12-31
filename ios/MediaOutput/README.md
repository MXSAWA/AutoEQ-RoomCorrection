# AutoEQ 原生媒体输出版（iOS 27+）

本目录包含面向 iOS 27 及以上版本的独立 XcodeGen 工程（`project.yml`）、本机回环传输离线测试（`verify-transport.m`）与 macOS 构建验包脚本（`build-device.sh`）。该版本在保留 `ios/AutoEQMobile` 原有功能与 AppIcon 的基础上，启用 `AUTOEQ_MEDIA_OUTPUT` 编译条件，并嵌入 ExtensionKit 媒体设备扩展 `AutoEQMediaDevice.appex`。

## 双版本互斥与适用边界

- **双版本互斥**：标准版（`ios/AutoEQMobile.xcodeproj`，面向 iOS 17+，不嵌入媒体设备扩展）与本目录的原生媒体输出版（`AutoEQOutput`，面向 iOS 27+）使用相同的主应用 Bundle Identifier（`com.mxsawa.AutoEQMobile`）。**同一台 iPhone 上不可同时安装两个版本**，安装其中一版会覆盖另一版；如需并行自测，请自行改用不同的主应用 Bundle ID、扩展 Bundle ID、协议标识和 App Group。
- **不修改标准版**：标准版工程及标准版 Build 12 不会嵌入 `AutoEQMediaDevice.appex`，**不能自动接管其他 App 的音频输出，也不含 Media Device Extension 权限**，模拟器测试流程保持不变。
- **不支持免签（未签名不等于真机测过）**：未签名 IPA（`AutoEQ-iOS27-unsigned.ipa`）仅用于只读 CI 验包与结构核对，不能直接安装到真机，也不代表已完成真机验收。真机安装必须由拥有对应能力的 Apple 开发者团队完成签名，请勿尝试规避或伪造 Apple 权限。
- **双端文件互通（共享 Build 12 工作台）**：两版均支持电脑与手机文件互通（仅适合同一台音箱与摆位）——电脑可从手机方案转换保存 `ParametricEQ.txt`，供手机预设库预览并确认载入且重算前级；手机可在报告保存匿名十段 `AutoEQ-Mobile.json`（存在复测时附带 `verifiedDB`/`verifiedTrusted`，多点且有复测时额外保留原始主听位 `mainDB`/`mainTrusted` 与区域平均 `relativeDB`/`trusted`，不含延时、声像、独立声道或录音标识）供电脑对比入口读取，详见 [ios/README.md](../README.md)。
- **并非所有 App 全局可用**：iOS 27 的 Media Device Extension 路由由系统控制。例如播放源当前存在视频画面输出（如带循环视频/Canvas 的音轨或视频应用）时，系统可能在激活阶段尝试切向 AirPlay 并回退到本地扬声器；同时各播放应用自身的路由策略也会影响实际可用性。

## 标识符、协议与权限配置

两个 target 版本号一致（`MARKETING_VERSION = 0.2.0`，`CURRENT_PROJECT_VERSION = 12`，Swift 5，仅 iPhone，`CODE_SIGN_STYLE = Automatic` 且不预填 `DEVELOPMENT_TEAM`）：

| 项目 | 配置值 | 说明 |
| --- | --- | --- |
| XcodeGen 工程 / 主应用 Target / Scheme | `AutoEQOutput` | 编译条件含 `AUTOEQ_MEDIA_OUTPUT`，仅保留原主应用 1 个 `@main` |
| 主应用 App ID（Bundle ID） | `com.mxsawa.AutoEQMobile` | `App/Info.plist` 需声明 `UIBackgroundModes: [audio]` 以维持后台实时音频处理与播放 |
| 扩展 Target / 嵌入路径 | `AutoEQMediaDevice` / `Extensions/AutoEQMediaDevice.appex` | `extensionkit-extension`，扩展点为 `com.apple.media-device-extension` |
| 扩展 Identifier（Bundle ID） | `com.mxsawa.AutoEQMobile.media-output` | 仅包含 `Extension/` 与 `Shared/` 源码 |
| 协议标识（Protocol ID / `UTTypeIdentifier`） | `media-device-protocol.com.mxsawa.autoeq` | 遵循 `public.media-sharing-protocol`，须在 `Extension/AutoEQMediaDevice.entitlements`、`Extension/Info.plist`、`Extension/AutoEQMediaDeviceExtension.swift` 三处完全一致 |
| App Group | `group.com.mxsawa.AutoEQMobile` | 主应用与扩展均需开启；仅用于主应用写入一次性 64 字节本机回环握手凭证（`AutoEQLinkSession.v1`），扩展只读，绝不存放音频 PCM |

### Apple 开发者门户权限说明

1. **Media Device Sharing Extension 权限**：扩展依赖 `com.apple.developer.media-device-extension` entitlement。该能力不会默认开启，也不能仅靠 Xcode 界面自动勾选，需由 Apple 向对应开发团队授予后，在 Apple Developer Portal 为扩展 App ID 启用该能力并重新生成描述文件。
2. **主应用 Entitlement 注意事项**：`App/AutoEQOutput.entitlements` 刻意不配置非空的 `com.apple.developer.media-device-extension`（仅保留 App Group）。若主应用自身携带非空该键，iOS MediaExperience 可能拒绝主应用激活 `AVAudioSession`（报错 `'!pla'`），导致无法本地输出。
3. **固定 `UTTypeDescription`**：扩展 `Info.plist` 中 `UTExportedTypeDeclarations` 的 `UTTypeDescription` 在设备首次启动注册后会由系统缓存，变更后可能需要重启 iPhone 才能生效，发布后应保持稳定。

## 端到端构建与离线测试（macOS + Xcode 27）

所有命令均在仓库根目录执行；`build-device.sh` 兼容 macOS 系统 Bash 3.2，会在私有临时目录通过 HTTPS 下载固定版本与 SHA-256 校验的 XcodeGen `2.49.1`（不安装到系统路径），退出时自动清理临时目录，且绝不会上传到 Apple。

1. **仅运行离线本机回环传输测试**（不下载 XcodeGen，不调用 `xcodebuild`，不访问真实音频设备）：
   ```bash
   bash ios/MediaOutput/build-device.sh --test-only
   ```
   使用 `clang -fobjc-arc -fblocks -DAUTOEQ_LINK_TEST` 编译真实 `Shared/LocalLink.m` 与 `verify-transport.m`，仅在 macOS 命令行测试宏下将凭证文件写入独立私有临时目录（不影响 iOS），验证未授权连接拒绝、双向安全握手、启动预缓冲、双声道已知非音乐浮点序列的声道配对与幅度、业务断开后立即静音以及停止后删除临时凭证文件。

2. **仅生成可供团队签名的 Xcode 工程**：
   ```bash
   bash ios/MediaOutput/build-device.sh --generate
   ```
   生成 `ios/MediaOutput/AutoEQOutput.xcodeproj`（已被 `ios/MediaOutput/.gitignore` 忽略）。请在 Mac 本机 GUI 会话中用 Xcode 27 打开该工程，为 `AutoEQOutput` 与 `AutoEQMediaDevice` 两个 target 分别选择自己的 Team 并确认对应描述文件包含 App Group 与（扩展侧的）`com.apple.developer.media-device-extension` 能力，再连接 iOS 27 真机编译安装。

3. **默认完整无签名编译、验包与打未签名 IPA**（也是 GitHub Actions `media-output` 作业在 `xcode-27` 镜像上执行的入口）：
   ```bash
   bash ios/MediaOutput/build-device.sh
   ```
   依次执行：检查 Xcode 27 / iPhoneOS 27+ SDK → 运行离线回环测试 → 生成 `AutoEQOutput.xcodeproj` → 以 `Release`、`generic/platform=iOS`、`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO` 编译 → 校验 `AutoEQOutput.app`、`Assets.car`/AppIcon、`UIBackgroundModes: audio`、`Extensions/AutoEQMediaDevice.appex`、双方 Bundle ID、版本号（`0.2.0` / `12`）与仅 iPhone 设备类型（`UIDeviceFamily = [1]`）、扩展点、协议标识以及无 `.h`/`.entitlements` 泄露 → 打包输出到 `$RUNNER_TEMP/AutoEQ-iOS27-unsigned.ipa`（本机未设置 `RUNNER_TEMP` 时输出到 `ios/MediaOutput/.build/AutoEQ-iOS27-unsigned.ipa`）。

## CI 双工程源码包（Mac 直接打开）

`media-output` 作业验证通过后，会额外上传只读源码工件 **`AutoEQ-iPhone-source`**（保留 14 天），便于无需先在本地安装 XcodeGen 即可直接用 Mac 打开双 Xcode 工程：

1. **下载并双层解压**：从 GitHub Actions 下载工件 `AutoEQ-iPhone-source`（外层工件 zip），解压后得到内层 `AutoEQ-iPhone-Source.zip`，再次解压即可得到完整的 `AutoEQ-iPhone/` 目录（含 `ios/` 与桌面移动端联动所需 `room_eq/` 白名单源码）。
2. **两套工程怎么选**：
   - `AutoEQ-iPhone/ios/AutoEQMobile.xcodeproj`：标准版（iOS 17+，不嵌入媒体设备扩展），适合常规真机或模拟器测量与桌面端联动。
   - `AutoEQ-iPhone/ios/MediaOutput/AutoEQOutput.xcodeproj`：原生媒体输出版（iOS 27+，已包含 CI 实际生成并校验过的 `project.pbxproj` 与 `AutoEQOutput` scheme，可直接用 Xcode 27 打开）。两套工程使用相同主应用 Bundle ID，同一台 iPhone 上不可同时安装。
3. **签名与权限约束**：该源码包为只读源码分发，不包含 `DEVELOPMENT_TEAM`、私钥、描述文件或本机用户设置。装到真机仍需在 Mac 本机 GUI 会话的 Xcode 中为对应 target 选择自己的 Apple 开发者 Team 签名；其中原生媒体输出版的 `AutoEQMediaDevice` 扩展还须使用已获 Apple 授权并启用 `com.apple.developer.media-device-extension` 及 App Group 的描述文件。
4. **用脚本重新生成**：如后续改动 `ios/MediaOutput/project.yml` 或需要本地重建 `AutoEQOutput.xcodeproj`，仍可按上文 `--generate` 路径在根目录执行 `bash ios/MediaOutput/build-device.sh --generate`。

## 仅真机验收与启动 / 停用步骤

**本版本仅限运行 iOS 27 的真实 iPhone 验收**（模拟器不具备完整的 Media Device Extension 系统路由与蓝牙/外放音频链）。

### 启动流程

1. 先将 iPhone 连接到实际外放设备（如蓝牙音箱或确认使用本机扬声器），并调低初始音量。
2. 打开已签名安装的 AutoEQ 媒体输出版，进入媒体输出面板并手动开启本机接收监听（主应用绑定 `127.0.0.1:47931` 并在 App Group 写入一次性握手凭证）。
3. 打开纯音频播放源（确认屏幕无正在播放的视频输出或 Canvas 画面），下拉控制中心或点击系统音频输出路由选择器，手动选中名为 **AutoEQ** 的输出设备。
4. 观察主应用界面确认扩展已通过本机回环双向握手连接并持续收到双声道帧流，聆听实际输出设备确认均衡生效、左右声道正常且无回环啸叫。

### 停用流程

1. 在控制中心将系统输出切回蓝牙音箱或 iPhone 扬声器，或在 AutoEQ 界面点击停止媒体输出接收。
2. 确认主应用立即静音、断开回环连接并清除 App Group 内的临时会话凭证文件（`AutoEQLinkSession.v1`），扩展停止样本采集并在宽限期后正常退出，无残留播放或后台占用。

## 异常排查

- **签名报错 `Provisioning profile ... doesn't include the com.apple.developer.media-device-extension entitlement`**：扩展 App ID 尚未在开发者门户启用 Media Device Sharing Extension 权限或描述文件未刷新，请先获取 Apple 授权并重新生成描述文件。
- **通过 SSH 构建签名报 `errSecInternalComponent` 或安装时报 bundle 无效**：请改在 Mac 本地 GUI 桌面会话的终端或 Xcode 27 中执行签名编译。
- **路由选择 `AutoEQ` 后 1–2 秒自动回退本地扬声器或提示 `Unable to Connect`**：
  - 确认已在 AutoEQ 主应用内先启动监听，再在控制中心选择 `AutoEQ`（主应用未监听时扩展握手超时会主动失败而非接管输出）。
  - 确认当前播放源没有视频画面正在显示（例如关闭 Spotify Canvas 等视频层后再切换路由）。
  - 若刚修改过 `UTTypeDescription` 或刚刚卸载重装过应用，系统 `audiomxd` / 路由缓存可能保留旧虚拟设备注册，请重启 iPhone 后重试。
- **主应用无法播放本地声音（`AVAudioSession` 返回 `'!pla'`）**：检查主应用 entitlements 是否误加入了非空的 `com.apple.developer.media-device-extension`，并确认主应用未占用 `MPNowPlayingInfoCenter` 导致系统将主应用自身回环路由回虚拟设备。
- **扩展反复连接失败但端口已在监听**：检查主应用与扩展的 `com.apple.security.application-groups` 是否均为 `group.com.mxsawa.AutoEQMobile`（或与自定义 `MDP_LINK_APP_GROUP` 完全一致），并确保仅使用单实例监听 `127.0.0.1:47931`。
