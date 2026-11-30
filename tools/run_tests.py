"""在项目内创建测试临时目录，不依赖系统 Temp 的权限。"""
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
base = (ROOT / "work" / "test-tmp").resolve()
if not base.is_relative_to(ROOT):
    raise RuntimeError("Test directory must remain inside the project")
base.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="run-", dir=base) as directory:
    if not Path(directory).resolve().is_relative_to(base):
        raise RuntimeError("Unexpected test directory")
    original_temp = tempfile.tempdir
    try:
        tempfile.tempdir = directory
        result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.discover(str(ROOT / "tests")))
    finally:
        tempfile.tempdir = original_temp
sys.exit(0 if result.wasSuccessful() else 1)
