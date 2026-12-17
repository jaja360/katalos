#!/usr/bin/env python3
"""Reconcile one downloaded ROM set into the RomM library using hardlinks.

The library (``roms/<slug>/``) holds hardlinks to the files in
``downloads/complete/-games/<system>/``.  When a set is updated, the download
folder may contain new inodes, renamed files, or removed files. This tool
previews the deduplicated selection and can apply it without copying data.

Usage:
    python3 scripts/sync_system.py "<download folder name>" [--apply]
    python3 scripts/sync_system.py --all [--apply]

Batch mode only reports systems with changes, including new platforms. It skips
systems without a completed download folder or any eligible source files.

Without ``--apply``, the preview is read-only. Verify the download set is
complete before applying. ``--apply`` renders and runs fresh scripts in Docker.
The plan also prunes empty game folders within each synced platform.
Incomplete sets, bad dumps, unidentified TOSEC images, and selected pre-release
and test builds are excluded from the library, not from the seeded downloads.

Update an existing console:
    1. Verify the new set is complete in qBittorrent and its folder under
       ``downloads/complete/-games/`` is no longer changing.
    2. Preview with the exact folder name and no ``--apply``. Review removals
       and make sure you have a recent backup or snapshot before applying.
    3. Run with ``--apply`` to update the library, then run a Quick Scan for
       that platform in RomM.

Add a console to RomM:
    1. Verify the set is complete. If its exact folder name isn't listed by
       ``--list-systems``, add it to ``SYSTEMS`` with the slug RomM expects
       and the layout that matches the downloaded files.
    2. Preview the named system without ``--apply``. A new platform should
       show only additions. Keep the downloads and library on the same
       filesystem for hardlinks.
    3. Run the same named sync with ``--apply`` to create the platform folder
       and add the links, then run a New Platforms scan in RomM.
"""

import argparse
import re
import shlex
import subprocess
import sys
import tempfile
import unicodedata
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

DOWNLOADS_ROOT = Path("/mnt/bertha/medias/downloads/complete/-games")
LIBRARY_ROOT = Path("/mnt/bertha/medias/romm/roms")

# How a download folder is laid out on disk (see SystemSpec.mode):
#   flat       - top-level files; numbered archives can be grouped per game
#   multi      - top-level files with conservative updates for existing titles
#   x68k       - one subfolder per game, each holding several disk images
#   fairchild  - games nested in ChaFRen/ChaFRen/ and only *.chf are games
Mode = Literal["flat", "multi", "x68k", "fairchild"]

# ---------------------------------------------------------------------------
# Region handling
# ---------------------------------------------------------------------------

REGION_ALIASES = {
    "world": "world",
    "usa": "usa",
    "us": "usa",
    "europe": "europe",
    "uk": "europe",
    "eu": "europe",
    "japan": "japan",
    "jp": "japan",
}

KNOWN_REGION_TOKENS = frozenset(
    {
        "world",
        "usa",
        "us",
        "europe",
        "uk",
        "eu",
        "japan",
        "jp",
        "asia",
        "korea",
        "china",
        "brazil",
        "australia",
        "canada",
        "france",
        "germany",
        "spain",
        "italy",
        "netherlands",
        "sweden",
        "russia",
        "taiwan",
        "mexico",
        "argentina",
        "portugal",
        "poland",
        "norway",
        "denmark",
        "finland",
        "hungary",
        "czech",
        "hong kong",
        "new zealand",
    }
)

REGION_PRIORITY: dict[str, tuple[str, ...]] = {
    "us": ("world", "usa", "europe", "japan"),
    "eu": ("world", "europe", "usa", "japan"),
    "jp": ("world", "japan", "usa", "europe"),
}

EU_SYSTEMS = frozenset(
    {
        "amiga",
        "amiga-cd32",
        "atari-st",
        "c64",
        "c-plus-4",
        "vic-20",
        "zxs",
        "acorn-archimedes",
        "bbcmicro",
        "sinclair-ql",
        "sam-coupe",
        "oric",
        "thomson-mo5",
        "atari8bit",
        "atari800",
        "memotech-mtx",
        "ti-994a",
        "trs-80-color-computer",
    }
)

JP_SYSTEMS = frozenset(
    {
        "sharp-x68000",
        "x1",
        "sharp-mz-2200",
        "hitachi-s1",
        "msx",
        "msx2",
        "pc-9800-series",
        "pc-fx",
        "tg16",
        "turbografx-cd",
        "supergrafx",
        "wonderswan",
        "wonderswan-color",
        "neo-geo-pocket",
        "neo-geo-pocket-color",
    }
)

# ---------------------------------------------------------------------------
# Filesystem / naming rules
# ---------------------------------------------------------------------------

