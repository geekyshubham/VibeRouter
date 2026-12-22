#!/usr/bin/env python3
"""Takes VibeRouter.app, and nothing else, out of the archive made by the build job.

That job runs package code, so the job with the signing certificate must not let its output touch
anything else. The archive is read once: every entry is checked, then those same entries are written.

Usage: python3 -I scripts/unpack-built-app.py <archive.zip> <folder>     (creates <folder>/VibeRouter.app)
"""
import os
import posixpath
import shutil
import stat
import sys
import tempfile
import zipfile

APP = "VibeRouter.app"
MAX_BYTES = 2 * 1024**3


class Refused(Exception):
    pass


def read(archive: zipfile.ZipFile):
    """Returns folders, files and links by path, or raises when any entry could reach outside the app."""
    folders, files, links, seen = {APP}, {}, {}, set()
    if sum(info.file_size for info in archive.infolist()) > MAX_BYTES:
        raise Refused("The archive is too large.")
    for info in archive.infolist():
        name = info.filename[:-1] if info.is_dir() else info.filename
        parts = name.split("/")
        if parts[0] == "__MACOSX" or parts[-1].startswith("._"):
            continue  # Finder metadata, which would break the signature seal.
        if parts[0] != APP or any(p in ("", ".", "..") for p in parts) or "\\" in name or "\0" in name:
            raise Refused(f"The archive contains a file outside {APP}.")
        # The disk ignores case, so two spellings would be the same file.
        if name.casefold() in seen:
            raise Refused("The archive contains the same file twice.")
        seen.add(name.casefold())
        kind = stat.S_IFMT(info.external_attr >> 16)
        if info.is_dir():
            folders.add(name)
        elif kind == stat.S_IFLNK:
            links[name] = archive.read(info).decode("utf-8")
        elif kind in (0, stat.S_IFREG):
            files[name] = info
        else:
            raise Refused("The archive contains a special file.")
    for name in [*files, *links, *folders]:
        parent = posixpath.dirname(name)
        while parent:
            if any(parent.casefold() == other.casefold() for other in (*links, *files)):
                raise Refused("The archive writes through a link.")
            folders.add(parent)
            parent = posixpath.dirname(parent)
    if len({f.casefold() for f in folders}) != len(folders):
        raise Refused("The archive spells one folder two ways.")
    for target in links.values():
        if not target or target.startswith("/") or "\0" in target:
            raise Refused("The app contains a link that leaves it.")
    if not files:
        raise Refused(f"The archive has no {APP}.")
    return folders, files, links


def unpack(path: str, destination: str) -> None:
    final = os.path.join(destination, APP)
    if os.path.lexists(final):
        raise Refused(f"{APP} already exists there.")
    with tempfile.TemporaryDirectory(dir=destination) as work, zipfile.ZipFile(path) as archive:
        folders, files, links = read(archive)
        for folder in sorted(folders):
            os.makedirs(os.path.join(work, folder), exist_ok=True)
        for name, info in files.items():
            out = os.path.join(work, name)
            with archive.open(info) as source, open(out, "xb") as target:
                shutil.copyfileobj(source, target)
            os.chmod(out, 0o755 if (info.external_attr >> 16) & 0o111 else 0o644)
        # Links come last, so nothing above can have been written through one.
        for name, target in links.items():
            os.symlink(target, os.path.join(work, name))
        root = os.path.realpath(os.path.join(work, APP))
        for name in links:
            try:
                real = os.path.realpath(os.path.join(work, name), strict=True)
            except OSError:
                raise Refused("The app contains a broken link.") from None
            if not real.startswith(root + os.sep):
                raise Refused("The app contains a link that leaves it.")
        os.rename(os.path.join(work, APP), final)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: unpack-built-app.py <archive.zip> <folder>")
    try:
        unpack(sys.argv[1], sys.argv[2])
    except (Refused, zipfile.BadZipFile, UnicodeDecodeError) as error:
        sys.exit(f"::error::{error}")
