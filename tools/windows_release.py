"""Create matching portable and installer artifacts from an audited onedir build."""

import argparse
from hashlib import file_digest
from importlib import metadata
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import sysconfig
import tarfile
import tempfile
import zipfile

import pefile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from room_eq.updates import MARKER

TOOLS = ROOT / "tools"
CRT_ALIAS = b"msvcp140-a4c2229bdc2a2a630acdc095b4d86008.dll"


def digest(path):
    with path.open("rb") as handle:
        return file_digest(handle, "sha256").hexdigest()


def verify_build_versions():
    if sysconfig.get_platform() != "win-amd64" or sys.version_info[:3] != (3, 13, 17):
        raise ValueError("The release build requires Windows x64 and CPython 3.13.17.")
    distributions = []
    for line in (ROOT / "requirements-release.txt").read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        package, expected = line.split("==")
        installed = metadata.distribution(package)
        if installed.version != expected:
            raise ValueError(f"{package} {expected} required, found {installed.version}")
        distributions.append(installed)
    return distributions


def is_windows_runtime(name):
    return (name.startswith(("api-ms-win-", "msvcp140", "vcruntime140", "concrt140", "vcomp140"))
            or name == "ucrtbase.dll")


def use_system_crt(payload):
    """Restore NumPy's canonical import name and use Microsoft's system redist."""
    changed = []
    for path in payload.rglob("*"):
        if not path.is_file() or path.suffix.lower() not in {".dll", ".pyd"}:
            continue
        if is_windows_runtime(path.name.lower()):
            path.unlink()
            continue
        data = path.read_bytes()
        if CRT_ALIAS not in data:
            continue
        pe = pefile.PE(data=data, fast_load=True)
        pe.parse_data_directories(directories=[1])
        updated = bytearray(data)
        count = 0
        for entry in pe.DIRECTORY_ENTRY_IMPORT:
            if entry.dll.lower() == CRT_ALIAS:
                offset = pe.get_offset_from_rva(entry.struct.Name)
                updated[offset:offset + len(CRT_ALIAS)] = b"msvcp140.dll".ljust(len(CRT_ALIAS), b"\0")
                count += 1
        pe.close()
        if not count:
            raise ValueError(f"Unexpected renamed CRT reference in {path.name}")
        replacement = pefile.PE(data=bytes(updated), fast_load=True)
        replacement.OPTIONAL_HEADER.CheckSum = replacement.generate_checksum()
        path.write_bytes(replacement.write())
        replacement.close()
        changed.append(path.relative_to(payload).as_posix())
    expected = {"_multiarray_umath", "_pocketfft_umath"}
    if {Path(path).name.split(".")[0] for path in changed} != expected:
        raise ValueError("Unexpected NumPy import layout. Review the CRT handling before release.")
    return sorted(changed)


