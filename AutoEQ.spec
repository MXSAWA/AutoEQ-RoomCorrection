# -*- mode: python ; coding: utf-8 -*-
from pathlib import PureWindowsPath

datas = [('app.ico', '.'), ('room_eq/guide.md', 'room_eq'), ('room_eq/update_apply.ps1', 'room_eq')]
datas.append(('room_eq/mobile_web', 'room_eq/mobile_web'))

a = Analysis(
    ['app.py'],
    pathex=[],
    binaries=[],
    datas=datas,
    hiddenimports=[],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=['tools/pyi_rth_audio.py'],
    excludes=['pyqtgraph.examples', 'pyqtgraph.opengl', 'PySide6.QtTest'],
    noarchive=False,
    optimize=0,
)

# Keep the raster GUI's platform and icon plugins. The CPU-rendered charts do
# not require Qt's optional software OpenGL implementation.
plugins = {'qwindows.dll', 'qoffscreen.dll', 'qico.dll', 'qsvg.dll', 'qsvgicon.dll'}


def ship_binary(row):
    path = PureWindowsPath(row[0])
    if path.parts[:2] == ('PySide6', 'plugins'):
        return path.name in plugins
    if path.name == 'opengl32sw.dll':
        return False
    if path.parts[:2] == ('_sounddevice_data', 'portaudio-binaries') and path.name.startswith('libportaudio'):
        return path.name == 'libportaudio64bit.dll'
    return True


a.binaries = [row for row in a.binaries if ship_binary(row)]
a.datas = [row for row in a.datas if ship_binary(row)
           and (PureWindowsPath(row[0]).parts[:2] != ('PySide6', 'translations')
                or PureWindowsPath(row[0]).name == 'qtbase_zh_CN.qm')]
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name='AutoEQ',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
    icon=['app.ico'],
)

coll = COLLECT(exe, a.binaries, a.datas, strip=False, upx=False, name='AutoEQ')
