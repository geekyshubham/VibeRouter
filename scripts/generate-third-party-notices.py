#!/usr/bin/env python3
"""Write the licence notices for everything that ships inside VibeRouter.app.

usage: generate-third-party-notices.py <output file>

Runs as part of the bundle build, after the backend and the Swift app are built, because it reads
the licence files those builds downloaded. A component without one stops the build.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BACKEND = ROOT / "third_party/CLIProxyAPI"
CONSOLE = ROOT / "management-ui"
CHECKOUTS = ROOT / "src/.build/checkouts"
LICENCE_FILE = re.compile(r"^(licen[cs]e|copying|notice|copyright|unlicense)", re.I)

# Yams contains LibYAML but not its notice.
LIBYAML = """Copyright (c) 2017-2020 Ingy döt Net
Copyright (c) 2006-2016 Kirill Simonov

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
of the Software, and to permit persons to whom the Software is furnished to do
so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""


def notice(name: str, folder: Path) -> tuple[str, str]:
    files = sorted(p for p in folder.iterdir() if p.is_file() and LICENCE_FILE.match(p.name)) if folder.is_dir() else []
    if not files:
        sys.exit(f"No licence file for {name} in {folder}. Its notice has to ship with the app.")
    return name, "\n\n".join(p.read_text(encoding="utf-8", errors="replace").strip() for p in files)


def go_modules() -> list[tuple[str, str]]:
    """Modules with at least one package linked into the backend, not everything in go.mod."""
    environment = {**os.environ, "CGO_ENABLED": "0", "GOOS": "darwin"}
    listing = subprocess.run(
        ["go", "list", "-deps", "-f", "{{with .Module}}{{if not .Main}}{{.Path}}\t{{.Version}}\t{{.Dir}}{{end}}{{end}}", "./cmd/server"],
        cwd=BACKEND, env=environment, check=True, capture_output=True, text=True,
    ).stdout
    modules = sorted({line for line in listing.splitlines() if line})
    if not modules:
        sys.exit("Could not list the backend's Go modules.")
    goroot = subprocess.run(["go", "env", "GOROOT"], check=True, capture_output=True, text=True).stdout.strip()
    # Homebrew keeps the licence next to libexec instead of inside it.
    go_folder = next((p for p in (Path(goroot), Path(goroot).parent) if (p / "LICENSE").exists()), Path(goroot))
    return [notice("Go standard library", go_folder)] + [
        notice(f"{path} {version}", Path(folder)) for path, version, folder in (line.split("\t") for line in modules)
    ]


def console_packages() -> list[tuple[str, str]]:
    packages = json.loads((CONSOLE / "package-lock.json").read_text())["packages"]
    return [notice(f"{path.removeprefix('node_modules/')} {info['version']}", CONSOLE / path)
            for path, info in sorted(packages.items()) if path and not info.get("dev")]


def main() -> None:
    sections = [
        ("Backend", [notice("CLIProxyAPI (modified)", BACKEND)] + go_modules()),
        ("App", [notice("Sparkle", CHECKOUTS / "Sparkle"), notice("Yams", CHECKOUTS / "Yams"), ("LibYAML, part of Yams", LIBYAML)]),
        ("Management console, including the Geist fonts", console_packages()),
    ]
    lines = ["VibeRouter includes the software and fonts below. Each is used under its own licence.",
             "Product names and logos of AI providers belong to their owners."]
    for title, notices in sections:
        lines += ["", "=" * 78, title, "=" * 78]
        for name, text in notices:
            lines += ["", "-" * 78, name, "-" * 78, "", text]
    Path(sys.argv[1]).write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Third-party notices: {sum(len(n) for _, n in sections)} components")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main()
