#!/usr/bin/env python3
"""Checks that unpack-built-app.py accepts a normal app and refuses archives that reach outside it."""
import importlib.util
import os
import stat
import tempfile
import warnings
import zipfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("unpacker", Path(__file__).with_name("unpack-built-app.py"))
unpacker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(unpacker)
warnings.simplefilter("ignore")  # zipfile warns about the duplicate names made on purpose.

FILE, LINK, PIPE = stat.S_IFREG | 0o755, stat.S_IFLNK | 0o777, stat.S_IFIFO | 0o644
A = "VibeRouter.app/"
plist = (A + "Contents/Info.plist", "x", FILE)
framework = [(A + "F/Versions/B/F", "bin", FILE), (A + "F/Versions/Current", "B", LINK), (A + "F/F", "Versions/Current/F", LINK)]

good = {"plain": [plist], "framework links": [plist, *framework], "Finder metadata": [plist, ("__MACOSX/x", "y", FILE), (A + "Contents/._Info.plist", "y", FILE)]}
bad = {
    "file beside the app": [plist, ("scripts/sign-app.sh", "x", FILE)],
    "parent path": [plist, (A + "../scripts/sign-app.sh", "x", FILE)],
    "absolute path": [plist, ("/tmp/escaped", "x", FILE)],
    "similar name": [plist, ("VibeRouter.app.evil/x", "x", FILE)],
    "no app": [("other/x", "x", FILE)],
    "app is a link": [("VibeRouter.app", "/tmp", LINK)],
    "absolute link": [plist, (A + "x", "/etc", LINK)],
    "link out": [plist, (A + "x", "../..", LINK)],
    "link ending in dots": [plist, (A + "Contents/x", "../..", LINK)],
    "link out through a link": [plist, (A + "a/b/c", "x", FILE), (A + "l", "a/b", LINK), (A + "m", "l/../../../..", LINK)],
    "file written through a link": [plist, (A + "d", "..", LINK), (A + "d/sign-app.sh", "x", FILE)],
    "same name twice": [plist, (A + "d", "..", LINK), (A + "d", "x", FILE)],
    "same name, other case": [plist, (A + "D", "..", LINK), (A + "d/x", "x", FILE)],
    "broken link": [plist, (A + "x", "missing", LINK)],
    "link loop": [plist, (A + "x", "y", LINK), (A + "y", "x", LINK)],
    "pipe": [plist, (A + "p", "", PIPE)],
}
for expected, cases in ((True, good), (False, bad)):
    for name, entries in cases.items():
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder, "checkout")
            target.mkdir()
            with zipfile.ZipFile(f"{folder}/a.zip", "w") as archive:
                for path, data, mode in entries:
                    info = zipfile.ZipInfo(path)
                    info.create_system, info.external_attr = 3, mode << 16
                    archive.writestr(info, data)
            try:
                unpacker.unpack(f"{folder}/a.zip", str(target))
                accepted = True
            except unpacker.Refused:
                accepted = False
            assert accepted == expected, name
            assert os.listdir(target) == (["VibeRouter.app"] if expected else []), name
            assert sorted(os.listdir(folder)) == ["a.zip", "checkout"], name
print(f"unpack-built-app: {len(good)} accepted, {len(bad)} refused")
