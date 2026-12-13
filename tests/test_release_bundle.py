#!/usr/bin/env python3
import os
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "packaging" / "release"))
import check_bundle  # noqa: E402


APP = "Gaut Disk Map.app"
FILES = {
    f"{APP}/Contents/Info.plist": plistlib.dumps({
        "CFBundleIdentifier": "com.ga-ut.fsq.diskmap",
        "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "10203",
        "CFBundleName": "Gaut Disk Map",
        "CFBundleDisplayName": "Gaut Disk Map",
        "CFBundleExecutable": "GautDiskMap",
        "CFBundlePackageType": "APPL",
        "CFBundleIconFile": "Map.icns",
        "LSMinimumSystemVersion": "13.0",
    }),
    f"{APP}/Contents/MacOS/GautDiskMap": b"fake executable",
    f"{APP}/Contents/Resources/Map.icns": b"fake icon",
    f"{APP}/Contents/Resources/LICENSE": b"license",
    f"{APP}/Contents/_CodeSignature/CodeResources": b"signature metadata",
}
DIRS = [f"{APP}/", f"{APP}/Contents/", f"{APP}/Contents/MacOS/",
        f"{APP}/Contents/Resources/", f"{APP}/Contents/_CodeSignature/"]


def make_zip(path: Path, files=None, extra=(), symlink=False, symlink_sidecar=False):
    files = dict(FILES if files is None else files)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for directory in DIRS:
            archive.writestr(directory, b"")
        for name, data in files.items():
            archive.writestr(name, data)
        for name, data in extra:
            archive.writestr(name, data)
        if symlink:
            info = zipfile.ZipInfo(f"{APP}/Contents/MacOS/link")
            info.create_system = 3
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, b"GautDiskMap")
        if symlink_sidecar:
            info = zipfile.ZipInfo(f"{APP}/Contents/._Info.plist")
            info.create_system = 3
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, b"Info.plist")


class ReleaseBundleTests(unittest.TestCase):
    def test_validates_and_extracts_allowlisted_bundle(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            archive = temp / "valid.zip"
            output = temp / "out"
            output.mkdir()
            make_zip(archive)
            check_bundle.check_bundle(archive, "v1.2.3", output)
            self.assertEqual((output / APP / "Contents/MacOS/GautDiskMap").read_bytes(), b"fake executable")
            self.assertEqual((output / APP / "Contents/_CodeSignature/CodeResources").read_bytes(), b"signature metadata")

    def test_verify_only_does_not_extract(self):
        with tempfile.TemporaryDirectory() as temp:
            archive = Path(temp) / "valid.zip"
            make_zip(archive)
            check_bundle.check_bundle(archive, "v1.2.3")

    def test_rejects_unexpected_paths_symlinks_and_duplicate_paths(self):
        cases = []
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            unexpected = temp / "unexpected.zip"
            make_zip(unexpected, extra=[(f"{APP}/Contents/evil", b"x")])
            cases.append(unexpected)
            link = temp / "link.zip"
            make_zip(link, symlink=True)
            cases.append(link)
            sidecar_link = temp / "sidecar-link.zip"
            make_zip(sidecar_link, symlink_sidecar=True)
            cases.append(sidecar_link)
            macosx_payload = temp / "macosx-extra.zip"
            make_zip(macosx_payload, extra=[("__MACOSX/unexpected/file", b"x")])
            cases.append(macosx_payload)
            fake_sidecar = temp / "fake-sidecar.zip"
            make_zip(fake_sidecar, extra=[(f"{APP}/Contents/._extra", b"x")])
            cases.append(fake_sidecar)
            duplicate = temp / "duplicate.zip"
            make_zip(duplicate, extra=[(f"{APP}/Contents/Info.plist", FILES[f"{APP}/Contents/Info.plist"])])
            cases.append(duplicate)
            for archive in cases:
                with self.subTest(archive=archive.name), self.assertRaises(check_bundle.BundleError):
                    check_bundle.check_bundle(archive, "v1.2.3")

    def test_accepts_only_matching_appledouble_sidecars(self):
        with tempfile.TemporaryDirectory() as temp:
            archive_path = Path(temp) / "sidecars.zip"
            make_zip(archive_path, extra=[
                (f"{APP}/Contents/._Info.plist", b"AppleDouble"),
                (f"__MACOSX/{APP}/Contents/._Info.plist", b"AppleDouble"),
                ("__MACOSX/", b""),
            ])
            archive, entries = check_bundle.inspect_archive(archive_path)
            archive.close()
            self.assertTrue(check_bundle.REQUIRED_FILES.issubset(entries))

    def test_ticket_is_required_only_in_the_final_archive(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.zip"
            make_zip(path)
            with self.assertRaises(check_bundle.BundleError):
                check_bundle.check_bundle(path, "v1.2.3", stapled=True)
            make_zip(path, extra=[(f"{APP}/Contents/CodeResources", b"ticket"),
                                  (f"{APP}/Contents/._CodeResources", b"sidecar")])
            with self.assertRaises(check_bundle.BundleError):
                check_bundle.check_bundle(path, "v1.2.3")
            check_bundle.check_bundle(path, "v1.2.3", stapled=True)

    def test_rejects_bad_plist_version_and_nonempty_destination(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            bad_build = dict(FILES)
            plist = plistlib.loads(bad_build[f"{APP}/Contents/Info.plist"])
            plist["CFBundleVersion"] = "5"
            bad_build[f"{APP}/Contents/Info.plist"] = plistlib.dumps(plist)
            archive = temp / "bad-version.zip"
            make_zip(archive, bad_build)
            with self.assertRaises(check_bundle.BundleError):
                check_bundle.check_bundle(archive, "v1.2.3")

            valid = temp / "valid.zip"
            make_zip(valid)
            occupied = temp / "occupied"
            occupied.mkdir()
            (occupied / "keep").write_text("data")
            with self.assertRaises(check_bundle.BundleError):
                check_bundle.check_bundle(valid, "v1.2.3", occupied)

    def test_rejects_bad_tags_and_legacy_archive_paths_are_allowlisted(self):
        for tag in ("1.2.3", "v01.2.3", "v0.0.0", "v10000.0.0", "v1.100.0"):
            with self.subTest(tag=tag), self.assertRaises(check_bundle.BundleError):
                check_bundle.parse_tag(tag)

        legacy = ROOT / "dist" / "gaut-disk-map-preview.zip"
        if legacy.exists():
            archive, entries = check_bundle.inspect_archive(legacy)
            archive.close()
            self.assertTrue(check_bundle.REQUIRED_FILES.issubset(entries))

    @unittest.skipUnless(sys.platform == "darwin", "GUI packaging requires macOS tools")
    def test_real_gui_package_from_gui_script(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            output = temp / "Gaut-Disk-Map-1.2.3-macOS-test.zip"
            env = dict(os.environ, FSQ_RELEASE_TAG="v1.2.3", FSQ_GUI_OUTPUT=str(output))
            subprocess.run([str(ROOT / "packaging" / "gui.sh")], cwd=ROOT, env=env, check=True)
            extracted = temp / "checker-output"
            subprocess.run([
                sys.executable, "-I", str(ROOT / "packaging" / "release" / "check_bundle.py"),
                str(output), str(extracted), "v1.2.3",
            ], cwd=ROOT, check=True)
            subprocess.run([
                sys.executable, "-I", str(ROOT / "packaging" / "release" / "check_bundle.py"),
                "--verify-only", str(output), "v1.2.3",
            ], cwd=ROOT, check=True)


if __name__ == "__main__":
    unittest.main()
