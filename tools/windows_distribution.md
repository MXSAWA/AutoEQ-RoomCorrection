# AutoEQ Windows x64

便携版请解压整个 ZIP 后双击 `AutoEQ.exe`。安装版请运行 `AutoEQ-*-Setup.exe`，安装后可通过开始菜单启动，或在 Windows「已安装的应用」中卸载。安装程序使用当前用户目录。系统 EQ 需要另行安装 [Equalizer APO](https://sourceforge.net/projects/equalizerapo/files/)。

软件包括本地 Python 和界面库。Windows 10/11 x64 需要系统提供 Microsoft Visual C++ v14 x64 运行库。若系统提示缺少 `MSVCP140.dll` 或 `VCRUNTIME140.dll`，请从 [Microsoft 官方页面](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist) 安装 x64 版本后再打开 AutoEQ。

## 第三方软件

本包包含 The Qt Company Ltd. 及贡献者提供的 Qt 6.12.0、PySide6 Essentials 6.12.0 和 Shiboken6 6.12.0，按 GNU LGPL v3 分发。授权正文、第三方版权声明及许可证见 `licenses/`。安装程序由 Inno Setup 6.7.4 生成。

还包含 CPython、libsndfile 及其内嵌的音频编解码器、PortAudio、NumPy、SciPy、pyqtgraph、CFFI 和 PyInstaller 等组件。手机配对使用 Segno 生成二维码，使用 cryptography 创建临时 HTTPS 证书。Windows 音频包采用 PortAudio 的标准 x64 构建，支持 MME、DirectSound、WDM/KS 和 WASAPI。

声像控制板的高度滤波参考 [Bill Gardner 和 Keith Martin 的 KEMAR 测量](https://sound.media.mit.edu/resources/KEMAR.html)（© 1994 MIT Media Laboratory，使用时须注明作者）。

与本包对应的源码、构建资料和校验值与二进制包在同一个 [GitHub Release](https://github.com/MXSAWA/AutoEQ-RoomCorrection/releases) 中提供。对应源码包中的 `sources.json` 记录上游版本、来源和 SHA-256。

## 更换动态库

1. 关闭 AutoEQ，备份要更换的文件。
2. Qt 和 PySide6 文件位于 `_internal/PySide6/`，Shiboken6 文件位于 `_internal/shiboken6/`，libsndfile 位于 `_internal/_soundfile_data/libsndfile_x64.dll`。将针对相同 x64 ABI 构建的兼容替代文件复制到对应路径，保留现有文件名。安装版可以从开始菜单快捷方式的属性找到安装目录。
3. 重新打开 AutoEQ，或执行 `AutoEQ.exe --selftest`。如果替代版本出现兼容问题，恢复备份后再试。

第三方许可证赋予的修改、替换、调试及其他权利，以相应许可条款为准。
