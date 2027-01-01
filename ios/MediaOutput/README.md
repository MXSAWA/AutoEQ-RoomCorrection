# AutoEQ 跨 App 媒体输出 · iOS 27+ 实验版

**尚待 Apple 授权、团队签名和实机验证。** 保留可单独使用的 iOS 17+ 普通版。无需安装其他厂商的 EQ 软件。控制中心选路只覆盖系统实际交付的兼容媒体流，通话、提示音、受保护内容、所有播放器以及同机蓝牙回送均无兼容性保证。

## 安装关系

| 目标 | 标识符 | 职责 |
| --- | --- | --- |
| AutoEQMobile | `com.mxsawa.AutoEQMobile` | 普通版，独立调音、试听和复测，无扩展或受管权限 |
| AutoEQOutput | `com.mxsawa.AutoEQReceiver` | AutoEQ 接收端，调音并将收到的立体声交给 EQ 和选定的 A2DP 输出，没有内嵌扩展 |
| AutoEQInstaller | `com.mxsawa.AutoEQInstaller` | 只交付一个输出扩展，界面仅说明安装，没有播放、麦克风、相机、应用组或后台服务 |
| AutoEQMediaDevice | `com.mxsawa.AutoEQInstaller.media-output` | 嵌在安装宿主中，负责设备发现、连接和实时音频传输 |

普通版和接收端的应用标识不同，可分开安装，测量记录与预设不会自动同步。实验版本需要同时安装接收端和输出组件。无需另装普通版即可直接在接收端完成调音。旧单包实验版使用普通版的标识，升级前请先保存重要参数。

按 Apple 的 [媒体扩展授权说明](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.media-device-extension)，安装宿主和扩展共同声明 `com.apple.developer.media-device-extension`，值为仅含 `media-device-protocol.com.mxsawa.autoeq` 的数组。接收端和扩展共享 `group.com.mxsawa.AutoEQMobile`。签名前在开发团队核对 App ID、共享组、协议和描述文件，若更换应用组，同时更新 LocalLink.h 与校验脚本。确认 Apple 接受这种同机回送用途，并检查签名后的实际权限。普通侧载、个人免费签名和无签名构建均不能授予受管权限。

## 实际使用与停用

1. 在接收端选择物理蓝牙音箱，完成测量与调音，或明确载入对应音箱的方案。降低音量，先完成应用内试听和带 EQ 复测。
2. 在「应用与复测」打开跨 App 面板，核对目标与十段参数，主动开启接收。进入面板不会自动改变系统输出。
3. 用兼容的音乐 App 播放，在控制中心选择 AutoEQ。接收端应保持同一物理 A2DP 输出。等待连接、已连接但无音频、有帧到达和实际听到校正是不同证据。使用旁路比较并记录实际听感。
4. 停用时先暂停播放，将系统输出切回物理音箱，再停止接收。换设备、输出丢失、中断或连续 90 秒无媒体帧会终止会话。退出面板后如需继续使用必须重新开启。

若找不到 AutoEQ，先检查系统版本、授权和两个组件的安装，再确认接收端已监听。若连接失败，检查双方 App Group 及本机回环端口 `127.0.0.1:47931`，更换纯音频来源验证。若路由回到虚拟设备、外放或另一台蓝牙音箱，接收端会停止。此时不要关闭路由保护。需要真机查验 iOS 是否允许独立输出回原音箱。

## 从仓库根目录构建

在 Mac 上使用 Xcode 27 和 iPhoneOS 27+ SDK。脚本以临时目录和固定 SHA-256 校验使用 XcodeGen 2.49.1，不安装系统工具，不上传 Apple。

```bash
bash ios/MediaOutput/build-device.sh --test-only
bash ios/MediaOutput/build-device.sh --generate
bash ios/MediaOutput/build-device.sh
```

第一条只编译真实 LocalLink 与本机合成信号测试，验证未授权连接拒绝、握手、预缓冲、左右声道与幅度、断开静音和临时凭据清理。第二条只生成 `ios/MediaOutput/AutoEQOutput.xcodeproj`。第三条执行离线验证、生成工程、无签名 Release 编译和验包。

构建输出在 `$RUNNER_TEMP` 或本机 `ios/MediaOutput/.build`。同一个 CI 产物 `AutoEQ-iOS27-unsigned-ipa` 含 `AutoEQ-iOS27-unsigned.ipa`（接收端）和 `AutoEQ-Output-Installer-unsigned.ipa`（安装宿主）。源码归档保留普通版、接收端与安装宿主三个共享 scheme。校验范围包括版本、设备类型、ID、图标、后台模式、扩展数量与位置、权限源文件及归档泄漏检查。它不能证明实际设备上的授权、发现、回送或声音效果。
