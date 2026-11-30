# AutoEQ Windows 发布源码与构建资料

对应源码包与便携版和安装版同页提供。解压后，`sources.json` 列出每个归档的上游来源、版本和 SHA-256。Qt Base、Qt SVG、Qt Translations 和 PySide/Shiboken 均对应 6.12.0。第三方许可证以各源包及二进制包中的文本为准。

## 构建

1. 从对应 Git 标签检出 AutoEQ 源码，使用 CPython 3.13.17 Windows x64。通过 `python -m pip install -r requirements-release.txt` 安装固定版本的依赖。
2. 从该标签的 Release 下载并解压第三方源码包。在项目根目录执行 `python -m PyInstaller --noconfirm AutoEQ.spec`。
3. 使用 Inno Setup 6.7.4 的 `ISCC.exe`。执行 `python tools/windows_release.py --sources <第三方源码目录> --iscc <ISCC.exe路径>`，生成便携 ZIP、安装程序、对应源码包和 SHA-256 校验表。

发布脚本保留动态库，引导 NumPy 使用系统的 `msvcp140.dll`，并在随包说明中列明 Microsoft Visual C++ x64 运行库要求。二进制包内的 `THIRD_PARTY_NOTICES.md` 说明如何用兼容 ABI 的修改版替换 Qt、PySide、Shiboken 或 libsndfile。

## 原生音频库

- SoundFile 0.14.0 Windows x64 wheel 中的 `libsndfile_x64.dll` 对应 [libsndfile-binaries a3e6f9769d](https://github.com/bastibe/libsndfile-binaries/tree/a3e6f9769d0c7e91d2d036cf0fdbe5b4bbf18b87)。DLL 与该提交的文件相同。归档包含 libsndfile 1.2.2、FLAC 1.4.3、Ogg 1.3.5、Vorbis 1.3.7、Opus 1.5.2、mpg123 1.32.9、LAME 3.100、原始 vcpkg 端口补丁和 x64 triplet。Opus 和 mpg123 的 DLL 内构建路径含有补丁集指纹，可用于校验端口输入。
- 用归档中的 vcpkg 2024.12.16 及原构建资料执行 `vcpkg install libsndfile:x64-windows-custom --overlay-triplets=<triplet目录>`。Windows C++ 工具链采用原始 CI 文件描述的 MSVC 构建环境。原构建的 libsndfile 是动态库，其中的编解码器依赖以静态方式编入该库。
- 标准 x64 PortAudio 文件来自 [portaudio-binaries bf2681cd2c](https://github.com/spatialaudio/portaudio-binaries/tree/bf2681cd2c6c88c2ad83341049b2420d805d5353)，构建使用 PortAudio v19.7.0 和 `-D PA_USE_ASIO=OFF`。