JUNK_EXTENSIONS = frozenset(
    {
        "!qb",  # qBittorrent partial download suffix
        "txt",
        "log",
        "dat",
        "jpg",
        "jpeg",
        "png",
        "gif",
        "pdf",
        "sha1",
        "md5",
        "sfv",
        "xml",
        "nfo",
        "url",
        "ini",
        "cfg",
        "sav",
        "sh",
        "bat",
        "cmd",
        "diz",
        "doc",
    }
)

NON_GAME_PATTERN = re.compile(
    r"\(\s*(program|applications?|application systems|utilities?|utility|"
    r"productivity|coverdisk[^)]*|magazine|diskmag|bios|firmware|driver)\b",
    re.IGNORECASE,
)
TAG_PATTERN = re.compile(r"\(([^)]*)\)|\[([^\]]*)\]")
EXCLUDED_RELEASE_TAG = re.compile(
    r"^(?:(?:beta|demo|proto(?:type)?)(?=\b|\d)|(?:debug|preview|sample|test)\b)",
    re.IGNORECASE,
)
EXCLUDED_DUMP_TAG = re.compile(r"b\d*|not complete", re.IGNORECASE)
PART_PATTERN = re.compile(
    r"^\s*(diskette|disk|disc|side|tape)s?\s*([0-9]+|[a-z])\b", re.IGNORECASE
)
BAD_DUMP_PATTERN = re.compile(
    r"^\(b\d*\)$|^\(h\d*\)$|^\(t\d*\)$|^\(o\d*\)$|^\(u\)$|^\(f\d*\)$",
    re.IGNORECASE,
)
DEMO_PATTERN = re.compile(r"demo|proto|beta|alpha|sample|preview|unl\b", re.IGNORECASE)
X68K_DEMO_TAG = re.compile(r"\s+\((?:demo|beta)\b[^)]*\)", re.IGNORECASE)
ALT_PATTERN = re.compile(r"^\s*alt", re.IGNORECASE)
VERSION_PATTERN = re.compile(r"(?:rev|v|r)\s*([0-9]+(?:\.[0-9]+)?)", re.IGNORECASE)


@dataclass(frozen=True)
class SystemSpec:
    """How a download folder maps into the library."""

    slug: str
    mode: Mode
    subdir: str | None = None


