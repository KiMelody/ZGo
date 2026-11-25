#!/usr/bin/env python3
"""Verify release APK/AAB artifacts contain the Flutter plugin classes.

An artifact built while `.flutter-plugins-dependencies` was missing (e.g.
`flutter build --no-pub` after a failed `pub get`) is an "empty shell": no
plugin project joins the Gradle build, so the DEX carries no plugin classes
and every platform channel fails at runtime with `channel-error` (2026-11-02
incident). The marker classes below are compiled in whenever plugin
registration works, so a zero count means the build pipeline is broken — fail
the artifact instead of shipping it.

`GeneratedPluginRegistrant` is NOT a usable marker: the Flutter embedding
keeps its class name as a reflection string even in an empty shell.

The gate also checks the resources only Dart references by name
(NAME_ONLY_RESOURCES). The release resource shrinker cannot see a Dart
string literal, so each of them must be kept by
android/app/src/main/res/raw/keep.xml. A stripped notification icon made
flutter_local_notifications refuse to initialize, which silently disabled
every Dart-side notification in 1.16.8 (2026-11-25 incident). Debug builds
do not shrink, so only a release artifact shows it.

Usage:
    python3 tool/verify_apk.py <artifact.apk|.aab> [more artifacts...]

Exit code: 0 = every artifact PASSes, 1 = any FAIL (missing marker, missing
resource, file not found, no .dex), 2 = usage error.
"""

from __future__ import annotations

import sys
import zipfile
from pathlib import Path

MARKERS = (
    "SharedPreferencesPlugin",
    "MobileScannerPlugin",
    "FlutterSecureStoragePlugin",
    "FlutterLocalNotificationsPlugin",
    "HomeWidgetPlugin",
)

# Resource names that only Dart references (string literals handed to
# plugins). Checked in the artifact itself — see the module docstring.
NAME_ONLY_RESOURCES = ("ic_notification",)

USAGE = (
    "usage: python3 tool/verify_apk.py <artifact.apk|.aab> "
    "[more artifacts...]"
)


def verify(path: Path) -> bool:
    """Scan every DEX member of one artifact and print its verdict."""
    if not path.is_file():
        print(f"FAIL {path}")
        print("  file not found")
        return False
    try:
        with zipfile.ZipFile(path) as archive:
            # APK: classes*.dex; AAB: base/dex/classes*.dex — any depth.
            members = [n for n in archive.namelist() if n.endswith(".dex")]
            if not members:
                print(f"FAIL {path}")
                print("  no .dex entries")
                return False
            counts = {
                marker: sum(
                    archive.read(name).count(marker.encode())
                    for name in members
                )
                for marker in MARKERS
            }
            members_all = archive.namelist()
            if any(name.endswith("resources.pb") for name in members_all):
                # AAB: stripping keeps the entry in base/resources.pb with an
                # empty value, so the table proves nothing — the packaged file
                # does (bundle paths are not shortened). Drawables only; widen
                # the path test before listing a non-drawable here.
                resource_counts = {
                    resource: sum(
                        1
                        for member in members_all
                        if "/res/drawable" in member
                        and member.rsplit("/", 1)[-1].split(".", 1)[0] == resource
                    )
                    for resource in NAME_ONLY_RESOURCES
                }
            else:
                # APK: stripping removes the entry from resources.arsc. Names
                # sit in its UTF-8 string pool as NUL-terminated entries, so
                # count the name with its terminator — a bare substring also
                # hits values that merely contain it (res/drawable/<name>.png,
                # <name>_v2). Paths are shortened, so files cannot be matched
                # by name.
                table = b"".join(
                    archive.read(name)
                    for name in members_all
                    if name.endswith("resources.arsc")
                )
                resource_counts = {
                    resource: table.count(resource.encode() + b"\x00")
                    for resource in NAME_ONLY_RESOURCES
                }
    except (OSError, zipfile.BadZipFile) as exc:
        print(f"FAIL {path}")
        print(f"  unreadable archive: {exc}")
        return False

    counts_line = "  ".join(f"{m}={c}" for m, c in counts.items())
    resources_line = "  ".join(
        f"{n}={c}" for n, c in resource_counts.items())
    missing = [m for m, c in counts.items() if c == 0]
    stripped = [n for n, c in resource_counts.items() if c == 0]
    if not missing and not stripped:
        print(f"PASS {path}")
        print(f"  {counts_line}")
        print(f"  {resources_line}")
        return True
    print(f"FAIL {path}")
    print(f"  {counts_line}")
    for marker in missing:
        print(f"  missing: {marker}")
    for name in stripped:
        print(f"  resource stripped from the artifact: {name}")
    return False


def main(argv: list[str]) -> int:
    if not argv:
        print(USAGE, file=sys.stderr)
        return 2
    results = [verify(Path(raw)) for raw in argv]
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