def copy_wheel_notices(distributions, destination):
    for distribution in distributions:
        for member in distribution.files or ():
            index = next((i for i, part in enumerate(member.parts) if part.endswith(".dist-info")), None)
            if index is None:
                continue
            parts = member.parts[index + 1:]
            if not parts:
                continue
            if parts[0] != "licenses" and not parts[-1].lower().startswith(("license", "copying", "notice")):
                continue
            target = destination.joinpath(distribution.metadata["Name"], *member.parts[:index], *parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(distribution.locate_file(member), target)


def copy_source_notices(archive, target):
    with tarfile.open(archive) as source:
        for member in source:
            parts = PurePosixPath(member.name).parts[1:]
            if not member.isfile() or not parts or ".." in parts:
                continue
            leaf = parts[-1].lower()
            is_notice = leaf.startswith(("copying", "license", "copyright"))
            if not ((is_notice and (len(parts) == 1 or "3rdparty" in parts)) or parts[0] == "LICENSES"
                    or leaf == "qt_attribution.json"):
                continue
            target_file = target.joinpath(*parts)
            target_file.parent.mkdir(parents=True, exist_ok=True)
            target_file.write_bytes(source.extractfile(member).read())


def add_tree(archive, root, prefix):
    for item in sorted(root.rglob("*")):
        if item.is_file():
            archive.write(item, Path(prefix, item.relative_to(root)).as_posix())


def package(args):
    distributions = verify_build_versions()
    version_file = (ROOT / "room_eq/__init__.py").read_text(encoding="utf-8")
    version = re.search(r'^__version__ = "([\d.]+)"$', version_file, re.MULTILINE).group(1)
    source_lock = TOOLS / "windows_sources.json"
    sources = json.loads(source_lock.read_text(encoding="utf-8"))
    for item in sources:
        path = args.sources / item["file"]
        if digest(path) != item["sha256"]:
            raise ValueError(f"Source archive hash mismatch: {path.name}")

    args.output.mkdir(parents=True, exist_ok=True)
    stem = f"AutoEQ-v{version}-Windows-x64"
    portable = args.output / f"{stem}-Portable.zip"
    setup = args.output / f"{stem}-Setup.exe"
    corresponding = args.output / f"AutoEQ-v{version}-Third-Party-Sources.zip"
    with tempfile.TemporaryDirectory(dir=args.output) as scratch:
        artifact_root = Path(scratch)
        payload = shutil.copytree(args.payload, artifact_root / "AutoEQ")
        if not (payload / "AutoEQ.exe").is_file() or not (payload / "_internal").is_dir():
            raise ValueError("The payload must be the AutoEQ onedir build.")
        changed = use_system_crt(payload)
        shutil.copyfile(TOOLS / "windows_distribution.md", payload / "THIRD_PARTY_NOTICES.md")
        notices = payload / "licenses"
        copy_wheel_notices(distributions, notices)
        shutil.copyfile(Path(sys.executable).with_name("LICENSE.txt"), notices / "CPython-Windows.txt")
        for item in sources:
            copy_source_notices(args.sources / item["file"], notices / item["component"])
        shutil.copyfile(source_lock, notices / "sources.json")
        (notices / "packaging-changes.txt").write_text(
            "NumPy imports Microsoft's system msvcp140.dll. Changed PE import names:\n"
            + "\n".join(changed) + "\n", encoding="utf-8")

        staged_portable = artifact_root / portable.name
        (payload / MARKER).write_text(json.dumps({"kind": "portable", "version": version}), encoding="ascii")
        with zipfile.ZipFile(staged_portable, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            add_tree(archive, payload, "AutoEQ")
        (payload / MARKER).write_text(json.dumps({"kind": "setup", "version": version}), encoding="ascii")
        subprocess.run(
            [str(args.iscc), f"/DAppVersion={version}", f"/DPayloadDir={payload}",
             f"/DReleaseDir={artifact_root}", str(TOOLS / "windows_setup.iss")],
            check=True,
        )
        staged_sources = artifact_root / corresponding.name
        with zipfile.ZipFile(staged_sources, "w") as archive:
            archive.write(source_lock, "sources.json")
            archive.write(TOOLS / "windows_source_provenance.md", "README.md")
            archive.write(TOOLS / "windows_sndfile_triplet.cmake", "triplets/x64-windows-custom.cmake")
            for item in sources:
                archive.write(args.sources / item["file"], item["file"])
        for output in (portable, setup, corresponding):
            (artifact_root / output.name).replace(output)
    hashes = args.output / f"AutoEQ-v{version}-SHA256.txt"
    hashes.write_text("".join(f"{digest(path)}  {path.name}\n" for path in (portable, setup, corresponding)),
                      encoding="ascii")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--payload", type=Path, default=ROOT / "dist/AutoEQ")
    parser.add_argument("--output", type=Path, default=ROOT / "outputs")
    parser.add_argument("--sources", type=Path, required=True)
    parser.add_argument("--iscc", type=Path, required=True)
    args = parser.parse_args()
    for option in ("payload", "output", "sources", "iscc"):
        setattr(args, option, getattr(args, option).resolve())
    package(args)


if __name__ == "__main__":
    main()