SYSTEMS: dict[str, SystemSpec] = {
    "Acorn - Archimedes": SystemSpec("acorn-archimedes", "multi"),
    "Apple - Bandai - Pippin": SystemSpec("apple-pippin", "flat"),
    "Apple - II (A2R)": SystemSpec("appleii", "multi"),
    "Apple - I (Tapes)": SystemSpec("apple", "flat"),
    "Arduboy Inc - Arduboy": SystemSpec("arduboy", "flat"),
    "Atari - Atari 2600": SystemSpec("atari2600", "flat"),
    "Atari - 5200": SystemSpec("atari5200", "flat"),
    "Atari - 7800 (BIN)": SystemSpec("atari7800", "flat"),
    "Atari - 8-bit Family": SystemSpec("atari8bit", "multi"),
    "Atari - Jaguar (J64)": SystemSpec("jaguar", "flat"),
    "Atari - Lynx (LYX)": SystemSpec("lynx", "flat"),
    "Atari ST - Games": SystemSpec("atari-st", "multi", "roms"),
    "Bally - Astrocade": SystemSpec("astrocade", "flat"),
    "Bandai - WonderSwan": SystemSpec("wonderswan", "flat"),
    "Bandai - WonderSwan Color": SystemSpec("wonderswan-color", "flat"),
    "Benesse - Pocket Challenge V2": SystemSpec("pocket-challenge-v2", "flat"),
    "Benesse - Pocket Challenge W": SystemSpec("pocket-challenge-w", "flat"),
    "Bit Corporation - Gamate": SystemSpec("gamate", "flat"),
    "Casio - Loopy (BigEndian)": SystemSpec("casio-loopy", "flat"),
    "Casio - PV-1000": SystemSpec("casio-pv-1000", "flat"),
    "Coleco - ColecoVision": SystemSpec("colecovision", "flat"),
    "Commodore - Amiga": SystemSpec("amiga", "flat"),
    "Commodore - Amiga CD32": SystemSpec("amiga-cd32", "flat"),
    "Commodore - Commodore 64": SystemSpec("c64", "flat"),
    "Commodore - Plus-4": SystemSpec("c-plus-4", "flat"),
    "Commodore - VIC-20": SystemSpec("vic-20", "flat"),
    "Emerson - Arcadia 2001": SystemSpec("arcadia-2001", "flat"),
    "Entex - Adventure Vision": SystemSpec("adventure-vision", "flat"),
    "Epoch - Game Pocket Computer": SystemSpec("epoch-game-pocket-computer", "flat"),
    "Epoch - Super Cassette Vision": SystemSpec("epoch-super-cassette-vision", "flat"),
    "Fairchild Channel F - GoodChaF  v3.13 - Complete": SystemSpec(
        "fairchild-channel-f", "fairchild", "ChaFRen/ChaFRen"
    ),
    "Funtech - Super Acan": SystemSpec("super-acan", "flat"),
    "GamePark - GP32": SystemSpec("gp32", "flat"),
    "GCE - Vectrex": SystemSpec("vectrex", "flat"),
    "GoodCoCo 3.21 (-17)_GoodMerged_torrent7zipped": SystemSpec(
        "trs-80-color-computer", "flat"
    ),
    "Hartung - Game Master": SystemSpec("hartung", "flat"),
    "Hitachi - S1 (Waveform)": SystemSpec("hitachi-s1", "multi"),
    "Interton - VC 4000": SystemSpec("interton-vc-4000", "flat"),
    "LeapFrog - Explorer": SystemSpec("leapfrog-explorer", "flat"),
    "Magnavox - Odyssey 2": SystemSpec("odyssey-2", "flat"),
    "Mattel - Hyperscan": SystemSpec("hyperscan", "flat"),
    "Mattel - Intellivision": SystemSpec("intellivision", "flat"),
    "Memotech MTX": SystemSpec("memotech-mtx", "flat"),
    "Microsoft - MSX": SystemSpec("msx", "flat"),
    "Microsoft - MSX2": SystemSpec("msx2", "flat"),
    "Miles Gordon Sam Coupe": SystemSpec("sam-coupe", "flat"),
    "NEC - PC-98": SystemSpec("pc-9800-series", "flat"),
    "NEC - PC Engine CD & TurboGrafx CD": SystemSpec("turbografx-cd", "flat"),
    "NEC - PC Engine SuperGrafx": SystemSpec("supergrafx", "flat"),
    "NEC - PC Engine - TurboGrafx-16": SystemSpec("tg16", "flat"),
    "NEC - PC-FX & PC-FXGA": SystemSpec("pc-fx", "flat"),
    "Nintendo - Family Computer Disk System (FDS)": SystemSpec("fds", "flat"),
    "Nintendo - Game Boy": SystemSpec("gb", "flat"),
    "Nintendo - Game Boy Advance": SystemSpec("gba", "flat"),
    "Nintendo - Game Boy Color": SystemSpec("gbc", "flat"),
    "Nintendo - Game & Watch": SystemSpec("g-and-w", "flat"),
    "Nintendo - Nintendo 64 (BigEndian)": SystemSpec("n64", "flat"),
    "Nintendo - Nintendo DS (Decrypted)": SystemSpec("nds", "flat"),
    "Nintendo - Nintendo DSi (Digital) (CDN) (Decrypted)": SystemSpec(
        "nintendo-dsi", "flat"
    ),
    "Nintendo - Nintendo Entertainment System (Headered)": SystemSpec("nes", "flat"),
    "Nintendo - Pokemon Mini": SystemSpec("pokemon-mini", "flat"),
    "Nintendo - Super Nintendo Entertainment System": SystemSpec("snes", "flat"),
    "Nintendo - Virtual Boy": SystemSpec("virtualboy", "flat"),
    "Nokia - N-Gage": SystemSpec("ngage", "flat"),
    "Ouya - Ouya": SystemSpec("ouya", "flat"),
    "Palm OS": SystemSpec("palm-os", "flat"),
    "Panasonic - 3DO Interactive Multiplayer": SystemSpec("3do", "flat"),
    "Philips - Videopac+": SystemSpec("videopac-g7400", "flat"),
    "RCA - Studio II": SystemSpec("rca-studio-ii", "flat"),
    "Sega - Beena": SystemSpec("beena", "flat"),
    "Sega - Game Gear": SystemSpec("gamegear", "flat"),
    "Sega - Master System - Mark III": SystemSpec("sms", "flat"),
    "Sega - Mega CD & Sega CD (2025-01-21)": SystemSpec("segacd", "flat"),
    "Sega - Mega Drive - Genesis": SystemSpec("genesis", "flat"),
    "Sega - PICO": SystemSpec("sega-pico", "flat"),
    "Sega - SG-1000": SystemSpec("sg1000", "flat"),
    "Sharp - MZ-2200 (Waveform)": SystemSpec("sharp-mz-2200", "flat"),
    "Sharp - X1 (Waveform)": SystemSpec("x1", "flat"),
    "Sharp X68000": SystemSpec("sharp-x68000", "x68k"),
    "Sinclair - ZX Spectrum +3": SystemSpec("zxs", "flat"),
    "SNK - Neo Geo CD": SystemSpec("neo-geo-cd", "flat"),
    "SNK - NeoGeo Pocket": SystemSpec("neo-geo-pocket", "flat"),
    "SNK - NeoGeo Pocket Color": SystemSpec("neo-geo-pocket-color", "flat"),
    "Sony - PlayStation": SystemSpec("psx", "multi"),
    "Texas Instruments - TI-99-4A (A2R)": SystemSpec("ti-994a", "flat"),
    "Thomson MO5": SystemSpec("thomson-mo5", "flat"),
    "Tiger - Game.com": SystemSpec("game-dot-com", "flat"),
    "Tiger - Gizmondo": SystemSpec("gizmondo", "flat"),
    "Toshiba - Visicom": SystemSpec("vis", "flat"),
    "VM Labs - NUON (Digital)": SystemSpec("nuon", "flat"),
    "VTech - CreatiVision": SystemSpec("creativision", "flat"),
    "VTech - V.Smile": SystemSpec("vsmile", "flat"),
    "Watara - Supervision": SystemSpec("supervision", "flat"),
    "Welback - Mega Duck": SystemSpec("mega-duck-slash-cougar-boy", "flat"),
    "ZAPiT Games - Game Wave Family Entertainment System": SystemSpec(
        "game-wave", "flat"
    ),
    "Zeebo - Zeebo": SystemSpec("zeebo", "flat"),
}


