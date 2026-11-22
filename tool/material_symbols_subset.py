#!/usr/bin/env python3
"""Build the Material Symbols Rounded subset and its Dart glyph table.

Single source of truth for iconography: `ICONS` (Symbols name -> codepoint,
from the official Material Symbols codepoints table) and `CALL_SITE_MAP`
(Material Icons call-site name -> Symbols name). One run instantiates the
variable font at Rounded / wght 400 / FILL 0 / GRAD 0 / opsz 24, subsets it
to the mapped codepoints and writes:

- `assets/fonts/MaterialSymbolsRounded.ttf`
- `lib/ui/z_symbols.dart` (`zSymbolsFamily` + one `ZSymbols` constant per
  Symbols glyph, sorted by name)

`theme.dart` re-exports the generated Dart file, so call sites keep importing
`theme.dart`. Any mapped codepoint missing from the source cmap is a hard
failure. Output is deterministic: two runs from the same cached source produce
byte-identical files.

Usage:
    python tool/material_symbols_subset.py
"""

from __future__ import annotations

import sys
import tempfile
import urllib.request
from pathlib import Path

from fontTools.subset import Options, Subsetter
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

REPO_ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / "assets" / "fonts"
DART_OUT = REPO_ROOT / "lib" / "ui" / "z_symbols.dart"
SOURCE_URL = (
    "https://github.com/google/material-design-icons/raw/master/variablefont/"
    "MaterialSymbolsRounded%5BFILL%2CGRAD%2Copsz%2Cwght%5D.ttf"
)

# Symbols name -> codepoint (official MaterialSymbolsRounded codepoints table).
# `history` and `restore` intentionally share 0xE8B3.
ICONS = {
    "account_tree": 0xE97A,
    "add": 0xE145,
    "add_circle": 0xE990,
    "alt_route": 0xF184,
    "archive": 0xE149,
    "arrow_back": 0xE5C4,
    "arrow_downward": 0xE5DB,
    "arrow_drop_down": 0xE5C5,
    "arrow_forward_ios": 0xE5E1,
    "arrow_upward": 0xE5D8,
    "article": 0xEF42,
    "attach_file": 0xE226,
    "auto_awesome": 0xE65F,
    "autorenew": 0xE863,
    "bar_chart": 0xE26B,
    "block": 0xF08C,
    "bolt": 0xEA0B,
    "brightness_2": 0xF036,
    "brightness_6": 0xE3AB,
    "build": 0xF8CD,
    "cancel": 0xE888,
    "card_membership": 0xE8F7,
    "chat_bubble": 0xE0CB,
    "check": 0xE668,
    "check_circle": 0xF0BE,
    "checklist": 0xE6B1,
    "chevron_right": 0xE5CC,
    "circle": 0xEF4A,
    "close": 0xE5CD,
    "cloud": 0xF15C,
    "cloud_off": 0xE2C1,
    "code": 0xE86F,
    "compress": 0xE94D,
    "content_copy": 0xE14D,
    "dark_mode": 0xE51C,
    "delete": 0xE92E,
    "description": 0xE873,
    "desktop_windows": 0xE30C,
    "devices": 0xE326,
    "difference": 0xEB7D,
    "drag_indicator": 0xE945,
    "drive_file_rename": 0xE676,
    "edit": 0xF097,
    "edit_note": 0xE745,
    "error": 0xF8B6,
    "event": 0xE878,
    "expand_less": 0xE5CE,
    "expand_more": 0xE5CF,
    "extension": 0xE87B,
    "fact_check": 0xF0C5,
    "filter_list": 0xE152,
    "flag": 0xF0C6,
    "folder": 0xE2C7,
    "folder_copy": 0xEBBD,
    "folder_off": 0xEB83,
    "folder_open": 0xE2C8,
    "fork_right": 0xEBAC,
    "format_quote": 0xE244,
    "forum": 0xE8AF,
    "history": 0xE8B3,
    "home_work": 0xF030,
    "hourglass_top": 0xEA5B,
    "image": 0xE3F4,
    "image_not_supported": 0xF116,
    "info": 0xE88E,
    "insert_drive_file": 0xE66D,
    "inventory": 0xE179,
    "inventory_2": 0xE1A1,
    "keyboard_arrow_down": 0xE313,
    "keyboard_arrow_right": 0xE315,
    "keyboard_arrow_up": 0xE316,
    "keyboard_double_arrow_up": 0xEACF,
    "light_mode": 0xE518,
    "link": 0xE250,
    "list_alt": 0xE0EE,
    "lock": 0xE899,
    "manage_search": 0xF02F,
    "mark_email_read": 0xF18C,
    "mark_email_unread": 0xF18A,
    "memory": 0xE322,
    "monitor_heart": 0xEAA2,
    "more_horiz": 0xE5D3,
    "more_vert": 0xE5D4,
    "network_check": 0xE640,
    "nights_stay": 0xF174,
    "notifications": 0xE7F5,
    "open_in_browser": 0xE89D,
    "open_in_new": 0xE89E,
    "palette": 0xE40A,
    "pause": 0xE034,
    "pause_circle": 0xE1A2,
    "pending": 0xEF64,
    "person": 0xF0D3,
    "phonelink_erase": 0xF2EA,
    "play_arrow": 0xE037,
    "play_circle": 0xE1C4,
    "privacy_tip": 0xF0DC,
    "psychology": 0xEA4A,
    "psychology_alt": 0xF8EA,
    "push_pin": 0xF10D,
    "qr_code_scanner": 0xF206,
    "query_stats": 0xE4FC,
    "queue": 0xE03C,
    "radio_button_checked": 0xE837,
    "radio_button_unchecked": 0xE836,
    "refresh": 0xE5D5,
    "remove_circle": 0xF08F,
    "replay": 0xE042,
    "restore": 0xE8B3,
    "schedule": 0xEFD6,
    "search": 0xEF7A,
    "send": 0xE163,
    "settings": 0xE8B8,
    "smart_toy": 0xF06C,
    "smartphone": 0xE7BA,
    "snooze": 0xE046,
    "stop": 0xE047,
    "stop_circle": 0xEF71,
    "swap_horiz": 0xE8D4,
    "sync": 0xE627,
    "system_update": 0xF2CD,
    "tag": 0xE9EF,
    "terminal": 0xEB8E,
    "thumb_down_alt": 0xF578,
    "thumb_up_alt": 0xF577,
    "touch_app": 0xE913,
    "track_changes": 0xE8E1,
    "tune": 0xE429,
    "unarchive": 0xE169,
    "unfold_less": 0xE5D6,
    "unfold_more": 0xE5D7,
    "upload": 0xF09B,
    "visibility": 0xE8F4,
    "visibility_off": 0xE8F5,
    "warning_amber": 0xF083,
    "webhook": 0xEB92,
}

