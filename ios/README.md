# AutoEQ for iPhone · 0.2.0 (Build 12) 开发预览

本目录是 SwiftUI 工程。普通版面向 iOS 17 及以上（iOS 26+ 使用 Liquid Glass 材质），以**蓝牙音箱声学工作台**为主入口，电脑联测收纳在右上角二维码按钮中。

- **蓝牙音箱工作台（底部四步：测量 / 方案 / 试听 / 应用）**：底噪自检、1–3 点扫频测量、目标曲线、十段参量均衡、应用内试听与盲听、带 EQ 复测。
- **连接电脑测量（右上角二维码）**：iPhone 作为测量麦克风和遥控，电脑播放扫频、计算并应用系统 EQ。

> 状态：双工程统一为 `0.2.0`（`Build 12`），尚未签名分发，**未签名构建、离线测试与模拟器检查均不等于真机测过**（真机验收尚未执行）。其中 iOS 27 媒体输出版（`AutoEQOutput`）为 **实验原型 · 未通过真机与分发验证**。扫码、真实设备路由与房间声学效果均需真机验证。只想用 iPhone 给电脑音箱测量时，可使用 [Windows 1.20.0](https://github.com/MXSAWA/AutoEQ-RoomCorrection/releases/tag/v1.20.0) 自带的 Safari 测量页，无需安装原生 App。

## 两条使用路径

| | 普通版（`AutoEQMobile`） | iOS 27 媒体输出版（`AutoEQOutput`，实验原型 · 未通过真机与分发验证） |
| --- | --- | --- |
| 系统 / 工具 | iOS 17+，Xcode 26 或更高 | iOS 27+，Xcode 27 |
| 签名与授权状态 | 免费 Personal Team 即可自测（描述文件 7 天有效） | 当前单 App 原型仅在扩展侧声明权限，不满足 Apple 公开授权要求；现有脚本仅做未签名构建、结构与离线校验 |
| 应用内 | 测量、调音、试听、复测 | 同左 |
| 其他 App 音乐 | 在「应用」选择 **通用参数文件** 或 **Audiomaxxer** 导出给兼容外部 EQ 接收器 | 同样可导出；另含实验接收面板（不保证兼容任意第三方 App） |

普通版聚焦**应用内调音/试听**与**导出给兼容外部 EQ 接收器**，不含 Media Device Extension 权限，不能直接接管其他 App 的音频输出。媒体输出版的原型说明与架构边界见 [MediaOutput/README.md](MediaOutput/README.md)，Apple 官方文档见 [`com.apple.developer.media-device-extension`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.media-device-extension) 与 [MediaDevice](https://developer.apple.com/documentation/mediadevice)。

> **Apple 授权要求（2026 年 12 月）**：`com.apple.developer.media-device-extension` 须同时声明在媒体扩展与协议一致的容器 App 上，且容器 App 的唯一用途须为交付和安装该扩展、不能持有其他 managed entitlements。当前含调音功能的单 App 原型仅在扩展侧声明该权限，不能靠普通重签、付费会员或单改 entitlements 满足公开要求；后续需评估将独立的扩展安装宿主与主调音产品分离后再申请授权与实机验证。

### 电脑与手机文件互通（仅适用于同一台音箱与摆位）

- **电脑 → 手机（`ParametricEQ.txt`）**：电脑端可从手机方案转换并保存 `ParametricEQ.txt`；手机端在预设库导入后先预览再确认载入，载入时会自动重新计算前级余量（Preamp）并替换当前调音与复测记录。
- **手机 → 电脑（`AutoEQ-Mobile.json`）**：在「应用」页声学报告点 **「保存电脑对比快照」** 保存匿名 `AutoEQ-Mobile.json`（保留文本分享选项）；电脑端从对比入口读取该 `.json` 对照查看。
- **数据边界**：快照仅记录匿名十段相对频响（多点时 `relativeDB`/`trusted` 为区域平均；存在复测时附带 `verifiedDB`/`verifiedTrusted`；当 `pointCount > 1` 且存在复测时额外携带原始主听位十段 `mainDB`/`mainTrusted`，其余情况省略），不含原始录音、设备标识、声道延时、声像或左右独立声道信息，也不是可恢复的工程文件；跨端文件互通与对比适合同一台音箱和相近摆位。

### 路径 A：导出 EQ 给外部接收 App（两个版本均可）

1. 先连接并选中真实的蓝牙音箱作为当前音频输出（无需音箱原厂 App），完成测量与「一键调音」，或在「方案」手动调整。
2. 在「应用」的导出卡片中按接收器二选一（保存或复制本身不会修改系统音频）：
   - **通用参数文件**：点 **「保存 ParametricEQ.txt」** 或 **「复制完整文本」**（含 1 条 `Preamp` 与非零 `Filter`，`Q 1.41`）。在支持导入的外部 EQ 接收器中载入；若接收器已自动读取 `Preamp`，勿再手动重复衰减。
   - **Audiomaxxer**：[Audiomaxxer](https://apps.apple.com/us/app/audiomaxxer/id6844774503) 的 `⋯ → Import` 粘贴只导入滤波器段（最多 16 段，AutoEQ 最多 10 段）并忽略 `Preamp`，全局 Gain 需手动设置（范围 `-12.0` 至 `+12.0 dB`；参见 [LayerPanels.swift](https://github.com/hreinssondev/Audiomaxxer/blob/5fd58520e90aafa4c5029453af00d93a8fa415c2/Sources/App/Views/LayerPanels.swift#L612-L637)）。切换到 **Audiomaxxer** 页，先按页面所示数值设置全局 **Gain**（保留负号，`0.0 dB` 明确复位），再点 **「复制仅 Filter 行」**；在 Audiomaxxer 中仅保留一套 EQ，经 `⋯ → Import` 粘贴并核对非零段数。若前级低于 `-12.0 dB`，专属复制会自动禁用，可先减小正向提升或改用「通用参数文件」。App Store 地区可用性与旧版界面可能存在差异。
3. 在控制中心**选择对应的外部接收输出**，回到原播放 App 从较低音量确认听感（实际兼容性以接收 App 版本与真机验证为准；部分视频、受保护内容或通话可能不走此路径）。
4. 恢复原声或回到本 App 测量/复测前，在控制中心切回物理蓝牙音箱，避免二次校正。

### 路径 B：AutoEQ 自带接收面板（仅 iOS 27 媒体输出版 · 实验原型）

> **实验原型 · 未通过真机与分发验证**：以下保留原型交互与调试步骤参考。当前单 App 原型受上述 Apple 授权与容器 App 规则限制，尚未完成实机验证，不保证兼容任意第三方 App。

1. 在「应用」确认当前输出是已连接的蓝牙音箱，且已有校正（页面会提示未连接或无校正，并给出前往测量 / 方案的按钮）。
2. 点 **「使用 AutoEQ 播放其他 App 的音乐」**。本 App 会先停止底噪检测与自身试听，再把当前输出和完整十段 EQ（含匹配预衰减）交给「系统音频接收」面板。若输出已更换或方案失效，会提示而不会打开。
3. 在面板内点 **「开启系统音频接收」**（不会自动开始），然后在其他 App 播放音乐，于控制中心选择输出 **AutoEQ**。可用「AutoEQ 校正 / 原声对比」切换。
4. 结束：先在控制中心切回蓝牙音箱，再点面板内 **「停止接收并释放会话」**，最后点左上角 **「关闭」**。离开面板或连续 90 秒无音频也会自动停止。
5. 接收时不要叠加外部 EQ；接收期间本 App 不会抢占音频会话，面板完全退出后才恢复应用内输出。测量数据、预设、导入文件和试听进度均保留。

带视频画面的播放、受保护内容、通话及部分播放 App 自身路由策略可能不走此路径。

## 构建

- 普通版（`0.2.0` / Build 12）：在 Mac 用 Xcode 26+ 打开 `AutoEQMobile.xcodeproj`，选择共享方案 `AutoEQMobile`。免费自测在 Signing & Capabilities 选自己的 Personal Team 并设置可用 Bundle Identifier，详见 [Apple 开发者账户说明](https://developer.apple.com/cn/help/account/basics/about-your-developer-account/)。
- 媒体输出版（`0.2.0` / Build 12，**实验原型 · 未通过真机与分发验证**）：见 [MediaOutput/README.md](MediaOutput/README.md)（XcodeGen 生成 `AutoEQOutput`，已定义 `AUTOEQ_MEDIA_OUTPUT`，最低 iOS 27；两版 Bundle ID 相同，同一台 iPhone 只能装其中一个）。已有脚本仅做未签名构建、结构与离线校验。
- TestFlight（适用于普通版 `AutoEQMobile` 分发参考）需要 Apple Developer Program 有效会员与匹配的 App Store Connect 记录，参见 [构建要求](https://developer.apple.com/support/upcoming-requirements/requirement-20260428a/) 与 [添加内部测试员](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)。付费会员不自动包含 `com.apple.developer.media-device-extension` 授权，也无法用于直接分发当前媒体输出单 App 原型。
- GitHub Actions 仅生成未签名 IPA 和模拟器截图，无法直接安装，**未签名构建通过不等于真机测过**。截图中的报告页使用 Debug 模拟器的模拟数据，不代表真实测量。请勿提交私钥、证书、描述文件或账号凭据。
- 模拟器只能检查界面与离线信号处理，不能确认真实收音、外放或系统音频接收。

## 自动化测试

- Xcode 按 Command-U，或在仓库根目录执行 `bash ios/test-simulator.sh`。没有配套服务时联调测试会跳过。
- 在 Mac 的 Python 3.13 环境安装 NumPy 和 cryptography，从完整仓库根目录执行 `python3 -m ios.test_companion`。它在本机回环地址启动项目 HTTPS 服务，使用合成采样，不读取麦克风，也不播放测试音。
- `AutoEQMobileTests/Loopback.json` 应始终为空对象，脚本退出时恢复原文件。

## 测量电脑音箱

1. 电脑使用 Windows 版 AutoEQ 1.20.0 或更高版本，选中音箱并点「连接手机」，两端在同一可信局域网。
2. 在 App 中「扫描电脑二维码」。只接受包含一次性配对码和证书指纹的局域网 HTTPS 地址，不安装根证书。请仅扫描自己电脑上的二维码。
3. 核对六位码，点「启用 iPhone 麦克风」并允许录音；收到音频后在电脑上点「允许测量与遥控」。
4. 暂停其他声音，先降低音量，把手机固定在听音位置、耳朵高度。从主听位开始，可选补测左右。调音、试听和复测由电脑执行，写入系统仍需电脑确认。
5. 录音只在内存暂存，只在测量期间发往配对电脑。离开前台、输入中断或断开时停止，重新连接后需重测。

## 独立测量蓝牙音箱

1. 在「测量」页通过顶部输出图标或控制中心选择外放蓝牙音箱（A2DP）。请勿佩戴耳机，从较低音量开始，系统音量须在 20%–75% 之间；A2DP 也可能是耳机，请核对设备名。音量百分比不代表实际声压。
2. **测量**：可先「检查当前环境底噪」。把手机固定在日常听音位置、耳朵高度，保持底部麦克风无遮挡。测量播放 22 Hz–20 kHz 对数正弦扫频（约 4 秒），用中频匹配滤波对齐起点，沿扫频轨迹做 1/4 倍频程带内功率积分并扣除基线底噪，输出十个评估频段（31 Hz–16 kHz）。信噪比不足的频段标为不可信并保持 0 dB。可选补测左、右侧（各平移约 15–20 cm），多点按功率域平均；若某频段点间跨度超过 5 dB，会进入空间保护并禁止该频段正向提升。
3. **方案**：以 500 Hz–2 kHz 均值为 0 dB 基准，可切换稳态斜率、150 Hz 低架与校正强度，即时重算十段增益。增益限制在 −5 至 +3 dB，31 Hz 与 16 kHz 不提升。拟合时考虑相邻滤波器叠加，并用全目标误差保护：拟合结果不优于逐段基准时退回基准。
4. **试听**：内置参考信号或导入本地音频，可在 A 原声 / 仅低频 / B 完整之间切换且前级余量一致；提供三轮原声 vs 校正盲听与六轮音色偏好学习（均为参考性的个人听感检验）。
5. **应用**：带 EQ 复测需放回主听位并保持同一朝向和音量（单点与多点均以原始主听位为复测基准，验证结论仅说明主听位，不推及全区）；提供共同可信频段 MAE/RMS 对比与下一步提示（单点支持保守残差微调）；支持复制或分享十段 EQ 与 Equalizer APO 参量格式、保存匿名 `AutoEQ-Mobile.json` 电脑对比快照（及文本分享），以及预设库（最多 24 个本机预设）。切换输出时会清除前一台音箱的临时校准。手机麦克风未经单独标定，结果只反映相对频响趋势，不含绝对声压级、声道延时、声像或左右独立声道。

## 真机检查（尚未执行）

- 分别拒绝相机、麦克风、局域网权限，确认提示与恢复流程；确认二维码过期、指纹不匹配、电脑未批准时不会启动录音。
- 覆盖主听位、左右补测、倒计时取消、复测与切后台，验证停止后无残留录音。
- 在不同 iPhone 与蓝牙音箱上核实实际路由，测试拔出或切换设备、来电、中断、低信噪比和过载；无正常输入时不得开始测试音。
- 用本地文件检查 EQ 开关、十段调节、停止、重播和中断后的行为；不支持的文件不得自动播放。
- iOS 27 媒体输出版（待架构分离并获 Apple 授权后）：验证接收面板开启 / 停止 / 关闭、前后台切换时不被抢占会话、退出后应用内输出恢复。