@dataclass(frozen=True)
class SourceFile:
    """A candidate file from the download folder."""

    name: str
    path: Path
    folder_hint: str | None = None


@dataclass
class Plan:
    """Desired changes to apply to the library."""

    slug: str
    mode: Mode
    keep: int = 0
    relink: dict[Path, Path] = field(default_factory=dict)
    add: dict[Path, Path] = field(default_factory=dict)
    move: dict[Path, tuple[Path, Path]] = field(default_factory=dict)
    remove: list[Path] = field(default_factory=list)
    empty_dirs: list[str] = field(default_factory=list)
    desired: dict[str, SourceFile] = field(default_factory=dict)


# ---------------------------------------------------------------------------
# Naming helpers
# ---------------------------------------------------------------------------


def is_bios_file(name: str) -> bool:
    lowered = name.lower()
    return lowered.startswith("[bios]") or lowered in {"bios.7z", "bios.zip"}


def is_rom_file(name: str) -> bool:
    """Return True if ``name`` looks like a game file worth importing."""
    if name.startswith("."):
        return False
    if is_bios_file(name):
        return False
    extension = name.rsplit(".", 1)[-1].lower() if "." in name else ""
    if extension in JUNK_EXTENSIONS:
        return False
    return NON_GAME_PATTERN.search(name) is None


def stem(name: str) -> str:
    return Path(name).stem


def is_excluded_variant(name: str) -> bool:
    """Match known filename markers rather than words in a game's title."""
    if name.casefold().startswith("zzz-unk-"):
        return True
    for match in TAG_PATTERN.finditer(stem(name)):
        release, dump = match.groups()
        if release is not None and EXCLUDED_RELEASE_TAG.match(release.strip()):
            return True
        if dump is not None and EXCLUDED_DUMP_TAG.fullmatch(dump.strip()):
            return True
    return False


def title_text(name: str) -> str:
    """Raw title: the text before the first parenthetical tag."""
    return re.split(r"\s+\(", stem(name), maxsplit=1)[0].strip()


def group_key(name: str) -> str:
    """Generic key for grouping versions of the same game.

    Handles common catalogue spelling drift without per-game rules: casing,
    ``&`` vs ``+`` (bundle naming), spaces/hyphens/underscores, and minor
    punctuation.  ``+`` is preserved so genuinely different products such as
    "Card e-Reader" and "Card e-Reader+" stay separate.
    """
    text = unicodedata.normalize("NFKC", title_text(name)).casefold()
    text = text.replace("&", "+")
    text = re.sub(r"[\s\-_]+", "", text)
    return re.sub(r"[!.,'\"`]+", "", text)


def tags_of(text: str) -> list[str]:
    return [
        match.group(1) if match.group(1) is not None else f"({match.group(2)})"
        for match in TAG_PATTERN.finditer(text)
    ]


def part_keys(text: str) -> list[tuple[str, str]]:
    """Extract (kind, number) pairs such as ('d', '1') or ('s', 'a')."""
    keys: list[tuple[str, str]] = []
    for tag in re.findall(r"\(([^)]*)\)", text):
        match = PART_PATTERN.match(tag)
        if match:
            keys.append((match.group(1).lower()[0], match.group(2).lower()))
    return keys


