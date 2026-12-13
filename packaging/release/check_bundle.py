#!/usr/bin/env python3
"""Validate and safely reconstruct a Gaut Disk Map app ZIP."""

from __future__ import annotations

import argparse
import re
import shutil
import stat
import sys
import zipfile
from pathlib import Path, PurePosixPath
from plistlib import loads


APP = "Gaut Disk Map.app"
CONTENTS = f"{APP}/Contents"
REQUIRED_FILES = {
    f"{CONTENTS}/Info.plist",
    f"{CONTENTS}/MacOS/GautDiskMap",
    f"{CONTENTS}/Resources/Map.icns",
    f"{CONTENTS}/Resources/LICENSE",
    f"{CONTENTS}/_CodeSignature/CodeResources",
}
ALLOWED_DIRS = {
    f"{APP}/",
    f"{CONTENTS}/",
    f"{CONTENTS}/MacOS/",
    f"{CONTENTS}/Resources/",
    f"{CONTENTS}/_CodeSignature/",
}
MAX_ARCHIVE_BYTES = 256 * 1024 * 1024
MAX_UNCOMPRESSED_BYTES = 512 * 1024 * 1024
MAX_FILE_BYTES = 256 * 1024 * 1024
MAX_MEMBERS = 256


class BundleError(Exception):
    pass


