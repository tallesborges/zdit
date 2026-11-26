# /// script
# requires-python = ">=3.10"
# dependencies = ["pillow"]
# ///
"""Builds zdit's Material file icons from pinned upstream sources.

Usage:
    uv run tools/material_icons/gen.py <vscode-material-icon-theme> <zed-material-icon-theme>

Both arguments are clones at the commits below (a shallow clone of each is enough):
    git clone --depth 1 https://github.com/material-extensions/vscode-material-icon-theme
    git -C vscode-material-icon-theme fetch --depth 1 origin <UPSTREAM_COMMIT> && checkout it
    (the same for https://github.com/zed-extensions/material-icon-theme)

The icons come from the upstream VS Code theme (MIT). The generic file, folder, and open
folder icons, and the open variant of each named folder, are made the way upstream's own
generator makes them (src/core/generator), from the shapes in its source. The Zed
theme's manifest (Apache-2.0) is only read to check that every name in icons.manifest
gets the icon Zed shows for it. Needs rsvg-convert (Homebrew librsvg).

Writes app/material_icons/icons.bin (each icon as a PNG of ICON_PX, one after another,
so zdit decodes only the icons it shows) and app/material_icons_gen.odin (the offsets
and the lookup tables). With a third argument, also an atlas PNG of all icons there, to
look at.
"""

import io
import json
import re
import subprocess
import sys
from pathlib import Path

from PIL import Image

UPSTREAM_COMMIT = "3bf5135d7cb7c41ffcd1c60c5f6afdb6c6e6cc41"
ZED_COMMIT = "95cc434119c669e0ff65a6bccfd026ec70e16b63"
ICON_PX = 64
COLS = 16
DEFAULT_COLOR = "#90a4ae"  # upstream's default for files and folders (package.json)

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "tools/material_icons/icons.manifest"
BLOB = ROOT / "app/material_icons/icons.bin"
TABLES = ROOT / "app/material_icons_gen.odin"


def die(msg: str) -> None:
    sys.exit(f"gen.py: {msg}")


def head(repo: Path) -> str:
    return subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()


def ts_const(path: Path, name: str) -> str:
    m = re.search(rf"const {name} =\s*'([^']+)'", path.read_text())
    if not m:
        die(f"{path}: no {name}")
    return m.group(1)