def region_priority(slug: str) -> tuple[str, ...]:
    if slug in JP_SYSTEMS:
        return REGION_PRIORITY["jp"]
    if slug in EU_SYSTEMS:
        return REGION_PRIORITY["eu"]
    return REGION_PRIORITY["us"]


def region_score(text: str, slug: str) -> int:
    regions: set[str] = set()
    for tag in re.findall(r"\(([^)]*)\)", text):
        tokens = [token.strip().lower() for token in tag.split(",")]
        if tokens and all(token in KNOWN_REGION_TOKENS for token in tokens):
            regions.update(REGION_ALIASES.get(token, token) for token in tokens)
    if not regions:
        return 0
    priority = region_priority(slug)
    best = max(
        100 - 20 * priority.index(region) if region in priority else 10
        for region in regions
    )
    return best + 3 * (len(regions) - 1)


def main_score(name: str, slug: str) -> float:
    """Score a candidate; higher is better.

    Prefer releases over demos/protos, good dumps, then region, then a newer
    revision, then fewer Alt versions and fewer tags.
    """
    text = stem(name)
    tags = tags_of(text)
    joined = " ".join(tags)
    score = 0.0

    if has_demo_tag(name):
        score -= 10_000
    if BAD_DUMP_PATTERN.search("".join(tags)):
        score -= 2_000

    score += region_score(text, slug)

    versions = VERSION_PATTERN.findall(joined)
    if versions:
        score += min(max(float(value) for value in versions), 50) * 10

    score -= 40 * sum(1 for tag in tags if ALT_PATTERN.match(tag))
    score -= 5 * len(tags)
    return score


def has_demo_tag(name: str) -> bool:
    """Return whether a filename has a demo, prototype, or pre-release tag."""
    return bool(DEMO_PATTERN.search(" ".join(tags_of(stem(name)))))


def common_suffix(chosen: list[SourceFile]) -> str:
    """Parenthesised tags shared by every chosen disc (excludes part/alt tags)."""
    names = [item.name for item in chosen]

    def meaningful_tags(name: str) -> list[str]:
        return [
            tag
            for tag in tags_of(stem(name))
            if not PART_PATTERN.match(tag.strip("()"))
            and not ALT_PATTERN.match(tag)
            and not tag.startswith("(")
        ]

    shared = set.intersection(*(set(meaningful_tags(n)) for n in names))
    ordered: list[str] = []
    for tag in tags_of(stem(names[0])):
        if tag in shared and tag not in ordered:
            ordered.append(tag)
    return "".join(f" ({tag})" for tag in ordered)


# ---------------------------------------------------------------------------
# Source discovery and desired selection
# ---------------------------------------------------------------------------


def _collect_x68k(root: Path) -> list[SourceFile]:
    files: list[SourceFile] = []
    for game_dir in sorted(root.iterdir()):
        if not game_dir.is_dir() or game_dir.name == "[BIOS]":
            continue
        candidates = [
            path
            for path in sorted(game_dir.iterdir())
            if path.is_file() and is_rom_file(path.name)
        ]
        names = {path.name for path in candidates}
        for path in candidates:
            # Only skip tagged variants with an exact sibling.
            regular_name = X68K_DEMO_TAG.sub("", path.name)
            if regular_name != path.name and regular_name in names:
                continue
            files.append(SourceFile(path.name, path, game_dir.name))
    return files


def _collect_flat(root: Path, spec: SystemSpec) -> list[SourceFile]:
    source_dir = root / spec.subdir if spec.subdir else root
    return [
        SourceFile(path.name, path)
        for path in sorted(source_dir.iterdir())
        if path.is_file()
        and (
            path.name.lower().endswith(".chf")
            if spec.mode == "fairchild"
            else is_rom_file(path.name)
        )
    ]


def collect_source(spec: SystemSpec, system_name: str) -> list[SourceFile]:
    root = DOWNLOADS_ROOT / system_name
    sources = (
        _collect_x68k(root) if spec.mode == "x68k" else _collect_flat(root, spec)
    )
    # Match the complete tag, not longer labels like "(System Sacom)".
    return [source for source in sources if "(system)" not in source.name.casefold()]


def _part_numbers(entries: list[SourceFile]) -> dict[str, set[str]]:
    parts: dict[str, set[str]] = defaultdict(set)
    for entry in entries:
        for kind, number in part_keys(stem(entry.name)):
            parts[kind].add(number)
    return parts