def parse_tag(tag: str) -> tuple[int, int, int]:
    match = re.fullmatch(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", tag)
    if not match:
        raise BundleError(f"invalid release tag: {tag!r}")
    parts = tuple(map(int, match.groups()))
    major, minor, patch = parts
    if major > 9999 or minor > 99 or patch > 99 or parts == (0, 0, 0):
        raise BundleError(f"release tag is out of range: {tag!r}")
    return parts


def _is_metadata(path: str, is_dir: bool, files: set[str]) -> bool:
    """Accept only AppleDouble sidecars for allowlisted paths."""
    if path == "__MACOSX/" and is_dir:
        return True
    sidecar = path.removeprefix("__MACOSX/")
    parent, slash, leaf = sidecar.rpartition("/")
    if not leaf.startswith("._"):
        return False
    mapped = parent + slash + leaf[2:]
    if is_dir or (mapped not in files and mapped + "/" not in ALLOWED_DIRS):
        raise BundleError(f"unexpected AppleDouble sidecar: {path}")
    return True


def _normalized(info: zipfile.ZipInfo) -> str:
    name = info.filename
    if name != info.orig_filename or "\\" in name or name.endswith("//"):
        raise BundleError(f"unsafe ZIP path: {name!r}")
    path = PurePosixPath(name)
    if path.is_absolute() or any(p in ("", ".", "..") for p in name.rstrip("/").split("/")):
        raise BundleError(f"unsafe ZIP path: {name!r}")
    return name


def inspect_archive(zip_path: Path, *, stapled=False) -> tuple[zipfile.ZipFile, dict[str, zipfile.ZipInfo]]:
    try:
        if zip_path.stat().st_size > MAX_ARCHIVE_BYTES:
            raise BundleError("ZIP exceeds archive size limit")
        archive = zipfile.ZipFile(zip_path)
    except (OSError, zipfile.BadZipFile) as exc:
        raise BundleError(f"cannot read ZIP: {exc}") from exc

    files = REQUIRED_FILES | ({f"{CONTENTS}/CodeResources"} if stapled else set())
    entries: dict[str, zipfile.ZipInfo] = {}
    seen: set[str] = set()
    total = 0
    infos = archive.infolist()
    if len(infos) > MAX_MEMBERS:
        archive.close()
        raise BundleError("ZIP contains too many entries")
    try:
        for info in infos:
            name = _normalized(info)
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                raise BundleError(f"symlink is not allowed: {name}")
            file_type = stat.S_IFMT(mode)
            if file_type and file_type not in (stat.S_IFREG, stat.S_IFDIR):
                raise BundleError(f"special file is not allowed: {name}")
            if info.is_dir() and file_type == stat.S_IFREG or not info.is_dir() and file_type == stat.S_IFDIR:
                raise BundleError(f"inconsistent ZIP entry type: {name}")
            if info.file_size > MAX_FILE_BYTES:
                raise BundleError(f"file exceeds size limit: {name}")
            total += info.file_size
            if total > MAX_UNCOMPRESSED_BYTES:
                raise BundleError("ZIP exceeds uncompressed size limit")
            if name in seen:
                raise BundleError(f"duplicate ZIP path: {name}")
            seen.add(name)
            if _is_metadata(name, info.is_dir(), files):
                continue
            if info.is_dir():
                if name not in ALLOWED_DIRS:
                    raise BundleError(f"unexpected bundle directory: {name}")
            elif name not in files:
                raise BundleError(f"unexpected bundle file: {name}")
            entries[name] = info

        missing = files - entries.keys()
        if missing:
            raise BundleError("missing required bundle files: " + ", ".join(sorted(missing)))
        return archive, entries
    except Exception:
        archive.close()
        raise


def check_bundle(zip_path: Path, tag: str, output_dir: Path | None = None, *, stapled=False) -> None:
    major, minor, patch = parse_tag(tag)
    expected_version = f"{major}.{minor}.{patch}"
    expected_build = str(major * 10000 + minor * 100 + patch)
    archive, entries = inspect_archive(zip_path, stapled=stapled)
    try:
        try:
            plist_data = archive.read(entries[f"{CONTENTS}/Info.plist"])
            plist = loads(plist_data)
        except Exception as exc:
            raise BundleError(f"invalid Info.plist: {exc}") from exc
        if not isinstance(plist, dict):
            raise BundleError("Info.plist root must be a dictionary")
        expected = {
            "CFBundleIdentifier": "com.ga-ut.fsq.diskmap",
            "CFBundleShortVersionString": expected_version,
            "CFBundleVersion": expected_build,
            "CFBundleName": "Gaut Disk Map",
            "CFBundleDisplayName": "Gaut Disk Map",
            "CFBundleExecutable": "GautDiskMap",
            "CFBundlePackageType": "APPL",
            "CFBundleIconFile": "Map.icns",
            "LSMinimumSystemVersion": "13.0",
        }
        for key, value in expected.items():
            if plist.get(key) != value:
                raise BundleError(f"Info.plist {key} must be {value!r}")

        # Reading each member here also forces CRC and decompression checks in verify-only mode.
        for info in archive.infolist():
            if info.is_dir():
                continue
            with archive.open(info) as member:
                while member.read(1024 * 1024):
                    pass

        if output_dir is None:
            return
        if output_dir.exists():
            if output_dir.is_symlink() or not output_dir.is_dir() or any(output_dir.iterdir()):
                raise BundleError("output directory must be new or empty")
        else:
            output_dir.mkdir(parents=True)

        root = output_dir / APP
        root.mkdir()
        for directory in sorted(ALLOWED_DIRS - {f"{APP}/"}):
            (output_dir / directory.rstrip("/")).mkdir(exist_ok=True)
        for name, info in entries.items():
            if info.is_dir():
                continue
            target = output_dir / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(info) as source, target.open("xb") as dest:
                shutil.copyfileobj(source, dest, length=1024 * 1024)
            mode = info.external_attr >> 16
            if mode and stat.S_ISREG(mode):
                target.chmod(stat.S_IMODE(mode) & 0o755)
    finally:
        archive.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stapled", action="store_true", help="require the Apple ticket file")
    parser.add_argument("--verify-only", action="store_true", help="validate without extracting")
    parser.add_argument("zip_path", type=Path)
    parser.add_argument("output_dir_or_tag")
    parser.add_argument("tag", nargs="?")
    args = parser.parse_args(argv)
    if args.stapled and not args.verify_only:
        parser.error("--stapled requires --verify-only")
    if args.verify_only:
        if args.tag is not None:
            parser.error("--verify-only accepts ZIP_PATH TAG")
        output_dir = None
        tag = args.output_dir_or_tag
    else:
        if args.tag is None:
            parser.error("ZIP_PATH EMPTY_OUTPUT_DIRECTORY TAG are required")
        output_dir = Path(args.output_dir_or_tag)
        tag = args.tag
    if not args.verify_only and output_dir is None:
        parser.error("ZIP_PATH EMPTY_OUTPUT_DIRECTORY TAG are required")
    try:
        check_bundle(args.zip_path, tag, output_dir, stapled=args.stapled)
    except (BundleError, OSError, zipfile.BadZipFile) as exc:
        print(f"bundle check failed: {exc}", file=sys.stderr)
        return 1
    print("bundle verified" if args.verify_only else "bundle verified and extracted")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