def main() -> None:
    if len(sys.argv) not in (3, 4):
        die(__doc__.split("\n\n")[1])
    up, zed = Path(sys.argv[1]), Path(sys.argv[2])
    if head(up) != UPSTREAM_COMMIT:
        die(f"{up} is at {head(up)}, want {UPSTREAM_COMMIT}")
    if head(zed) != ZED_COMMIT:
        die(f"{zed} is at {head(zed)}, want {ZED_COMMIT}")

    gen = up / "src/core/generator"
    closed_path = ts_const(gen / "folderGenerator.ts", "folderIcon")
    open_path = ts_const(gen / "folderGenerator.ts", "folderIconOpen")
    file_path = ts_const(gen / "fileGenerator.ts", "fileIcon")

    def generic(d: str) -> str:
        return f'<svg viewBox="0 0 16 16" xmlns="http://www.w3.org/2000/svg"><path d="{d}" fill="{DEFAULT_COLOR}"/></svg>'

    def upstream_svg(name: str) -> str:
        p = up / "icons" / f"{name}.svg"
        if not p.exists():
            die(f"no icons/{name}.svg upstream")
        return p.read_text()

    def opened(name: str, svg: str) -> str:
        # As upstream's build does: the folder shape swapped for the open one.
        if f'd="{closed_path}"' not in svg:
            die(f"{name}: not the canonical folder shape")
        return svg.replace(f'd="{closed_path}"', f'd="{open_path}"')

    theme = json.loads((zed / "icon_themes/material-icon-theme.json").read_text())["themes"][0]

    def zed_icon(key: str | None) -> str | None:
        if key is None:
            return None
        return Path(theme["file_icons"][key]["path"]).stem if key in theme["file_icons"] else key

    names: list[tuple[str, str]] = []
    exts: list[tuple[str, str]] = []
    dirs: list[tuple[str, str]] = []
    for n, line in enumerate(MANIFEST.read_text().splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        kind, key, icon = line.split()
        if key != key.lower():
            die(f"line {n}: keys are lowercase")
        if kind == "name":
            stems = theme["file_stems"]
            got = zed_icon(stems.get(key) or next((v for k, v in stems.items() if k.lower() == key), None))
            names.append((key, icon))
        elif kind == "ext":
            got = zed_icon(theme["file_suffixes"].get(key))
            exts.append((key, icon))
        elif kind == "dir":
            d = theme["named_directory_icons"].get(key)
            got = Path(d["collapsed"]).stem if d else None
            # Upstream also matches ".x", "_x", "-x", and "__x__"; zdit strips those.
            bare = key.lstrip("._-").removesuffix("__")
            for v in (bare, "." + bare, "_" + bare, "-" + bare, f"__{bare}__"):
                dv = theme["named_directory_icons"].get(v)
                if dv and Path(dv["collapsed"]).stem != icon and v != key:
                    die(f"line {n}: {v} is {Path(dv['collapsed']).stem}, but {key} is {icon}")
            dirs.append((key, icon))
        else:
            die(f"line {n}: unknown kind {kind}")
        if got != icon:
            die(f"line {n}: Zed shows {got} for {kind} {key}, manifest says {icon}")

    # Atlas order: generic icons, file icons, then each folder icon closed and open.
    svgs: dict[str, str] = {"file": generic(file_path), "folder": generic(closed_path), "folder-open": generic(open_path)}
    for _, icon in names + exts:
        svgs.setdefault(icon, upstream_svg(icon))
    for _, icon in dirs:
        if icon not in svgs:
            svg = upstream_svg(icon)
            svgs[icon] = svg
            svgs[icon + "-open"] = opened(icon, svg)
    order = list(svgs)
    index = {name: i for i, name in enumerate(order)}

    rows = (len(order) + COLS - 1) // COLS
    atlas = Image.new("RGBA", (COLS * ICON_PX, rows * ICON_PX), (0, 0, 0, 0))
    blob = bytearray()
    offsets = [0]
    for i, name in enumerate(order):
        png = subprocess.run(
            ["rsvg-convert", "--width", str(ICON_PX), "--height", str(ICON_PX), "--keep-aspect-ratio"],
            input=svgs[name].encode(), capture_output=True, check=True,
        ).stdout
        icon = Image.open(io.BytesIO(png)).convert("RGBA")
        if icon.size != (ICON_PX, ICON_PX):
            die(f"{name}: rendered at {icon.size}")
        atlas.paste(icon, ((i % COLS) * ICON_PX, (i // COLS) * ICON_PX))
        out = io.BytesIO()
        icon.save(out, "PNG", optimize=True)
        blob += out.getvalue()
        offsets.append(len(blob))
    BLOB.parent.mkdir(parents=True, exist_ok=True)
    BLOB.write_bytes(blob)
    if len(sys.argv) == 4:
        atlas.save(sys.argv[3], optimize=True)

    def table(name: str, pairs: list[tuple[str, str]]) -> str:
        body = "".join(f'\t{{"{k}", {index[v]}}}, // {v}\n' for k, v in sorted(pairs, key=lambda p: p[0].encode()))
        return f"@(rodata)\n{name} := [?]Material_Key{{\n{body}}}\n"

    names_list = "".join(f'\t"{n}",\n' for n in order)
    TABLES.write_text(
        "// Generated by tools/material_icons/gen.py from tools/material_icons/icons.manifest.\n"
        "// Do not edit. Sources and licenses: app/material_icons/LICENSE.\n"
        "package main\n\n"
        f"MATERIAL_ICON_PX :: {ICON_PX}\n"
        f"MATERIAL_ICON_COLS :: {COLS}\n"
        f"MATERIAL_ICON_COUNT :: {len(order)}\n"
        f"MATERIAL_FILE :: {index['file']}\n"
        f"MATERIAL_FOLDER :: {index['folder']} // the open variant of a folder icon follows it\n\n"
        "// Icon i is the PNG at icons.bin[MATERIAL_ICON_OFFSETS[i]:MATERIAL_ICON_OFFSETS[i + 1]].\n"
        f"@(rodata)\nMATERIAL_ICON_OFFSETS := [MATERIAL_ICON_COUNT + 1]u32{{{', '.join(map(str, offsets))}}}\n\n"
        "// Icon names, in atlas order.\n"
        f"@(rodata)\nMATERIAL_ICON_NAMES := [MATERIAL_ICON_COUNT]string{{\n{names_list}}}\n\n"
        "// Sorted by key, for binary search. Folder entries give the closed icon.\n"
        + table("MATERIAL_BY_NAME", names) + "\n"
        + table("MATERIAL_BY_EXT", exts) + "\n"
        + table("MATERIAL_BY_DIR", dirs)
    )
    print(f"{len(order)} icons, {len(names)} names, {len(exts)} extensions, {len(dirs)} folders")
    print(f"wrote {BLOB.relative_to(ROOT)} ({BLOB.stat().st_size} bytes) and {TABLES.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