def _select_multi_part(entries: list[SourceFile], slug: str) -> list[SourceFile]:
    parts = _part_numbers(entries)
    chosen: list[SourceFile] = []
    for kind, numbers in parts.items():
        for number in sorted(numbers):
            candidates = [
                item for item in entries if (kind, number) in part_keys(stem(item.name))
            ]
            if candidates:
                chosen.append(
                    max(candidates, key=lambda item: main_score(item.name, slug))
                )

    non_part = [item for item in entries if not part_keys(stem(item.name))]
    if chosen and all(not has_demo_tag(item.name) for item in chosen):
        # When a numbered retail release exists, don't let an unnumbered demo
        # or sampler win over its ordinary unnumbered companion archives.
        non_part = [item for item in non_part if not has_demo_tag(item.name)]
    if non_part:
        chosen.append(max(non_part, key=lambda item: main_score(item.name, slug)))

    seen: set[str] = set()
    return [item for item in chosen if not (item.name in seen or seen.add(item.name))]


def deduplicated_selection(
    sources: list[SourceFile], slug: str
) -> dict[str, SourceFile]:
    """Pick the main version per title, grouping multi-disc parts into folders."""
    by_title: dict[str, list[SourceFile]] = defaultdict(list)
    for source in sources:
        by_title[group_key(source.name)].append(source)

    desired: dict[str, SourceFile] = {}
    for entries in by_title.values():
        parts = _part_numbers(entries)
        if all(len(numbers) <= 1 for numbers in parts.values()):
            best = max(entries, key=lambda item: main_score(item.name, slug))
            desired[best.name] = best
            continue

        unique_chosen = _select_multi_part(entries, slug)
        folder = re.split(r"\s+\(", stem(unique_chosen[0].name), maxsplit=1)[
            0
        ] + common_suffix(unique_chosen)
        for item in unique_chosen:
            desired[item.name] = SourceFile(item.name, item.path, folder)

    return desired


def desired_selection(
    sources: list[SourceFile], spec: SystemSpec
) -> dict[str, SourceFile]:
    if spec.mode == "x68k":
        return {source.name: source for source in sources}
    return deduplicated_selection(sources, spec.slug)


# ---------------------------------------------------------------------------
# Library scan and planning
# ---------------------------------------------------------------------------


def scan_library(
    slug: str,
) -> tuple[dict[str, Path], dict[str, list[Path]], list[Path]]:
    root = LIBRARY_ROOT / slug
    if root.is_symlink():
        message = f"unsafe library platform directory: {root}"
        raise ValueError(message)
    if not root.exists():
        return {}, {}, []

    files: dict[str, Path] = {}
    directories: dict[str, list[Path]] = {}
    all_files: list[Path] = []

    for entry in sorted(root.iterdir()):
        if entry.is_dir() and not entry.is_symlink():
            contents: list[Path] = []
            for child in sorted(entry.iterdir()):
                contents.append(child)
                if child.is_file():
                    files[child.name] = child
                    all_files.append(child)
            directories[entry.name] = contents
        elif entry.is_file():
            files[entry.name] = entry
            all_files.append(entry)

    return files, directories, all_files


def same_inode(first: Path, second: Path) -> bool:
    a = first.stat()
    b = second.stat()
    return (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)


def directory_prefixes(library: Path, directory: Path) -> list[Path]:
    """Return each directory from the library root through a destination."""
    relative = directory.relative_to(library)
    prefixes = [library]
    current = library
    for component in relative.parts:
        current = current / component
        prefixes.append(current)
    return prefixes