# Material Icons call-site name -> Symbols name. Most entries strip a variant
# suffix; the explicit exceptions are `copy_outlined -> content_copy` and
# `radio_button_off -> radio_button_unchecked`.
CALL_SITE_MAP = {
    "account_tree_outlined": "account_tree",
    "add": "add",
    "add_circle_outline": "add_circle",
    "alt_route": "alt_route",
    "alt_route_outlined": "alt_route",
    "archive_outlined": "archive",
    "arrow_back": "arrow_back",
    "arrow_downward": "arrow_downward",
    "arrow_drop_down": "arrow_drop_down",
    "arrow_forward_ios": "arrow_forward_ios",
    "arrow_upward": "arrow_upward",
    "article_outlined": "article",
    "attach_file": "attach_file",
    "auto_awesome": "auto_awesome",
    "auto_awesome_outlined": "auto_awesome",
    "autorenew": "autorenew",
    "bar_chart_outlined": "bar_chart",
    "block": "block",
    "bolt": "bolt",
    "bolt_outlined": "bolt",
    "brightness_2_outlined": "brightness_2",
    "brightness_6_outlined": "brightness_6",
    "build_outlined": "build",
    "cancel_outlined": "cancel",
    "card_membership_outlined": "card_membership",
    "chat_bubble_outline": "chat_bubble",
    "check": "check",
    "check_circle": "check_circle",
    "check_circle_outline": "check_circle",
    "checklist_outlined": "checklist",
    "chevron_right": "chevron_right",
    "circle_outlined": "circle",
    "close": "close",
    "cloud_outlined": "cloud",
    "cloud_off": "cloud_off",
    "cloud_off_outlined": "cloud_off",
    "code": "code",
    "compress": "compress",
    "copy_outlined": "content_copy",
    "dark_mode_outlined": "dark_mode",
    "delete_outline": "delete",
    "description_outlined": "description",
    "desktop_windows_outlined": "desktop_windows",
    "devices": "devices",
    "devices_outlined": "devices",
    "difference_outlined": "difference",
    "drag_indicator": "drag_indicator",
    "drive_file_rename_outline": "drive_file_rename",
    "edit": "edit",
    "edit_outlined": "edit",
    "edit_note_outlined": "edit_note",
    "error_outline": "error",
    "event_outlined": "event",
    "expand_less": "expand_less",
    "expand_more": "expand_more",
    "extension_outlined": "extension",
    "fact_check_outlined": "fact_check",
    "filter_list": "filter_list",
    "flag_outlined": "flag",
    "folder_outlined": "folder",
    "folder_copy_outlined": "folder_copy",
    "folder_off_outlined": "folder_off",
    "folder_open_outlined": "folder_open",
    "fork_right": "fork_right",
    "format_quote": "format_quote",
    "forum_outlined": "forum",
    "history": "history",
    "home_work_outlined": "home_work",
    "hourglass_top": "hourglass_top",
    "image_outlined": "image",
    "image_not_supported_outlined": "image_not_supported",
    "info_outline": "info",
    "insert_drive_file_outlined": "insert_drive_file",
    "inventory_outlined": "inventory",
    "inventory_2_outlined": "inventory_2",
    "keyboard_arrow_down": "keyboard_arrow_down",
    "keyboard_arrow_right": "keyboard_arrow_right",
    "keyboard_arrow_up": "keyboard_arrow_up",
    "keyboard_double_arrow_up": "keyboard_double_arrow_up",
    "light_mode_outlined": "light_mode",
    "link": "link",
    "list_alt_outlined": "list_alt",
    "lock_outline": "lock",
    "manage_search": "manage_search",
    "mark_email_read_outlined": "mark_email_read",
    "mark_email_unread_outlined": "mark_email_unread",
    "memory_outlined": "memory",
    "monitor_heart_outlined": "monitor_heart",
    "more_horiz": "more_horiz",
    "more_vert": "more_vert",
    "network_check": "network_check",
    "nights_stay_outlined": "nights_stay",
    "notifications_outlined": "notifications",
    "open_in_browser": "open_in_browser",
    "open_in_new": "open_in_new",
    "palette_outlined": "palette",
    "pause": "pause",
    "pause_circle_outline": "pause_circle",
    "pending_outlined": "pending",
    "person_outline": "person",
    "phonelink_erase_outlined": "phonelink_erase",
    "play_arrow": "play_arrow",
    "play_arrow_outlined": "play_arrow",
    "play_circle_outline": "play_circle",
    "privacy_tip_outlined": "privacy_tip",
    "psychology_outlined": "psychology",
    "psychology_alt_outlined": "psychology_alt",
    "push_pin_outlined": "push_pin",
    "qr_code_scanner": "qr_code_scanner",
    "query_stats_outlined": "query_stats",
    "queue_outlined": "queue",
    "radio_button_checked": "radio_button_checked",
    "radio_button_off": "radio_button_unchecked",
    "radio_button_unchecked": "radio_button_unchecked",
    "refresh": "refresh",
    "remove_circle_outline": "remove_circle",
    "replay": "replay",
    "restore": "restore",
    "schedule": "schedule",
    "schedule_outlined": "schedule",
    "search": "search",
    "send": "send",
    "settings_outlined": "settings",
    "smart_toy_outlined": "smart_toy",
    "smartphone": "smartphone",
    "snooze_outlined": "snooze",
    "stop": "stop",
    "stop_circle_outlined": "stop_circle",
    "swap_horiz": "swap_horiz",
    "sync": "sync",
    "system_update_outlined": "system_update",
    "tag": "tag",
    "tag_outlined": "tag",
    "terminal": "terminal",
    "thumb_down_alt_outlined": "thumb_down_alt",
    "thumb_up_alt_outlined": "thumb_up_alt",
    "touch_app_outlined": "touch_app",
    "track_changes": "track_changes",
    "tune": "tune",
    "unarchive_outlined": "unarchive",
    "unfold_less": "unfold_less",
    "unfold_more": "unfold_more",
    "upload_outlined": "upload",
    "visibility_outlined": "visibility",
    "visibility_off_outlined": "visibility_off",
    "warning_amber_outlined": "warning_amber",
    "webhook": "webhook",
}


