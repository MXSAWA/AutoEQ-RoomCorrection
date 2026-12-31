# AutoEQ 原生媒体输出版（iOS 27+ · 实验原型 · 未通过真机与分发验证）

> **实验原型 · 未通过真机与分发验证**：本目录保留 iOS 27 Media Device Extension 原型工程配置与离线验证脚本。按 Apple 官方文档（2026 年 12 月），[`com.apple.developer.media-device-extension`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.media-device-extension) 须同时声明在媒体扩展与容器 App 上且协议一致，容器 App 的唯一用途须为交付和安装该扩展且不能持有其他 managed entitlements（框架概览见 [MediaDevice](https://developer.apple.com/documentation/mediadevice)）。当前含调音功能的单 App 原型仅在扩展侧声明该权限，无法通过普通重签、付费会员或单改 entitlements 满足公开授权要求；后续需评估将独立的扩展安装宿主与主调音产品分离后再申请授权与实机验证。现有脚本仅做未签名（unsigned）构建、包体结构校验与离线回环测试。

本目录包含面向 iOS 27 及以上版本的独立 XcodeGen 工程（`project.yml`）、本机回环传输离线测试（`verify-transport.m`）与 macOS 构建验包脚本（`build-device.sh`）。该原型在保留 `ios/AutoEQMobile` 原有功能与 AppIcon 的基础上，启用 `AUTOEQ_MEDIA_OUTPUT` 编译条件，并嵌入 ExtensionKit 媒体设备扩展 `AutoEQMediaDevice.appex`。

## 双版本互斥与适用边界

- **双版本互斥**：标准版（`ios/AutoEQMobile.xcodeproj`，面向 iOS 17+，不嵌入媒体设备扩展）与本目录的实验媒体输出版（`AutoEQOutput`，面向 iOS 27+）使用相同的主应用 Bundle Identifier（`com.mxsawa.AutoEQMobile`）。同一台 iPhone 上不可同时安装两个版本，安装其中一版会覆盖另一版；如需并行调试，需改用不同的主应用 Bundle ID、扩展 Bundle ID、协议标识和 App Group。
- **标准版路径**：标准版工程及 Build 12 不嵌入 `AutoEQMediaDevice.appex`，也不含 Media Device Extension 权限，提供应用内调音/试听以及导出给兼容外部 EQ 接收器（通用参数文件或 Audiomaxxer）的路径，模拟器测试流程不变。
- **未签名构建边界**：未签名 IPA（`AutoEQ-iOS27-unsigned.ipa`）仅用于只读 CI 验包与结构核对，不能直接安装到真机，也不代表已完成真机验收。付费开发者会员不自动包含该权限，也无法直接分发当前单 App 原型。
- **双端文件互通（共享 Build 12 工作台）**：两版均支持电脑与手机文件互通（仅适合同一台音箱与摆位）——电脑可从手机方案转换保存 `ParametricEQ.txt`，供手机预设库预览并确认载入且重算前级；手机可在报告保存匿名十段 `AutoEQ-Mobile.json`（存在复测时附带 `verifiedDB`/`verifiedTrusted`，多点且有复测时额外保留原始主听位 `mainDB`/`mainTrusted` 与区域平均 `relativeDB`/`trusted`，不含延时、声像、独立声道或录音标识）供电脑对比入口读取，详见 [ios/README.md](../README.md)。
- **第三方应用兼容范围**：iOS 27 的 Media Device Extension 路由由系统控制，不保证兼容任意第三方 App。播放源带视频画面（如循环视频/Canvas 或视频应用）、受保护内容或通话时，系统可能切向 AirPlay 或回退到本地扬声器，具体行为亦受各播放应用路由策略影响。

## 标识符、协议与权限配置（原型现状）

两个 target 版本号一致（`MARKETING_VERSION = 0.2.0`，`CURRENT_PROJECT_VERSION = 12`，Swift 5，仅 iPhone，`CODE_SIGN_STYLE = Automatic` 且不预填 `DEVELOPMENT_TEAM`）：

| 项目 | 配置值 | 说明 |
| --- | --- | --- |
| XcodeGen 工程 / 主应用 Target / Scheme | `AutoEQOutput` | 编译条件含 `AUTOEQ_MEDIA_OUTPUT`，仅保留原主应用 1 个 `@main` |
| 主应用 App ID（Bundle ID） | `com.mxsawa.AutoEQMobile` | `App/Info.plist` 声明 `UIBackgroundModes: [audio]` 以维持后台实时音频处理与播放 |
| 扩展 Target / 嵌入路径 | `AutoEQMediaDevice` / `Extensions/AutoEQMediaDevice.appex` | `extensionkit-extension`，扩展点为 `com.apple.media-device-extension` |
| 扩展 Identifier（Bundle ID） | `com.mxsawa.AutoEQMobile.media-output` | 仅包含 `Extension/` 与 `Shared/` 源码 |
| 协议标识（Protocol ID / `UTTypeIdentifier`） | `media-device-protocol.com.mxsawa.autoeq` | 遵循 `public.media-sharing-protocol`；原型在 `Extension/AutoEQMediaDevice.entitlements`、`Extension/Info.plist`、`Extension/AutoEQMediaDeviceExtension.swift` 三处保持一致（Apple 公开要求容器 App 亦须声明一致协议） |
| App Group | `group.com.mxsawa.AutoEQMobile` | 原型中主应用与扩展均配置该组；仅用于主应用写入一次性 64 字节本机回环握手凭证（`AutoEQLinkSession.v1`），扩展只读，不存放音频 PCM |

### Apple 授权要求与原型现状

1. **双侧声明与专用容器 App**：据 Apple 文档（[`com.apple.developer.media-device-extension`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.media-device-extension)、[MediaDevice](https://developer.apple.com/documentation/mediadevice)），该权限需经 Apple 授权，必须同时声明在媒体设备扩展与协议一致的容器 App 上；容器 App 的唯一用途须为交付和安装该扩展，且不能持有其他 managed entitlements。
2. **原型结构差距**：当前原型将测量、调音、试听与扩展合并在同一宿主 App 中，并仅在 `Extension/AutoEQMediaDevice.entitlements` 声明该权限、`App/AutoEQOutput.entitlements` 省略该键（早期调试曾因宿主本地 `AVAudioSession` 播放冲突而省略）。因此该结构无法通过普通重签或单改 entitlements 达到公开分发条件，后续需评估将独立的扩展安装宿主与主调音产品分离后再申请授权并开展实机验证。
3. **固定 `UTTypeDescription`**：扩展 `Info.plist` 中 `UTExportedTypeDeclarations` 的 `UTTypeDescription` 首次注册后可能被系统缓存，变更后可能需要重启 iPhone 生效，发布后应保持稳定。

## 端到端构建与离线测试（macOS + Xcode 27）

所有命令均在仓库根目录执行；`build-device.sh` 兼容 macOS 系统 Bash 3.2，会在私有临时目录通过 HTTPS 下载固定版本与 SHA-256 校验的 XcodeGen `2.49.1`（不安装到系统路径），退出时自动清理临时目录，且绝不会上传到 Apple。

1. **仅运行离线本机回环传输测试**（不下载 XcodeGen，不调用 `xcodebuild`，不访问真实音频设备）：
   ```bash
   bash ios/MediaOutput/build-device.sh --test-only
   ```
   使用 `clang -fobjc-arc -fblocks -DAUTOEQ_LINK_TEST` 编译真实 `Shared/LocalLink.m` 与 `verify-transport.m`，仅在 macOS 命令行测试宏下将凭证文件写入独立私有临时目录（不影响 iOS），验证未授权连接拒绝、双向安全握手、启动预缓冲、双声道已知非音乐浮点序列的声道配对与幅度、业务断开后立即静音以及停止后删除临时凭证文件。

2. **仅生成原型 Xcode 工程（供检视与离线配置）**：
   ```bash
   bash ios/MediaOutput/build-device.sh --generate
   ```
   生成 `ios/MediaOutput/AutoEQOutput.xcodeproj`（已被 `ios/MediaOutput/.gitignore` 忽略），可在 Mac 本机用 Xcode 27 打开检视工程结构。因当前原型尚不满足上文 Apple 容器 App 授权要求，生成的工程仅用于源码与构建配置检视。

3. **默认完整无签名编译、验包与打未签名 IPA**（也是 GitHub Actions `media-output` 作业在 `xcode-27` 镜像上执行的入口；仅做 unsigned 构建、结构与离线校验）：
   ```bash
   bash ios/MediaOutput/build-device.sh
   ```
   依次执行：检查 Xcode 27 / iPhoneOS 27+ SDK → 运行离线回环测试 → 生成 `AutoEQOutput.xcodeproj` → 以 `Release`、`generic/platform=iOS`、`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO` 编译 → 校验 `AutoEQOutput.app`、`Assets.car`/AppIcon、`UIBackgroundModes: audio`、`Extensions/AutoEQMediaDevice.appex`、双方 Bundle ID、版本号（`0.2.0` / `12`）与仅 iPhone 设备类型（`UIDeviceFamily = [1]`）、扩展点、协议标识以及无 `.h`/`.entitlements` 泄露 → 打包输出到 `$RUNNER_TEMP/AutoEQ-iOS27-unsigned.ipa`（本机未设置 `RUNNER_TEMP` 时输出到 `ios/MediaOutput/.build/AutoEQ-iOS27-unsigned.ipa`）。

## CI 双工程源码包（Mac 直接打开）

`media-output` 作业验证通过后，会额外上传只读源码工件 **`AutoEQ-iPhone-source`**（保留 14 天），便于无需先在本地安装 XcodeGen 即可直接用 Mac 打开双 Xcode 工程：

1. **下载并双层解压**：从 GitHub Actions 下载工件 `AutoEQ-iPhone-source`（外层工件 zip），解压后得到内层 `AutoEQ-iPhone-Source.zip`，再次解压即可得到完整的 `AutoEQ-iPhone/` 目录（含 `ios/` 与桌面移动端联动所需 `room_eq/` 白名单源码）。
2. **两套工程怎么选**：
   - `AutoEQ-iPhone/ios/AutoEQMobile.xcodeproj`：标准版（iOS 17+，不嵌入媒体设备扩展），适合常规真机/模拟器测量、应用内试听、导出 EQ 与桌面端联动。
   - `AutoEQ-iPhone/ios/MediaOutput/AutoEQOutput.xcodeproj`：实验媒体输出版（iOS 27+ · **实验原型 · 未通过真机与分发验证**，包含 CI 生成并验包的 `project.pbxproj` 与 `AutoEQOutput` scheme，供 Xcode 27 检视）。两套工程使用相同主应用 Bundle ID，同一台 iPhone 上不可同时安装。
3. **签名与权限说明**：该源码包为只读源码分发，不包含 `DEVELOPMENT_TEAM`、私钥、描述文件或本机用户设置。标准版 `AutoEQMobile.xcodeproj` 可在 Mac 本地 GUI 会话的 Xcode 中选自己的 Team（含免费 Personal Team）签名自测；`AutoEQOutput.xcodeproj` 仅为原型源码参考，尚不满足 Apple 公开授权与分发条件。
4. **用脚本重新生成**：如后续改动 `ios/MediaOutput/project.yml` 或需要本地重建 `AutoEQOutput.xcodeproj`，仍可按上文 `--generate` 路径在根目录执行 `bash ios/MediaOutput/build-device.sh --generate`。

## 原型调试步骤参考（未通过真机与分发验证）

模拟器不具备完整的 Media Device Extension 系统路由与蓝牙/外放音频链，实机验收尚未执行。以下保留原型设计的启动/停用步骤，供后续架构分离并获 Apple 授权后的真机调试参考。

### 启动流程（原型调试参考）

1. 先将 iPhone 连接到实际外放设备（如蓝牙音箱或确认使用本机扬声器），并调低初始音量。
2. 打开原型构建后，进入媒体输出面板并手动开启本机接收监听（主应用绑定 `127.0.0.1:47931` 并在 App Group 写入一次性握手凭证）。
3. 打开纯音频播放源（确认屏幕无正在播放的视频输出或 Canvas 画面），下拉控制中心或点击系统音频输出路由选择器，手动选中名为 **AutoEQ** 的输出设备。
4. 观察主应用界面确认扩展已通过本机回环双向握手连接并持续收到双声道帧流，聆听实际输出设备确认均衡生效、左右声道正常且无回环啸叫。

### 停用流程（原型调试参考）

1. 在控制中心将系统输出切回蓝牙音箱或 iPhone 扬声器，或在 AutoEQ 界面点击停止媒体输出接收。
2. 确认主应用立即静音、断开回环连接并清除 App Group 内的临时会话凭证文件（`AutoEQLinkSession.v1`），扩展停止样本采集并在宽限期后正常退出，无残留播放或后台占用。

## 异常排查

- **签名报错 `Provisioning profile ... doesn't include the com.apple.developer.media-device-extension entitlement`**：该权限须由 Apple 授权并在扩展与专用扩展安装容器 App 双侧声明。当前单 App 原型尚未完成容器架构分离，仅刷新扩展描述文件或普通团队重签无法解决。
- **通过 SSH 构建签名报 `errSecInternalComponent` 或安装时报 bundle 无效**：请改在 Mac 本地 GUI 桌面会话的终端或 Xcode 中执行签名编译。
- **路由选择 `AutoEQ` 后 1–2 秒自动回退本地扬声器或提示 `Unable to Connect`**：
  - 确认已在 AutoEQ 主应用内先启动监听，再在控制中心选择 `AutoEQ`（主应用未监听时扩展握手超时会主动失败而非接管输出）。
  - 确认当前播放源没有视频画面正在显示（例如关闭 Spotify Canvas 等视频层后再切换路由）；部分第三方 App、受保护内容或通话可能不走此路径。
  - 若刚修改过 `UTTypeDescription` 或刚刚卸载重装过应用，系统 `audiomxd` / 路由缓存可能保留旧虚拟设备注册，请重启 iPhone 后重试。
- **主应用无法播放本地声音（`AVAudioSession` 返回 `'!pla'`）**：原型调试中若宿主同时承担本地播放且触发冲突，需排查 `MPNowPlayingInfoCenter` 占用与虚拟路由回环；在宿主侧删去 `com.apple.developer.media-device-extension` 并不满足 Apple 双侧声明要求，合规方案需将扩展安装宿主与主播放/调音应用分离。
- **扩展反复连接失败但端口已在监听**：检查原型中主应用与扩展的 `com.apple.security.application-groups` 是否均为 `group.com.mxsawa.AutoEQMobile`（或与自定义 `MDP_LINK_APP_GROUP` 完全一致），并确保仅使用单实例监听 `127.0.0.1:47931`。