def build_plan(
    system_name: str, spec: SystemSpec, *, skip_empty_source: bool = False
) -> Plan:
    sources = [
        source
        for source in collect_source(spec, system_name)
        if not is_excluded_variant(source.name)
    ]
    if skip_empty_source and not sources:
        return Plan(slug=spec.slug, mode=spec.mode)

    desired = desired_selection(sources, spec)
    source_names = {source.name for source in sources}
    existing, directories, all_files = scan_library(spec.slug)

    plan = Plan(slug=spec.slug, mode=spec.mode, desired=desired)

    def differs(name: str) -> bool:
        source = (
            desired[name].path
            if name in desired
            else next(s.path for s in sources if s.name == name)
        )
        return not same_inode(source, existing[name])

    if spec.mode in ("multi", "x68k"):
        # Conservative: never drop a file that still exists in the source, since
        # it may be a disc of a multi-file game.  Only update inodes, remove
        # names that disappeared, and add genuinely new titles.
        remove_names = {name for name in existing if name not in source_names}
        plan.relink = {
            existing[name]: (
                desired[name].path
                if name in desired
                else next(source.path for source in sources if source.name == name)
            )
            for name in existing
            if name in source_names and differs(name)
        }
        kept_titles = {group_key(name) for name in existing if name in source_names}
        add_names = [
            name
            for name in desired
            if name not in existing and group_key(name) not in kept_titles
        ]
        plan.keep = sum(1 for name in existing if name in source_names)
    else:
        remove_names = {name for name in existing if name not in desired}
        plan.relink = {
            existing[name]: desired[name].path
            for name in desired
            if name in existing and differs(name)
        }
        add_names = [name for name in desired if name not in existing]
        plan.keep = len(desired) - len(add_names)

    # Reconcile complete, unambiguous multi-part selections to the same folder
    # a fresh import would use. Ordinary files and x68k-owned directories keep
    # their existing layout.
    library = LIBRARY_ROOT / spec.slug
    plan.add = {
        library / desired[name].folder_hint / name
        if desired[name].folder_hint
        else library / name: desired[name].path
        for name in add_names
    }
    exact_paths: dict[str, list[Path]] = defaultdict(list)
    for path in all_files:
        exact_paths[path.name].append(path)
    grouped: dict[str, list[str]] = defaultdict(list)
    if spec.mode != "x68k":
        for name, source in desired.items():
            if source.folder_hint:
                grouped[source.folder_hint].append(name)

    for folder, names in grouped.items():
        if any(len(exact_paths[name]) > 1 for name in names):
            continue
        if any(name not in existing and name not in add_names for name in names):
            continue
        for name in names:
            destination = library / folder / name
            old = existing.get(name)
            if old is None or old == destination:
                continue
            plan.relink.pop(old, None)
            plan.move[old] = (destination, desired[name].path)

    destinations = set(plan.add) | set(plan.relink) | {
        destination for destination, _ in plan.move.values()
    }
    for destination in destinations:
        try:
            prefixes = directory_prefixes(library, destination.parent)
        except ValueError as error:
            raise ValueError(f"destination escapes library: {destination}") from error
        for parent in prefixes:
            if parent.is_symlink() or (
                parent.exists() and not parent.is_dir()
            ):
                raise ValueError(f"unsafe library destination directory: {parent}")
        if destination.exists() or destination.is_symlink():
            if destination not in plan.relink:
                raise ValueError(f"library destination already exists: {destination}")

    # Keep the existing basename-based selection semantics, but remove every
    # scanned copy of each obsolete name rather than just the flattened winner.
    plan.remove = [path for path in all_files if path.name in remove_names]

    move_origins = set(plan.move)
    removed = set(plan.remove) | move_origins
    destination_dirs = {path.parent for path in destinations}
    plan.empty_dirs = [
        directory
        for directory, contents in directories.items()
        if (library / directory) not in destination_dirs
        and all(path.is_file() and path in removed for path in contents)
    ]

    return plan


# ---------------------------------------------------------------------------
# Script rendering
# ---------------------------------------------------------------------------


def quote(path: Path | str) -> str:
    return shlex.quote(str(path))


def render_script(plan: Plan, system_name: str) -> str:
    library = LIBRARY_ROOT / plan.slug
    lines = [
        "#!/bin/sh",
        "set -eu",
        f"# sync '{system_name}' -> {plan.slug}",
        (
            f"# keep={plan.keep} relink={len(plan.relink)} "
            f"add={len(plan.add)} move={len(plan.move)} remove={len(plan.remove)}"
        ),
    ]

    create_dirs: set[Path] = set()
    create_dirs.update(destination.parent for destination in plan.add)
    create_dirs.update(destination.parent for destination in plan.relink)
    create_dirs.update(destination.parent for destination, _ in plan.move.values())
    # Recheck every path component in the container before mkdir/ln, so an
    # existing symlink cannot redirect library writes outside the library.
    for destination_dir in sorted(create_dirs):
        for current in directory_prefixes(library, destination_dir):
            lines.append(
                f"if [ -L {quote(current)} ]; then "
                f"echo {quote('unsafe library destination directory: ' + str(current))} >&2; "
                "exit 1; fi"
            )
    # Validate destinations before any modifications, then remove obsolete
    # files. Directories are pruned only after all links and moves complete.
    lines.extend(f"rm -f {quote(path)}" for path in plan.remove)
    if create_dirs:
        lines.append(
            "mkdir -p " + " ".join(quote(path) for path in sorted(create_dirs))
        )

    for destination, source in plan.add.items():
        lines.append(f"ln -T {quote(source)} {quote(destination)}")
    for old, (destination, source) in plan.move.items():
        lines.append(f"ln -T {quote(source)} {quote(destination)}")
        lines.append(f"rm -f {quote(old)}")
    for destination, source in plan.relink.items():
        lines.append(f"rm -f {quote(destination)}")
        lines.append(f"ln -T {quote(source)} {quote(destination)}")
    lines.extend(
        f"rmdir {quote(library / directory)}" for directory in plan.empty_dirs
    )

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def explain(plan: Plan) -> None:
    """Show moves, why files would be removed, and which folders to prune."""
    for old, (destination, _) in plan.move.items():
        old_display = old.relative_to(LIBRARY_ROOT / plan.slug)
        new_display = destination.relative_to(LIBRARY_ROOT / plan.slug)
        print(f"move: {old_display} -> {new_display}")
    for path in plan.remove:
        name = path.name
        display_path = path.relative_to(LIBRARY_ROOT / plan.slug)
        normalized = group_key(name)
        replacements = sorted(
            other
            for other in plan.desired
            if other != name and group_key(other) == normalized
        )
        if is_excluded_variant(name):
            status = "excluded by filename filter"
        else:
            status = "present-in-source" if replacements else "no same-title match"
        print(f"- {display_path}")
        print(f"    {status}; replacement(s): {replacements or 'NONE'}")
    for directory in plan.empty_dirs:
        print(f"prune empty folder: {directory}")