def download_source() -> Path:
    cache = Path(tempfile.gettempdir()) / "MaterialSymbolsRounded-var.ttf"
    if cache.exists() and cache.stat().st_size > 1_000_000:
        print(f"[symbols] cached variable font: {cache}")
        return cache
    print(f"[symbols] downloading {SOURCE_URL}")
    with urllib.request.urlopen(SOURCE_URL) as resp, open(cache, "wb") as out:
        while chunk := resp.read(1 << 20):
            out.write(chunk)
    print(f"[symbols] saved {cache.stat().st_size / 1024 / 1024:.1f} MiB -> {cache}")
    return cache


def validate_mapping() -> list[str]:
    errors = []
    unknown = sorted(set(CALL_SITE_MAP.values()) - set(ICONS))
    if unknown:
        errors.append(f"call sites map to unknown Symbols names: {unknown}")
    unused = sorted(set(ICONS) - set(CALL_SITE_MAP.values()))
    if unused:
        errors.append(f"Symbols names without a call site: {unused}")
    return errors


def render_dart() -> str:
    lines = [
        "// Generated by tool/material_symbols_subset.py - do not edit by hand.",
        "//",
        "// Material Symbols Rounded glyphs, instanced at Rounded / wght 400 /",
        "// FILL 0 / GRAD 0 / opsz 24. Call-site names and codepoints come from",
        "// the same script; call sites that shared one glyph share one constant.",
        "//",
        "// Symbol names are kept verbatim; the lint below is intentional.",
        "// ignore_for_file: constant_identifier_names",
        "",
        "import 'package:flutter/widgets.dart';",
        "",
        "/// Icon-glyph family bundled beside the text font.",
        "const String zSymbolsFamily = 'MaterialSymbolsRounded';",
        "",
        "/// Material Symbols Rounded glyphs used by the app.",
        "abstract final class ZSymbols {",
        "  ZSymbols._();",
    ]
    for name in sorted(ICONS):
        lines.append("")
        lines.append(f"  static const IconData {name} =")
        lines.append(
            f"      IconData(0x{ICONS[name]:04X}, fontFamily: zSymbolsFamily);"
        )
    lines += ["}", ""]
    return "\n".join(lines)