def report_plan(system_name: str, plan: Plan) -> None:
    print(f"system: {system_name} -> {plan.slug} (mode={plan.mode})")
    print(
        f"keep={plan.keep} relink={len(plan.relink)} "
        f"add={len(plan.add)} move={len(plan.move)} remove={len(plan.remove)} "
        f"empty_dirs={len(plan.empty_dirs)}"
    )


def apply_plans(plans: list[tuple[str, Plan]]) -> None:
    """Run only scripts rendered for this invocation in one isolated container."""
    if not plans:
        return

    media_root = LIBRARY_ROOT.parents[1]
    with tempfile.TemporaryDirectory(prefix="sync-system-") as temporary:
        stage = Path(temporary) / "work"
        stage.mkdir(mode=0o755)
        stage.chmod(0o755)
        script_paths: list[str] = []
        for system_name, plan in plans:
            path = stage / f"sync_{plan.slug}.sh"
            path.write_text(render_script(plan, system_name))
            path.chmod(0o644)
            script_paths.append(f"/work/{path.name}")

        command = [
            "docker",
            "run",
            "--rm",
            "-u",
            "568:568",
            "--mount",
            f"type=bind,source={media_root},target={media_root}",
            "--mount",
            f"type=bind,source={stage},target=/work,readonly",
            "busybox:stable",
            "sh",
            "-eu",
            "-c",
            'for script do echo "Running $script"; sh "$script"; done',
            "sync-system", *script_paths,
        ]
        try:
            result = subprocess.run(command, check=False)
        except FileNotFoundError as error:
            raise SystemExit("error: Docker executable was not found") from error
        if result.returncode:
            print(
                f"error: Docker sync failed with exit status {result.returncode}",
                file=sys.stderr,
            )
            raise SystemExit(result.returncode)


def main() -> None:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("system", nargs="?", help="download folder name under -games/")
    parser.add_argument(
        "--all", action="store_true", help="process all available systems with changes"
    )
    parser.add_argument(
        "--apply", action="store_true",
        help="apply freshly rendered scripts in Docker (modifies the library)",
    )
    parser.add_argument(
        "--list-systems", action="store_true", help="list accepted system names"
    )
    args = parser.parse_args()

    if args.apply and (args.list_systems or not (args.all or args.system)):
        parser.error(
            "--apply requires a system name or --all and cannot be combined with "
            "--list-systems"
        )

    selected: list[tuple[str, Plan]] = []
    if args.all:
        if args.system or args.list_systems:
            parser.error(
                "--all cannot be combined with a system name or --list-systems"
            )
        for system_name, spec in sorted(SYSTEMS.items()):
            source_dir = DOWNLOADS_ROOT / system_name / (spec.subdir or "")
            if not source_dir.is_dir():
                continue
            plan = build_plan(system_name, spec, skip_empty_source=True)
            if plan.add or plan.relink or plan.move or plan.remove or plan.empty_dirs:
                selected.append((system_name, plan))
    elif args.list_systems or not args.system:
        for name in sorted(SYSTEMS):
            print(name)
        return
    else:
        if args.system not in SYSTEMS:
            parser.error(
                f"unknown system {args.system!r}; use --list-systems to see accepted names"
            )
        spec = SYSTEMS[args.system]
        source_dir = DOWNLOADS_ROOT / args.system / (spec.subdir or "")
        if not source_dir.is_dir():
            parser.error(
                f"completed download folder not found: {source_dir}; "
                "downloads in the incomplete folder are not synced"
            )
        selected.append(
            (
                args.system,
                build_plan(args.system, spec, skip_empty_source=True),
            )
        )

    for index, (system_name, plan) in enumerate(selected):
        if index:
            print()
        report_plan(system_name, plan)
        if not args.apply:
            explain(plan)
    if args.apply and any(
        plan.add or plan.relink or plan.move or plan.remove or plan.empty_dirs
        for _, plan in selected
    ):
        apply_plans(selected)


if __name__ == "__main__":
    main()