def main() -> int:
    errors = validate_mapping()
    if errors:
        for error in errors:
            print(f"[symbols] FAILED: {error}", file=sys.stderr)
        return 1

    codepoints = set(ICONS.values())
    print(f"[symbols] call sites mapped: {len(CALL_SITE_MAP)}")
    print(f"[symbols] Symbols names: {len(ICONS)} ({len(codepoints)} codepoints)")

    source = download_source()
    font = TTFont(source)
    source_cmap = set(font.getBestCmap())
    missing = sorted(name for name, cp in ICONS.items() if cp not in source_cmap)
    if missing:
        print(f"[symbols] FAILED: codepoint missing from source cmap: {missing}",
              file=sys.stderr)
        return 1

    instancer.instantiateVariableFont(
        font,
        {"FILL": 0, "GRAD": 0, "opsz": 24, "wght": 400},
        inplace=True,
        updateFontNames=True,
    )
    # Keep the source timestamp: a fresh one per run would break the
    # byte-identical rerun guarantee.
    font.recalcTimestamp = False

    options = Options()
    options.glyph_names = False
    options.notdef_outline = True
    options.drop_tables += ["DSIG"]
    subsetter = Subsetter(options=options)
    subsetter.populate(unicodes=codepoints)
    subsetter.subset(font)

    out_path = OUT_DIR / "MaterialSymbolsRounded.ttf"
    font.save(out_path)
    size = out_path.stat().st_size

    cmap = set(font.getBestCmap())
    missing = sorted(name for name, cp in ICONS.items() if cp not in cmap)
    if missing:
        print(f"[symbols] FAILED: missing from subset cmap: {missing}",
              file=sys.stderr)
        return 1

    DART_OUT.write_text(render_dart(), encoding="utf-8", newline="\n")
    print(f"[symbols] {out_path.name}: {size:,} bytes, "
          f"{len(ICONS)} names")
    print(f"[symbols] {DART_OUT.relative_to(REPO_ROOT)}: "
          f"{len(ICONS)} constants")
    print("[symbols] OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
