#!/usr/bin/env python3
"""Niri Settings backend for the Noctalia plugin.

Stdlib only. Invoked by lib/helper.luau as:
    python3 niri_settings.py <command> --request <req.json> --response <res.json> --data-dir <dir>

Small status JSON is printed to stdout; the full reply is written atomically to --response.
Requests and replies are JSON files because the argv/stdout bridge is size limited.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from niri_core import kdl  # noqa: E402
from niri_core.kdl import KdlNode, KdlRawString  # noqa: E402

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
BACKUP_LIMIT = 10
UNDO_LIMIT = 50
MAX_INCLUDE_DEPTH = 5

COLOR_DEFAULT_RING = "#7fc8ff"
CURVES = [
    "ease-out-expo",
    "ease-out-quad",
    "ease-out-cubic",
    "ease-out-quart",
    "ease-out-quint",
    "ease-out-sine",
    "ease-out-back",
    "linear",
    "ease",
    "ease-in",
    "ease-out",
    "ease-in-out",
]
ANIMATIONS = [
    ("window-open", "Window Open", "window-new"),
    ("window-close", "Window Close", "window-close"),
    ("window-movement", "Window Movement", "transform-move"),
    ("window-resize", "Window Resize", "view-fullscreen"),
    ("workspace-switch", "Workspace Switch", "video-display"),
    ("horizontal-view-movement", "Horizontal View Movement", "pan-end"),
    ("overview-open-close", "Overview Open/Close", "view-app-grid"),
    ("recent-windows-close", "Recent Windows Close", "view-list"),
    ("screenshot-ui-open", "Screenshot UI Open", "camera-photo"),
    ("exit-confirmation-open-close", "Exit Confirmation", "system-log-out"),
    ("config-notification-open-close", "Config Notification", "preferences-system"),
]
HOT_CORNERS = ["top-left", "top-right", "bottom-left", "bottom-right"]
ANIM_PRESET_SOURCES = [
    {
        "id": "nirimation",
        "slug": "nirimation",
        "title": "Nirimation Community Presets",
        "description": "GLSL shader animations from XansiVA/nirimation — replaces your current animations block.",
        "repo": "https://github.com/XansiVA/nirimation",
        "api": "https://api.github.com/repos/XansiVA/nirimation/contents/animations",
        "raw": "https://raw.githubusercontent.com/XansiVA/nirimation/main/animations/{name}",
    },
    {
        "id": "niri-animation-collection",
        "slug": "niri-animation-collection",
        "title": "Niri Animation Collection",
        "description": "Community GLSL shader presets from jgarza9788/niri-animation-collection — replaces your current animations block.",
        "repo": "https://github.com/jgarza9788/niri-animation-collection",
        "api": "https://api.github.com/repos/jgarza9788/niri-animation-collection/contents/animations",
        "raw": "https://raw.githubusercontent.com/jgarza9788/niri-animation-collection/main/animations/{name}",
    },
]
ANIM_PRESET_CACHE_TTL = 600
ANIM_KNOWN_CHILDREN = {"off", "duration-ms", "curve", "spring", "easing"}


class PluginError(Exception):
    def __init__(self, message: str, code: str = "error"):
        super().__init__(message)
        self.message = message
        self.code = code


# --------------------------------------------------------------------------- paths


def _config_override_file(data_dir: str) -> Path:
    return Path(data_dir) / "config-path"


def load_config_override(data_dir: str) -> None:
    """Load the user's chosen config path for this process (NIRI_CONFIG still works in tests)."""
    global _CONFIG_OVERRIDE
    try:
        text = _config_override_file(data_dir).read_text().strip()
    except OSError:
        text = ""
    _CONFIG_OVERRIDE = os.path.normpath(os.path.expanduser(text)) if text else None


_CONFIG_OVERRIDE: str | None = None


def primary_path() -> str:
    if _CONFIG_OVERRIDE:
        return _CONFIG_OVERRIDE
    env = os.environ.get("NIRI_CONFIG", "").strip()
    if env:
        return os.path.normpath(os.path.expanduser(env))
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg) if xdg else Path.home() / ".config"
    return os.path.normpath(str(base / "niri" / "config.kdl"))


def data_paths(data_dir: str) -> dict[str, Any]:
    d = Path(data_dir)
    return {
        "dir": d,
        "draft": d / "draft.json",
        "undo": d / "undo.json",
        "backups": d / "backups",
        "anim_state": d / "animations-state.json",
        "presets": d / "presets",
        "preset_cache": d / "preset-cache.json",
        "config_path": d / "config-path",
        "editor_command": d / "editor-command",
    }


def _atomic_write(path: Path, content: str) -> None:
    target = Path(os.path.realpath(path)) if path.is_symlink() else path
    if target.exists():
        try:
            if target.read_text() == content:
                return
        except OSError:
            pass
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        mode = stat.S_IMODE(target.stat().st_mode)
    except FileNotFoundError:
        mode = None
    fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=".niri-settings-")
    ok = False
    try:
        os.write(fd, content.encode())
        if mode is not None:
            os.fchmod(fd, mode)
        os.close(fd)
        fd = -1
        os.replace(tmp, target)
        ok = True
    finally:
        if fd != -1:
            os.close(fd)
        if not ok:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default


def _write_json(path: Path, value: Any) -> None:
    _atomic_write(path, json.dumps(value, indent=1, sort_keys=True))


# --------------------------------------------------------------------------- KDL / files


def _include_target(source: str, arg: Any) -> str | None:
    if not isinstance(arg, str) or not arg.strip():
        return None
    p = Path(os.path.expanduser(arg))
    if not p.is_absolute():
        p = Path(source).parent / p
    return os.path.normpath(str(p))


def _read_orig_files() -> dict[str, str]:
    primary = primary_path()
    files: dict[str, str] = {}
    seen: set[str] = set()

    def walk(path: str, depth: int) -> None:
        if path in seen or depth > MAX_INCLUDE_DEPTH:
            return
        seen.add(path)
        try:
            text = Path(path).read_text()
        except OSError:
            return
        files[path] = text
        try:
            nodes = kdl.parse_kdl(text)
        except Exception:
            return
        for node in nodes:
            if node.name == "include" and node.args:
                target = _include_target(path, node.args[0])
                if target:
                    walk(target, depth + 1)

    walk(primary, 0)
    return files


def _flatten(files: dict[str, str], primary: str) -> tuple[list[KdlNode], set[str], list[str]]:
    flat: list[KdlNode] = []
    touched: set[str] = set()
    warnings: list[str] = []
    seen_stack: list[str] = []

    def walk(path: str, depth: int, primary_level: bool) -> None:
        text = files.get(path)
        if text is None:
            return
        touched.add(path)
        if path in seen_stack:
            warnings.append(f"Include loop skipped: {path}")
            return
        try:
            nodes = kdl.parse_kdl(text)
        except Exception as exc:  # parser is lenient, but never fail the UI
            warnings.append(f"Could not parse {path} as KDL: {exc}")
            return
        seen_stack.append(path)

        def set_sources(n: KdlNode) -> None:
            n.source_file = Path(path)
            for c in n.children:
                set_sources(c)

        for i, node in enumerate(nodes):
            set_sources(node)
            if primary_level:
                node._primary_order = i
            flat.append(node)
            if node.name == "include" and depth < MAX_INCLUDE_DEPTH:
                if node.args:
                    target = _include_target(path, node.args[0])
                    if target and target in files:
                        walk(target, depth + 1, False)
                    elif target and not node.props.get("optional", False):
                        warnings.append(f"Included file not found: {target}")
        seen_stack.pop()

    walk(primary, 0, True)
    return flat, touched, warnings


def _node_signature(node: KdlNode):
    def val(v: Any):
        return (type(v).__name__, v if not isinstance(v, dict) else tuple(sorted(v.items())))

    return (
        val(node.name),
        tuple(val(a) for a in node.args),
        tuple(sorted((k, val(v)) for k, v in node.props.items())),
        tuple(_node_signature(c) for c in node.children),
        bool(node.has_block),
    )


def _nodes_signature(nodes: list[KdlNode]):
    return tuple(_node_signature(n) for n in nodes)


def _serialize(files: dict[str, str], flat: list[KdlNode], touched: set[str], primary: str) -> dict[str, str]:
    groups: dict[str, list[KdlNode]] = {}
    for node in flat:
        src = str(node.source_file) if node.source_file else primary
        groups.setdefault(src, []).append(node)
    out = dict(files)
    for path in touched | set(groups):
        nodes = groups.get(path, [])
        if path == primary:
            nodes = sorted(nodes, key=lambda n: getattr(n, "_primary_order", 0))
        # Keep files whose parsed contents did not actually change byte-for-byte.
        # The writer normalizes whitespace (e.g. aligned properties in included
        # theme fragments), which would otherwise show up as spurious diffs.
        original = files.get(path)
        if original is not None:
            try:
                before = kdl.parse_kdl(original)
            except Exception:
                before = None
            if before is not None and _nodes_signature(before) == _nodes_signature(nodes):
                out[path] = original
                continue
        out[path] = kdl.write_kdl(nodes)
    return out


def _next_order(flat: list[KdlNode], primary: str) -> int:
    best = -1
    for n in flat:
        if str(n.source_file or primary) == primary:
            best = max(best, getattr(n, "_primary_order", 0))
    return best + 1


def _candidates(flat: list[KdlNode], path: list[str]) -> list[KdlNode]:
    """All nodes matching a path, in file order.

    Niri merges repeated top-level blocks (including across `include`s) per
    child setting, so reading must look through every matching parent block,
    not just the last one.
    """
    cands = [n for n in flat if n.name == path[0]]
    for name in path[1:]:
        nxt: list[KdlNode] = []
        for c in cands:
            nxt.extend(ch for ch in c.children if ch.name == name)
        cands = nxt
    return cands


def _find(flat: list[KdlNode], path: list[str]) -> KdlNode | None:
    cands = _candidates(flat, path)
    return cands[-1] if cands else None


def _remove_node(flat: list[KdlNode], node: KdlNode) -> None:
    if node in flat:
        flat.remove(node)
        return
    for n in flat:
        if _remove_child_node(n, node):
            return


def _remove_child_node(parent: KdlNode, node: KdlNode) -> bool:
    if node in parent.children:
        parent.children.remove(node)
        return True
    return any(_remove_child_node(c, node) for c in parent.children)


def _ensure(flat: list[KdlNode], path: list[str], primary: str) -> KdlNode:
    head = flat
    parent: KdlNode | None = None
    node: KdlNode | None = None
    primary_path_obj = Path(primary)
    for name in path:
        cands = [n for n in head if n.name == name]
        if cands:
            # Prefer nodes owned by the primary config so new settings are not
            # written into theme-managed included files (e.g. noctalia.kdl).
            preferred = [n for n in cands if n.source_file == primary_path_obj]
            found = preferred[-1] if preferred else cands[-1]
        else:
            found = KdlNode(name=name)
            found.source_file = primary_path_obj
            found.leading_trivia = "\n"
            if parent is None:
                found._primary_order = _next_order(flat, primary)
                flat.append(found)
            else:
                found.has_block = True
                parent.children.append(found)
                parent.has_block = True
                if not found.leading_trivia:
                    found.leading_trivia = "\n"
        node = found
        parent = node
        head = node.children
    assert node is not None
    return node


def _remove_field_node(flat: list[KdlNode], node: KdlNode) -> None:
    """Remove a node that has no content left (stripping new auto-created wrappers only)."""
    if node.args or node.props or node.children or node.has_block:
        return
    _remove_node(flat, node)


def _get_child(parent: KdlNode | None, name: str) -> KdlNode | None:
    if parent is None:
        return None
    for c in reversed(parent.children):
        if c.name == name:
            return c
    return None


def _set_child(parent: KdlNode, child: KdlNode) -> None:
    for i, c in enumerate(parent.children):
        if c.name == child.name:
            # replace the last matching child, keep earlier duplicates untouched
            for j in range(len(parent.children) - 1, -1, -1):
                if parent.children[j].name == child.name:
                    parent.children[j] = child
                    return
    parent.children.append(child)


def _child_flag(parent: KdlNode, name: str) -> bool:
    return _get_child(parent, name) is not None


# --------------------------------------------------------------------------- schema


def F(key, label, path, typ="int", default=0, mode="arg", **extra):
    d = {"key": key, "label": label, "path": path, "type": typ, "default": default, "mode": mode}
    d.update(extra)
    return d


def Flag(key, label, path, default=False, **extra):
    return F(key, label, path, "bool", default, "flag", **extra)


def Prop(key, label, path, prop, typ="int", default=0, **extra):
    return F(key, label, path, typ, default, "prop", prop=prop, **extra)


def _select(key, label, path, default, options, **extra):
    return F(key, label, path, "select", default, "arg",
             options=[{"value": o, "label": o} for o in options], **extra)


def _color(key, label, path, default, **extra):
    return F(key, label, path, "color", default, "arg", **extra)


def build_pages() -> list[dict[str, Any]]:
    layout = {
        "id": "layout",
        "title": "Layout",
        "glyph": "layout-dashboard",
        "description": "Gaps, columns, struts and the tab indicator.",
        "sections": [
            {
                "title": "General",
                "fields": [
                    F("layout.gaps", "Gaps", ["layout", "gaps"], "int", 16, min=0, max=200, unit="px"),
                    _select("layout.center-focused-column", "Center focused column", ["layout", "center-focused-column"], "never", ["never", "always", "on-overflow"]),
                    _select("layout.default-column-display", "Default column display", ["layout", "default-column-display"], "normal", ["normal", "tabbed"]),
                    Flag("layout.always-center-single-column", "Always center single column", ["layout", "always-center-single-column"]),
                    Flag("layout.empty-workspace-above-first", "Empty workspace above first", ["layout", "empty-workspace-above-first"]),
                    _color("layout.background-color", "Background color", ["layout", "background-color"], "#00000000"),
                    F("layout.default-column-width", "Default column width", ["layout", "default-column-width"], "column-width", "",
                      help="For example: proportion 0.5 or fixed 800. Leave empty to let windows decide."),
                ],
            },
            {
                "title": "Struts",
                "fields": [
                    F("layout.struts.left", "Left", ["layout", "struts", "left"], "int", 0, min=0, max=4000, unit="px"),
                    F("layout.struts.right", "Right", ["layout", "struts", "right"], "int", 0, min=0, max=4000, unit="px"),
                    F("layout.struts.top", "Top", ["layout", "struts", "top"], "int", 0, min=0, max=4000, unit="px"),
                    F("layout.struts.bottom", "Bottom", ["layout", "struts", "bottom"], "int", 0, min=0, max=4000, unit="px"),
                ],
            },
            {
                "title": "Tab Indicator",
                "fields": [
                    Flag("tab-indicator.off", "Disable tab indicator", ["layout", "tab-indicator", "off"]),
                    Flag("tab-indicator.hide-when-single-tab", "Hide with single tab", ["layout", "tab-indicator", "hide-when-single-tab"]),
                    Flag("tab-indicator.place-within-column", "Place within column", ["layout", "tab-indicator", "place-within-column"]),
                    _select("tab-indicator.position", "Position", ["layout", "tab-indicator", "position"], "left", ["left", "right", "top", "bottom"]),
                    F("tab-indicator.gap", "Gap", ["layout", "tab-indicator", "gap"], "int", 5, min=0, max=200, unit="px"),
                    F("tab-indicator.width", "Width", ["layout", "tab-indicator", "width"], "int", 4, min=0, max=100, unit="px"),
                    F("tab-indicator.gaps-between-tabs", "Gaps between tabs", ["layout", "tab-indicator", "gaps-between-tabs"], "int", 0, min=0, max=200, unit="px"),
                    F("tab-indicator.corner-radius", "Corner radius", ["layout", "tab-indicator", "corner-radius"], "int", 0, min=0, max=100, unit="px"),
                    Prop("tab-indicator.length", "Length (total proportion)", ["layout", "tab-indicator", "length"], "total-proportion", "double", 0.5, min=0.05, max=1, step=0.05),
                    _color("tab-indicator.active-color", "Active color", ["layout", "tab-indicator", "active-color"], COLOR_DEFAULT_RING),
                    _color("tab-indicator.inactive-color", "Inactive color", ["layout", "tab-indicator", "inactive-color"], "#505050"),
                    _color("tab-indicator.urgent-color", "Urgent color", ["layout", "tab-indicator", "urgent-color"], "#9b0000"),
                ],
            },
        ],
        "extras": ["preset-widths"],
    }

    appearance = {
        "id": "appearance",
        "title": "Appearance",
        "glyph": "palette",
        "description": "Focus ring, border, shadows, blur and decorations.",
        "sections": [
            {
                "title": "Focus Ring",
                "fields": [
                    Flag("focus-ring.off", "Disable focus ring", ["layout", "focus-ring", "off"]),
                    F("focus-ring.width", "Width", ["layout", "focus-ring", "width"], "int", 4, min=0, max=64, unit="px"),
                    _color("focus-ring.active-color", "Active color", ["layout", "focus-ring", "active-color"], COLOR_DEFAULT_RING),
                    _color("focus-ring.inactive-color", "Inactive color", ["layout", "focus-ring", "inactive-color"], "#505050"),
                    _color("focus-ring.urgent-color", "Urgent color", ["layout", "focus-ring", "urgent-color"], "#9b0000"),
                ],
            },
            {
                "title": "Border",
                "fields": [
                    Flag("border.off", "Disable border", ["layout", "border", "off"]),
                    F("border.width", "Width", ["layout", "border", "width"], "int", 4, min=0, max=64, unit="px"),
                    _color("border.active-color", "Active color", ["layout", "border", "active-color"], "#ffc87f"),
                    _color("border.inactive-color", "Inactive color", ["layout", "border", "inactive-color"], "#505050"),
                    _color("border.urgent-color", "Urgent color", ["layout", "border", "urgent-color"], "#9b0000"),
                ],
            },
            {
                "title": "Shadow",
                "fields": [
                    Flag("shadow.on", "Enable shadows", ["layout", "shadow", "on"]),
                    F("shadow.softness", "Softness (blur radius)", ["layout", "shadow", "softness"], "int", 30, min=0, max=200, unit="px"),
                    F("shadow.spread", "Spread", ["layout", "shadow", "spread"], "int", 5, min=-100, max=200, unit="px"),
                    Prop("shadow.offset-x", "Offset X", ["layout", "shadow", "offset"], "x", "int", 0, min=-500, max=500, unit="px"),
                    Prop("shadow.offset-y", "Offset Y", ["layout", "shadow", "offset"], "y", "int", 5, min=-500, max=500, unit="px"),
                    _color("shadow.color", "Color", ["layout", "shadow", "color"], "#0007"),
                    Flag("shadow.draw-behind-window", "Draw behind window", ["layout", "shadow", "draw-behind-window"]),
                ],
            },
            {
                "title": "Effects & Decorations",
                "fields": [
                    Flag("blur.off", "Disable blur", ["blur", "off"], help="Writes the global blur { off } node. Requires niri 26.04+."),
                    Flag("prefer-no-csd", "Prefer no client-side decorations", ["prefer-no-csd"]),
                    Flag("hotkey-overlay.skip-at-startup", "Skip hotkey overlay at startup", ["hotkey-overlay", "skip-at-startup"]),
                ],
            },
        ],
    }

    def libinput(prefix, label, base, extra_mode="", fields_extra=None):
        path = ["input", base]
        fs = [
            Flag(f"{prefix}.off", "Disable device", path + ["off"]),
            Flag(f"{prefix}.natural-scroll", "Natural scroll", path + ["natural-scroll"]),
            Prop(f"{prefix}.accel-speed", "Accel speed", path + ["accel-speed"], "", "double", 0.2, min=-1, max=1, step=0.05) if False else
            F(f"{prefix}.accel-speed", "Accel speed", path + ["accel-speed"], "double", 0.0, min=-1, max=1, step=0.05),
            _select(f"{prefix}.accel-profile", "Accel profile", path + ["accel-profile"], "adaptive", ["adaptive", "flat"]),
            _select(f"{prefix}.scroll-method", "Scroll method", path + ["scroll-method"],
                    {"touchpad": "two-finger", "mouse": "no-scroll", "trackpoint": "on-button-down"}.get(base, "two-finger"),
                    ["two-finger", "edge", "on-button-down", "no-scroll", "none"]),
        ]
        if base == "touchpad":
            fs[1:1] = [
                Flag(f"{prefix}.tap", "Tap to click", path + ["tap"]),
                Flag(f"{prefix}.dwt", "Disable while typing", path + ["dwt"]),
                Flag(f"{prefix}.dwtp", "Disable while trackpointing", path + ["dwtp"]),
                Flag(f"{prefix}.drag-lock", "Drag lock", path + ["drag-lock"]),
            ]
            fs += [
                F(f"{prefix}.pinch-sensitivity", "Pinch sensitivity", path + ["pinch-sensitivity"], "double", 1.0, min=0, max=10, step=0.1),
                Flag(f"{prefix}.scroll-button-lock", "Scroll button lock", path + ["scroll-button-lock"]),
                Flag(f"{prefix}.disabled-on-external-mouse", "Disable on external mouse", path + ["disabled-on-external-mouse"]),
                _select(f"{prefix}.tap-button-map", "Tap button map", path + ["tap-button-map"], "left-right-middle", ["left-right-middle", "left-middle-right"]),
            ]
        if base == "mouse":
            fs += [F(f"{prefix}.scroll-button", "Scroll button", path + ["scroll-button"], "int", 0, min=0, max=1000)]
        if base == "trackpoint":
            fs += [
                F(f"{prefix}.scroll-button", "Scroll button", path + ["scroll-button"], "int", 273, min=0, max=1000),
                Flag(f"{prefix}.scroll-button-lock", "Scroll button lock", path + ["scroll-button-lock"]),
            ]
        if base in ("mouse", "trackpoint"):
            fs += [Flag(f"{prefix}.middle-emulation", "Middle emulation", path + ["middle-emulation"])]
        return fs

    def kb_xkb(key, label, child, **kw):
        return F(f"keyboard.xkb.{key}", label, ["input", "keyboard", "xkb", child], "string", "", **kw)

    input_page = {
        "id": "input",
        "title": "Input",
        "glyph": "keyboard",
        "description": "Keyboard layout, repeat, touchpad, mouse and trackpoint.",
        "sections": [
            {
                "title": "Keyboard",
                "fields": [
                    kb_xkb("rules", "XKB rules", "rules"),
                    kb_xkb("model", "XKB model", "model"),
                    kb_xkb("layout", "XKB layout", "layout", help="For example us,ru or de. Leave empty to use system settings."),
                    kb_xkb("variant", "XKB variant", "variant"),
                    kb_xkb("options", "XKB options", "options"),
                    Flag("keyboard.numlock", "Enable Num Lock on startup", ["input", "keyboard", "numlock"]),
                    F("keyboard.repeat-delay", "Repeat delay", ["input", "keyboard", "repeat-delay"], "int", 600, min=100, max=2000, unit="ms"),
                    F("keyboard.repeat-rate", "Repeat rate", ["input", "keyboard", "repeat-rate"], "int", 25, min=5, max=100, unit="keys/s"),
                ],
            },
            {
                "title": "Pointer Behavior",
                "fields": [
                    Flag("input.warp-mouse-to-focus", "Warp mouse to focus", ["input", "warp-mouse-to-focus"]),
                    Flag("input.focus-follows-mouse", "Focus follows mouse", ["input", "focus-follows-mouse"]),
                    Prop("input.focus-follows-mouse.max-scroll-amount", "Max scroll amount", ["input", "focus-follows-mouse"], "max-scroll-amount", "string", "0%",
                         help="Used with focus-follows-mouse. 0% makes it work only on fully visible windows."),
                    Flag("input.workspace-auto-back-and-forth", "Workspace auto back-and-forth", ["input", "workspace-auto-back-and-forth"]),
                ],
            },
            {"title": "Touchpad", "fields": libinput("touchpad", "Touchpad", "touchpad")},
            {"title": "Mouse", "fields": libinput("mouse", "Mouse", "mouse")},
            {"title": "Trackpoint", "fields": libinput("trackpoint", "Trackpoint", "trackpoint")},
            {
                "title": "Touchscreen",
                "fields": [
                    Flag("touch.off", "Disable touch", ["input", "touch", "off"]),
                    F("touch.map-to-output", "Map to output", ["input", "touch", "map-to-output"], "string", "",
                      help="Output connector name, for example eDP-1."),
                ],
            },
        ],
    }

    officials = {
        "id": "outputs",
        "title": "Outputs",
        "glyph": "monitor",
        "description": "Live information from niri and per-output configuration.",
        "sections": [],
        "extras": ["outputs"],
    }

    keybinds = {
        "id": "keybinds",
        "title": "Keybinds",
        "glyph": "keyboard",
        "description": "Binds in config.kdl, with duplicate binding detection.",
        "sections": [],
        "extras": ["binds"],
    }

    window_rules = {
        "id": "window-rules",
        "title": "Window Rules",
        "glyph": "app-window",
        "description": "Edit window-rule blocks as KDL. They are validated on save.",
        "sections": [],
        "extras": ["rules-window"],
    }
    layer_rules = {
        "id": "layer-rules",
        "title": "Layer Rules",
        "glyph": "layers",
        "description": "Edit layer-rule blocks for panels, bars and other layer surfaces.",
        "sections": [],
        "extras": ["rules-layer"],
    }

    animations = {
        "id": "animations",
        "title": "Animations",
        "glyph": "sparkles",
        "description": "Global animation settings and per-animation easing or spring curves.",
        "sections": [
            {
                "title": "Global",
                "fields": [
                    Flag("animations.off", "Disable all animations", ["animations", "off"]),
                    F("animations.slowdown", "Slowdown factor", ["animations", "slowdown"], "double", 1.0, min=0.1, max=10, step=0.1,
                      help="Values above 1 slow animations down; below 1 speed them up."),
                ],
            }
        ],
        "extras": ["animations"],
    }

    misc = {
        "id": "misc",
        "title": "Desktop",
        "glyph": "settings",
        "description": "Cursor, overview, clipboard, gestures and screenshots.",
        "sections": [
            {
                "title": "Cursor",
                "fields": [
                    F("cursor.xcursor-theme", "Xcursor theme", ["cursor", "xcursor-theme"], "string", ""),
                    F("cursor.xcursor-size", "Xcursor size", ["cursor", "xcursor-size"], "int", 24, min=8, max=128, unit="px"),
                    Flag("cursor.hide-when-typing", "Hide while typing", ["cursor", "hide-when-typing"]),
                    F("cursor.hide-after-inactive-ms", "Hide after inactivity", ["cursor", "hide-after-inactive-ms"], "int", 0, min=0, max=60000, unit="ms",
                      help="0 disables hiding after inactivity."),
                ],
            },
            {
                "title": "Overview",
                "fields": [
                    F("overview.zoom", "Zoom", ["overview", "zoom"], "double", 0.5, min=0.1, max=2.0, step=0.05),
                    _color("overview.backdrop-color", "Backdrop color", ["overview", "backdrop-color"], "#00000000"),
                ],
            },
            {
                "title": "Clipboard & Hot Corners",
                "fields": [
                    Flag("clipboard.disable-primary", "Disable primary selection", ["clipboard", "disable-primary"]),
                    Flag("gestures.hot-corners.off", "Disable hot corners", ["gestures", "hot-corners", "off"]),
                    *[Flag(f"gestures.hot-corners.{c}", "Hot corner " + c.replace("-", " "), ["gestures", "hot-corners", c]) for c in HOT_CORNERS],
                ],
            },
            {
                "title": "Screenshot",
                "fields": [
                    F("screenshot-path", "Screenshot path", ["screenshot-path"], "string", "",
                      help="Empty resets to niri's default. Supports ~ and strftime(3) patterns."),
                ],
            },
        ],
    }

    environment = {
        "id": "environment",
        "title": "Environment & Startup",
        "glyph": "terminal",
        "description": "Environment variables and processes spawned when niri starts.",
        "sections": [],
        "extras": ["environment"],
    }

    review = {
        "id": "review",
        "title": "Review & Save",
        "glyph": "git-compare",
        "description": "Inspect the unified diff, validate with niri and save with a backup.",
        "sections": [],
        "extras": ["review"],
    }
    backups = {
        "id": "backups",
        "title": "Backups",
        "glyph": "archive",
        "description": "Snapshots kept in the plugin data directory before every save.",
        "sections": [],
        "extras": ["backups"],
    }
    about = {
        "id": "about",
        "title": "About",
        "glyph": "info-circle",
        "description": "Plugin and compositor information.",
        "sections": [],
        "extras": ["about"],
    }

    return [layout, appearance, input_page, officials, keybinds, window_rules, layer_rules,
            animations, misc, environment, review, backups, about]


PAGES = build_pages()
FIELDS: dict[str, dict[str, Any]] = {}
PAGE_FIELDS: dict[str, list[dict[str, Any]]] = {}
for _page in PAGES:
    _keys = []
    for _sec in _page["sections"]:
        for _f in _sec["fields"]:
            FIELDS[_f["key"]] = _f
            _keys.append(_f["key"])
    PAGE_FIELDS[_page["id"]] = _keys


# --------------------------------------------------------------------------- field read/apply


def _cast(f: dict[str, Any], value: Any) -> Any:
    t = f["type"]
    try:
        if t == "bool":
            if isinstance(value, bool):
                return value
            if isinstance(value, str):
                return value.strip().lower() in ("true", "1", "yes", "on")
            return bool(value)
        if t == "int":
            if value is None or value == "":
                return f.get("default", 0)
            return int(float(value))
        if t == "double":
            if value is None or value == "":
                return float(f.get("default", 0))
            return float(value)
    except (TypeError, ValueError):
        raise PluginError(f"Invalid value for {f['label']}: {value!r}")
    if value is None:
        return ""
    if isinstance(value, (str, int, float, bool)):
        return str(value)
    return str(value)


def _parse_column_width(text: str) -> tuple[str, float] | None:
    text = (text or "").strip()
    if not text:
        return None
    m = re.match(r"^(proportion|fixed)\s+(-?\d+(?:\.\d+)?)\s*$", text)
    if not m:
        raise PluginError("Column width must be 'proportion 0.5' or 'fixed 800'.")
    mode, num = m.group(1), float(m.group(2))
    if mode == "proportion" and not (0 <= num <= 1):
        raise PluginError("Proportion must be between 0 and 1.")
    if mode == "fixed" and num < 0:
        raise PluginError("Fixed width cannot be negative.")
    return mode, (int(num) if mode == "fixed" and num.is_integer() else num)


def _read_column_width(flat: list[KdlNode], path: list[str]) -> str:
    node = _find(flat, path)
    if node is None:
        return ""
    for c in node.children:
        if c.name in ("proportion", "fixed") and c.args:
            v = c.args[0]
            if isinstance(v, float) and v.is_integer():
                v = int(v)
            return f"{c.name} {v}"
    return ""


def _apply_column_width(flat: list[KdlNode], f: dict[str, Any], value: Any, primary: str) -> None:
    spec = _parse_column_width("" if value is None else str(value))
    node = _find(flat, f["path"])
    if spec is None:
        if node is not None:
            _remove_node(flat, node)
        return
    node = _ensure(flat, f["path"], primary)
    mode, num = spec
    node.args = []
    node.props = {}
    node.has_block = True
    child = KdlNode(name=mode)
    child.args = [num]
    child.leading_trivia = "\n"
    child.trailing_trivia = "\n"
    node.children = [child]
    node.children_trailing_trivia = ""


def _field_read(flat: list[KdlNode], f: dict[str, Any]) -> dict[str, Any]:
    path = f["path"]
    default = f.get("default")
    typ = f["type"]
    mode = f.get("mode", "arg")
    if typ == "column-width":
        value = _read_column_width(flat, path)
        return {"value": value, "set": value != "", "overridden": value != ""}
    node = _find(flat, path)
    if mode == "flag":
        present = node is not None
        value = present
        return {"value": value, "set": present, "overridden": present != bool(default)}
    if mode == "prop":
        prop = f["prop"]
        if node is not None and prop in node.props:
            value = node.props[prop]
            return {"value": value, "set": True, "overridden": _values_differ(value, default)}
        return {"value": default, "set": False, "overridden": False}
    # arg
    if node is not None and node.args:
        value = node.args[0]
        if value is None:
            value = ""
        return {"value": value, "set": True, "overridden": _values_differ(value, default)}
    return {"value": default, "set": False, "overridden": False}


def _values_differ(a: Any, b: Any) -> bool:
    if isinstance(a, str) and isinstance(b, str):
        return a.strip().lower() != b.strip().lower()
    if isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool) and not isinstance(b, bool):
        return abs(float(a) - float(b)) > 1e-9
    return a != b


def _apply_arg(flat: list[KdlNode], f: dict[str, Any], value: Any, primary: str) -> None:
    path = f["path"]
    default = f.get("default")
    node = _find(flat, path)
    if node is None and value is None and isinstance(default, str):
        return
    # Empty string means "unset" for string fields.
    if f["type"] == "string" and value == "" and (default == "" or default is None):
        if node is not None and node.args:
            node.args = node.args[1:]
            _cleanup_after_arg_removal(flat, node)
        return
    if isinstance(value, str) and value == "" and default == "":
        if node is not None and node.args:
            node.args = node.args[1:]
            _cleanup_after_arg_removal(flat, node)
        return
    node = _ensure(flat, path, primary)
    if node.args:
        node.args[0] = value
    else:
        node.args.append(value)
    node.has_block = node.has_block or bool(node.children)


def _cleanup_after_arg_removal(flat: list[KdlNode], node: KdlNode) -> None:
    if not node.args and not node.props and not node.children and not node.has_block:
        _remove_node(flat, node)


def _apply_field(flat: list[KdlNode], f: dict[str, Any], value: Any, primary: str) -> None:
    typ = f["type"]
    mode = f.get("mode", "arg")
    path = f["path"]
    if typ == "column-width":
        _apply_column_width(flat, f, value, primary)
        return
    if mode == "flag":
        enabled = _cast(f, value)
        node = _find(flat, path)
        if enabled:
            node = _ensure(flat, path, primary)
            node.args = []
            node.props = {}
            node.has_block = False
        elif node is not None:
            _remove_node(flat, node)
        return
    if mode == "prop":
        prop = f["prop"]
        v = _cast(f, value)
        node = _find(flat, path)
        default = f.get("default")
        if (v == "" and isinstance(default, str)) or _values_differ(v, default) is False:
            if node is not None and prop in node.props:
                node.props.pop(prop, None)
            return
        node = _ensure(flat, path, primary)
        node.props[prop] = v
        return
    v = _cast(f, value)
    default = f.get("default")
    # Normalise title-case select values etc. as-is; strings use empty-as-unset.
    if not _values_differ(v, default):
        node = _find(flat, path)
        if node is not None and node.args:
            node.args = node.args[1:]
            _cleanup_after_arg_removal(flat, node)
        return
    _apply_arg(flat, f, v, primary)


def _reset_field(flat: list[KdlNode], f: dict[str, Any], primary: str) -> None:
    typ = f["type"]
    mode = f.get("mode", "arg")
    path = f["path"]
    if typ == "column-width":
        _apply_column_width(flat, f, "", primary)
        return
    if mode == "flag":
        node = _find(flat, path)
        if node is not None:
            _remove_node(flat, node)
        return
    if mode == "prop":
        node = _find(flat, path)
        if node is not None:
            node.props.pop(f["prop"], None)
        return
    node = _find(flat, path)
    if node is not None and node.args:
        node.args = node.args[1:]
        _cleanup_after_arg_removal(flat, node)


# --------------------------------------------------------------------------- lists


def _args_text(args: list[Any]) -> str:
    return " ".join(kdl._val_to_kdl(a) for a in args)


def _parse_args(text: str) -> list[Any]:
    text = (text or "").strip()
    if not text:
        return []
    try:
        nodes = kdl.parse_kdl("__args " + text)
    except Exception as exc:
        raise PluginError(f"Could not parse arguments: {exc}")
    if len(nodes) != 1:
        raise PluginError("Arguments must be on one line.")
    return nodes[0].args


def _find_binds(flat: list[KdlNode]) -> KdlNode | None:
    return _find(flat, ["binds"])


def _read_binds(flat: list[KdlNode]) -> list[dict[str, Any]]:
    binds = _find_binds(flat)
    if binds is None:
        return []
    out = []
    for idx, node in enumerate(binds.children):
        if node.name == "include":
            continue
        action = node.children[0] if node.children else None
        repeat = node.props.get("repeat", True)
        out.append({
            "index": idx,
            "combo": node.name,
            "action": action.name if action else "",
            "args": list(action.args) if action else [],
            "argsText": _args_text(action.args) if action else "",
            "repeat": bool(repeat),
            "repeatSet": "repeat" in node.props,
            "allowWhenLocked": bool(node.props.get("allow-when-locked", False)),
            "cooldownMs": node.props.get("cooldown-ms"),
            "overlayTitle": node.props.get("hotkey-overlay-title", ""),
            "summary": _bind_summary(node, action),
            "actionProps": dict(action.props) if action else {},
            "actionChildren": [c.name for c in action.children] if action else [],
        })
    return out


def _bind_summary(node: KdlNode, action: KdlNode | None) -> str:
    if action is None:
        return f"{node.name} (no action)"
    args = (" " + _args_text(action.args)) if action.args else ""
    flags = []
    if not node.props.get("repeat", True):
        flags.append("no repeat")
    if node.props.get("allow-when-locked"):
        flags.append("locked")
    suffix = (" · " + ", ".join(flags)) if flags else ""
    return f"{action.name}{args}{suffix}"


def _conflicts(binds: list[dict[str, Any]]) -> dict[str, list[int]]:
    groups: dict[str, list[int]] = {}
    for b in binds:
        groups.setdefault(b["combo"], []).append(int(b["index"]))
    return {k: v for k, v in groups.items() if len(v) > 1}


def _make_bind(req: dict[str, Any], old: KdlNode | None) -> KdlNode:
    combo = str(req.get("combo") or "").strip()
    if not combo or any(ch.isspace() for ch in combo):
        raise PluginError("Key combination must be non-empty and contain no spaces.")
    action_name = str(req.get("action") or "").strip()
    if not action_name or any(ch.isspace() for ch in action_name):
        raise PluginError("Action must be a non-empty action name.")
    args = _parse_args(str(req.get("argsText") or ""))
    repeat = req.get("repeat", True)
    if isinstance(repeat, str):
        repeat = repeat.lower() == "true"
    allow_locked = req.get("allowWhenLocked", False)
    if isinstance(allow_locked, str):
        allow_locked = allow_locked.lower() == "true"
    node = KdlNode(name=combo)
    if old is not None:
        node.leading_trivia = old.leading_trivia
    node.args = []
    if allow_locked:
        node.props["allow-when-locked"] = True
    if not repeat:
        node.props["repeat"] = False
    cooldown = req.get("cooldownMs")
    if cooldown not in (None, ""):
        try:
            node.props["cooldown-ms"] = int(cooldown)
        except (TypeError, ValueError):
            raise PluginError("Cooldown must be an integer number of milliseconds.")
    title = str(req.get("overlayTitle") or "")
    if title:
        node.props["hotkey-overlay-title"] = title
    action = KdlNode(name=action_name)
    action.args = args
    if old is not None and old.children and old.children[0].name == action_name:
        action.props = dict(old.children[0].props)
    action.leading_trivia = "\n"
    node.children = [action]
    node.has_block = True
    node.children_trailing_trivia = ""
    return node


def op_bind(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    op = req.get("op")
    binds = _find_binds(flat)
    entries = _read_binds(flat)
    idx = req.get("index")
    try:
        idx = int(idx) if idx is not None else None
    except (TypeError, ValueError):
        raise PluginError("Invalid bind index.")
    if op == "add":
        binds = _ensure(flat, ["binds"], primary)
        binds.has_block = True
        node = _make_bind(req, None)
        node.leading_trivia = "\n"
        binds.children.append(node)
        return
    if binds is None or idx is None or not (0 <= idx < len(binds.children)):
        raise PluginError("Bind not found.")
    node = binds.children[idx]
    if op == "update":
        binds.children[idx] = _make_bind(req, node)
    elif op == "remove":
        binds.children.pop(idx)
    elif op in ("move-up", "move-down"):
        j = idx - 1 if op == "move-up" else idx + 1
        if 0 <= j < len(binds.children):
            binds.children[idx], binds.children[j] = binds.children[j], binds.children[idx]
    elif op == "duplicate":
        dup = kdl.parse_kdl(kdl.write_kdl([_clone(node)]))[0]
        dup.leading_trivia = "\n"
        binds.children.insert(idx + 1, dup)
    else:
        raise PluginError(f"Unknown bind operation: {op}")


def _clone(node: KdlNode) -> KdlNode:
    """Deep-copy a parsed node list through the KDL round trip."""
    copy = kdl.parse_kdl(kdl.write_kdl([node]))[0]
    return copy


def _rule_summary(node: KdlNode) -> str:
    matches = []
    actions = []
    for c in node.children:
        if c.name == "match":
            for k, v in c.props.items():
                matches.append(f"{k}={v if isinstance(v, str) else json.dumps(v)}")
        elif c.name in ("geometry-corner-radius", "block-out-from", "default-column-width", "background-effect"):
            actions.append(c.name)
        elif c.args and isinstance(c.args[0], bool):
            actions.append(c.name if c.args[0] else f"!{c.name}")
        elif c.name not in ("match",):
            actions.append(c.name)
    left = ", ".join(matches) if matches else "(no match — applies globally)"
    right = ", ".join(actions[:5]) + ("…" if len(actions) > 5 else "")
    return left + (" → " + right if right else "")


def _rule_node_name(kind: str) -> str:
    return "layer-rule" if kind == "layer" else "window-rule"


RULE_MATCH_FIELDS: dict[str, dict[str, tuple[str, Any]]] = {
    "window": {
        "app-id": ("regex", ""),
        "title": ("regex", ""),
        "is-active": ("bool", False),
        "is-focused": ("bool", False),
        "is-floating": ("bool", False),
        "is-window-cast-target": ("bool", False),
        "is-urgent": ("bool", False),
        "at-startup": ("bool", False),
    },
    "layer": {
        "namespace": ("regex", ""),
        "layer": ("enum", ""),
        "at-startup": ("bool", False),
    },
}
RULE_LAYER_VALUES = ("background", "bottom", "top", "overlay")
RULE_WINDOW_BOOL_ACTIONS = (
    "open-floating", "open-maximized", "open-fullscreen", "open-focused",
    "clip-to-geometry", "baba-is-float", "variable-refresh-rate",
)
RULE_LAYER_BOOL_ACTIONS = ("place-within-backdrop", "baba-is-float")
RULE_RELATIVE_POSITIONS = ("top-left", "top-right", "bottom-left", "bottom-right")


def _rule_bool(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        return value.strip().lower() in ("true", "1", "yes", "on")
    return bool(value)


def _rule_child(node: KdlNode, name: str) -> KdlNode | None:
    for c in reversed(node.children):
        if c.name == name:
            return c
    return None


def _rule_text_value(node: KdlNode, name: str) -> str:
    c = _rule_child(node, name)
    if c is None or not c.args:
        return ""
    v = c.args[0]
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


def _rule_bool_value(node: KdlNode, name: str) -> bool:
    c = _rule_child(node, name)
    if c is None:
        return False
    if not c.args:
        return True
    return _rule_bool(c.args[0])


def _read_rule_match(node: KdlNode, child_name: str, kind: str) -> dict[str, Any]:
    spec = RULE_MATCH_FIELDS[kind]
    child = _rule_child(node, child_name)
    out: dict[str, Any] = {}
    for key, (typ, default) in spec.items():
        if child is None or key not in child.props:
            out[key] = default
            continue
        val = child.props[key]
        if typ == "bool":
            out[key] = _rule_bool(val)
        else:
            out[key] = str(val)
    return out


def _read_rule_size_block(node: KdlNode, name: str) -> tuple[str, str]:
    c = _rule_child(node, name)
    if c is None:
        return "", ""
    for sub in c.children:
        if sub.name in ("proportion", "fixed") and sub.args:
            v = sub.args[0]
            return sub.name, str(v)
    return "auto", ""


def _read_rule_form(node: KdlNode, kind: str) -> dict[str, Any]:
    match = _read_rule_match(node, "match", kind)
    exclude = _read_rule_match(node, "exclude", kind)
    actions: dict[str, Any] = {}
    bools = RULE_WINDOW_BOOL_ACTIONS if kind == "window" else RULE_LAYER_BOOL_ACTIONS
    for name in bools:
        actions[name] = _rule_bool_value(node, name)
    actions["opacity"] = _rule_text_value(node, "opacity")
    actions["geometry-corner-radius"] = _rule_text_value(node, "geometry-corner-radius")
    actions["block-out-from"] = _rule_text_value(node, "block-out-from")
    if kind == "window":
        actions["open-on-output"] = _rule_text_value(node, "open-on-output")
        actions["default-column-display"] = _rule_text_value(node, "default-column-display")
        cmode, cval = _read_rule_size_block(node, "default-column-width")
        actions["default-column-width-mode"] = cmode
        actions["default-column-width-value"] = cval
        hmode, hval = _read_rule_size_block(node, "default-window-height")
        actions["default-window-height-mode"] = hmode
        actions["default-window-height-value"] = hval
        floating = _rule_child(node, "default-floating-position")
        if floating is None:
            actions["floating-x"], actions["floating-y"], actions["floating-relative-to"] = "", "", ""
        else:
            actions["floating-x"] = str(floating.props.get("x", ""))
            actions["floating-y"] = str(floating.props.get("y", ""))
            actions["floating-relative-to"] = str(floating.props.get("relative-to", ""))
        for name in ("min-width", "min-height", "max-width", "max-height"):
            actions[name] = _rule_text_value(node, name)
    return {"match": match, "exclude": exclude, "actions": actions}


def _read_rules(flat: list[KdlNode], kind: str) -> list[dict[str, Any]]:
    name = _rule_node_name(kind)
    out = []
    for node in flat:
        if node.name != name:
            continue
        # strip leading trivia for the editor text
        saved = node.leading_trivia
        node.leading_trivia = ""
        text = kdl.write_kdl([node]).strip()
        node.leading_trivia = saved
        out.append({
            "index": len(out), "summary": _rule_summary(node), "text": text,
            "form": _read_rule_form(node, kind),
        })
    return out


def _rule_parse_float(value: Any, label: str, minimum: float | None = None, maximum: float | None = None) -> float | None:
    text = "" if value is None else str(value).strip()
    if text == "":
        return None
    try:
        num = float(text)
    except ValueError:
        raise PluginError(f"{label} must be a number.")
    if minimum is not None and num < minimum:
        raise PluginError(f"{label} must be at least {minimum:g}.")
    if maximum is not None and num > maximum:
        raise PluginError(f"{label} must be at most {maximum:g}.")
    return num


def _rule_parse_int(value: Any, label: str, minimum: int | None = None) -> int | None:
    num = _rule_parse_float(value, label, minimum=minimum)
    if num is None:
        return None
    if abs(num - round(num)) > 1e-9:
        raise PluginError(f"{label} must be a whole number.")
    return int(round(num))


def _rule_num_out(num: float) -> int | float:
    return int(round(num)) if abs(num - round(num)) < 1e-9 else num


def _set_rule_child(node: KdlNode, name: str, replacement: KdlNode | None) -> None:
    idx = None
    for i, c in enumerate(node.children):
        if c.name == name:
            idx = i
            break
    if replacement is None:
        if idx is not None:
            node.children.pop(idx)
        return
    if idx is None:
        replacement.leading_trivia = ""
        node.children.append(replacement)
    else:
        old = node.children[idx]
        replacement.leading_trivia = old.leading_trivia
        replacement.trailing_trivia = old.trailing_trivia
        replacement.children_trailing_trivia = old.children_trailing_trivia
        node.children[idx] = replacement


def _apply_rule_match(node: KdlNode, child_name: str, kind: str, data: Any) -> None:
    data = data if isinstance(data, dict) else {}
    spec = RULE_MATCH_FIELDS[kind]
    existing = _rule_child(node, child_name)
    props = dict(existing.props) if existing is not None else {}
    for key, (typ, _default) in spec.items():
        val = data.get(key)
        if typ == "bool":
            if _rule_bool(val):
                props[key] = True
            else:
                props.pop(key, None)
        elif typ == "regex":
            text = "" if val is None else str(val).strip()
            if text:
                props[key] = KdlRawString(text)
            elif key in props and isinstance(props[key], str) and str(props[key]) == "":
                # Keep an explicitly written empty regex property (e.g. app-id="")
                # so a read-then-save round trip does not silently alter the rule.
                pass
            else:
                props.pop(key, None)
        else:
            text = "" if val is None else str(val).strip()
            if key == "layer" and text and text not in RULE_LAYER_VALUES:
                raise PluginError("Layer must be background, bottom, top or overlay.")
            if text:
                props[key] = text
            else:
                props.pop(key, None)
    if not props:
        if existing is not None:
            node.children.remove(existing)
        return
    if existing is None:
        order = 0 if child_name == "match" else 1
        child = KdlNode(name=child_name, props=props, leading_trivia="")
        node.children.insert(min(order, len(node.children)), child)
    else:
        existing.props = props


def _rule_string_action(node: KdlNode, name: str, value: Any, allowed: tuple[str, ...]) -> None:
    text = "" if value is None else str(value).strip()
    if text == "":
        _set_rule_child(node, name, None)
        return
    if text not in allowed:
        raise PluginError(f"{name} must be one of: {', '.join(allowed)}.")
    _set_rule_child(node, name, KdlNode(name=name, args=[text]))


def _rule_number_action(node: KdlNode, name: str, value: Any, label: str,
                        minimum: float | None = None, maximum: float | None = None) -> None:
    num = _rule_parse_float(value, label, minimum=minimum, maximum=maximum)
    if num is None:
        _set_rule_child(node, name, None)
    else:
        _set_rule_child(node, name, KdlNode(name=name, args=[_rule_num_out(num)]))


def _rule_size_block(node: KdlNode, name: str, label: str, mode_value: Any, value: Any) -> None:
    mode = "" if mode_value is None else str(mode_value).strip()
    if mode == "":
        _set_rule_child(node, name, None)
        return
    if mode == "auto":
        _set_rule_child(node, name, KdlNode(name=name, has_block=True))
        return
    if mode not in ("proportion", "fixed"):
        raise PluginError(f"{label} mode must be empty, auto, proportion or fixed.")
    raw = "" if value is None else str(value).strip()
    if raw == "":
        raise PluginError(f"{label} needs a value.")
    num = _rule_parse_float(raw, label + " value", minimum=0.0)
    assert num is not None
    if mode == "proportion" and num > 1.0:
        raise PluginError(f"{label} proportion must be between 0 and 1.")
    child = KdlNode(name=mode, args=[_rule_num_out(num)])
    _set_rule_child(node, name, KdlNode(name=name, children=[child], has_block=True))


def _apply_rule_form(node: KdlNode, kind: str, form: dict[str, Any]) -> None:
    _apply_rule_match(node, "match", kind, form.get("match"))
    _apply_rule_match(node, "exclude", kind, form.get("exclude"))
    actions = form.get("actions") if isinstance(form.get("actions"), dict) else {}
    bools = RULE_WINDOW_BOOL_ACTIONS if kind == "window" else RULE_LAYER_BOOL_ACTIONS
    for name in bools:
        if _rule_bool(actions.get(name)):
            _set_rule_child(node, name, KdlNode(name=name, args=[True]))
        else:
            _set_rule_child(node, name, None)
    _rule_string_action(node, "block-out-from", actions.get("block-out-from"),
                        ("screen-capture", "screencast"))
    _rule_number_action(node, "opacity", actions.get("opacity"), "Opacity", 0.0, 1.0)
    _rule_number_action(node, "geometry-corner-radius", actions.get("geometry-corner-radius"),
                        "Corner radius", 0.0)
    if kind == "window":
        output = "" if actions.get("open-on-output") is None else str(actions.get("open-on-output")).strip()
        if output:
            _set_rule_child(node, "open-on-output", KdlNode(name="open-on-output", args=[output]))
        else:
            _set_rule_child(node, "open-on-output", None)
        _rule_string_action(node, "default-column-display", actions.get("default-column-display"),
                            ("normal", "tabbed"))
        _rule_size_block(node, "default-column-width", "Default column width",
                         actions.get("default-column-width-mode"), actions.get("default-column-width-value"))
        _rule_size_block(node, "default-window-height", "Default window height",
                         actions.get("default-window-height-mode"), actions.get("default-window-height-value"))
        fx = "" if actions.get("floating-x") is None else str(actions.get("floating-x")).strip()
        fy = "" if actions.get("floating-y") is None else str(actions.get("floating-y")).strip()
        rel = "" if actions.get("floating-relative-to") is None else str(actions.get("floating-relative-to")).strip()
        if fx == "" and fy == "":
            _set_rule_child(node, "default-floating-position", None)
        else:
            if fx == "" or fy == "":
                raise PluginError("Floating position needs both X and Y.")
            if rel and rel not in RULE_RELATIVE_POSITIONS:
                raise PluginError("Floating position must be top-left, top-right, bottom-left or bottom-right.")
            xi = _rule_parse_int(fx, "Floating X")
            yi = _rule_parse_int(fy, "Floating Y")
            props: dict[str, Any] = {"x": xi, "y": yi}
            if rel:
                props["relative-to"] = rel
            _set_rule_child(node, "default-floating-position",
                            KdlNode(name="default-floating-position", props=props))
        for name, label in (("min-width", "Minimum width"), ("min-height", "Minimum height"),
                            ("max-width", "Maximum width"), ("max-height", "Maximum height")):
            num = _rule_parse_int(actions.get(name), label, minimum=0)
            if num is None:
                _set_rule_child(node, name, None)
            else:
                _set_rule_child(node, name, KdlNode(name=name, args=[num]))


def op_rule(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    kind = "layer" if req.get("kind") == "layer" else "window"
    name = _rule_node_name(kind)
    op = req.get("op")
    nodes = [n for n in flat if n.name == name]
    idx = req.get("index")
    try:
        idx = int(idx) if idx is not None else None
    except (TypeError, ValueError):
        raise PluginError("Invalid rule index.")

    def parse_text(text: str) -> KdlNode:
        try:
            parsed = kdl.parse_kdl(text or "")
        except Exception as exc:
            raise PluginError(f"Invalid KDL: {exc}")
        if len(parsed) != 1 or parsed[0].name != name:
            raise PluginError(f"The text must contain exactly one top-level {name} block.")
        parsed[0].args = parsed[0].args or []
        return parsed[0]

    form = req.get("form") if isinstance(req.get("form"), dict) else None
    if op == "add":
        if form is not None:
            new = KdlNode(name=name, has_block=True)
            try:
                _apply_rule_form(new, kind, form)
            except PluginError:
                raise
        else:
            text = req.get("text")
            if not text:
                if kind == "layer":
                    text = 'layer-rule {\n    match namespace="^waybar$"\n}'
                else:
                    text = 'window-rule {\n    match app-id=r#"^app-id$"#\n}'
            new = parse_text(str(text))
        new.source_file = Path(primary)
        new.leading_trivia = "\n"
        new._primary_order = _next_order(flat, primary)
        flat.append(new)
        return
    if idx is None or not (0 <= idx < len(nodes)):
        raise PluginError("Rule not found.")
    node = nodes[idx]
    if op == "update":
        if form is not None:
            new = _clone(node)
            _apply_rule_form(new, kind, form)
            new.source_file = node.source_file
            new.leading_trivia = node.leading_trivia
            new._primary_order = getattr(node, "_primary_order", 0)
        else:
            new = parse_text(str(req.get("text") or ""))
            new.source_file = node.source_file
            new.leading_trivia = node.leading_trivia
            new._primary_order = getattr(node, "_primary_order", 0)
        pos = flat.index(node)
        flat[pos] = new
    elif op == "remove":
        flat.remove(node)
    elif op == "duplicate":
        new = _clone(node)
        new.source_file = node.source_file
        new.leading_trivia = "\n"
        new._primary_order = _next_order(flat, primary)
        flat.insert(flat.index(node) + 1, new)
    elif op in ("move-up", "move-down"):
        j = idx - 1 if op == "move-up" else idx + 1
        if 0 <= j < len(nodes):
            other = nodes[j]
            a, b = getattr(node, "_primary_order", 0), getattr(other, "_primary_order", 0)
            node._primary_order, other._primary_order = b, a
            ia, ib = flat.index(node), flat.index(other)
            flat[ia], flat[ib] = flat[ib], flat[ia]
    else:
        raise PluginError(f"Unknown rule operation: {op}")


def _anim_set_child(node: KdlNode, name: str, args: list[Any], props: dict[str, Any] | None = None) -> KdlNode:
    existing = _get_child(node, name)
    if existing is not None:
        existing.args = list(args)
        if props is not None:
            existing.props = dict(props)
        return existing
    child = KdlNode(name=name)
    child.args = list(args)
    if props:
        child.props = dict(props)
    child.leading_trivia = "\n"
    node.children.append(child)
    node.has_block = True
    return child


def _anim_remove_children(node: KdlNode, names: set[str]) -> None:
    node.children = [c for c in node.children if c.name not in names]


def _anim_ensure_node(root: KdlNode, name: str, primary: str) -> KdlNode:
    node = _get_child(root, name)
    if node is not None:
        node.has_block = True
        return node
    node = KdlNode(name=name)
    node.leading_trivia = "\n"
    node.has_block = True
    node.source_file = root.source_file or Path(primary)
    root.children.append(node)
    root.has_block = True
    return node


def _set_anim_sources(node: KdlNode, source: Path) -> None:
    node.source_file = source
    for c in node.children:
        _set_anim_sources(c, source)


def _force_anim_multiline(node: KdlNode) -> None:
    if node.children and not any(
        ("\n" in c.leading_trivia) or ("\n" in c.trailing_trivia) for c in node.children
    ):
        node.children[0].leading_trivia = "\n" + node.children[0].leading_trivia


def _curve_arg_text(v: Any) -> str:
    if isinstance(v, float):
        if v.is_integer():
            return f"{v:.1f}"
        return f"{v:.3f}".rstrip("0").rstrip(".")
    return str(v)


def _animation_curve_args(text: Any) -> list[Any]:
    raw = str(text or "").strip()
    if not raw:
        raise PluginError("Curve cannot be empty.")
    parts = raw.split()
    if parts[0] == "cubic-bezier":
        if len(parts) != 5:
            raise PluginError("Cubic bezier needs four numbers: x1 y1 x2 y2.")
        try:
            x1, y1, x2, y2 = (float(v) for v in parts[1:])
        except ValueError:
            raise PluginError("Cubic bezier control points must be numbers.")
        for v in (x1, y1, x2, y2):
            if v != v or v in (float("inf"), float("-inf")):
                raise PluginError("Cubic bezier control points must be finite numbers.")
        if not (0.0 <= x1 <= 1.0 and 0.0 <= x2 <= 1.0):
            raise PluginError("Cubic bezier x1 and x2 must be between 0 and 1.")
        if not (-1.0 <= y1 <= 2.0 and -1.0 <= y2 <= 2.0):
            raise PluginError("Cubic bezier y1 and y2 must be between -1 and 2.")
        return ["cubic-bezier", round(x1, 3), round(y1, 3), round(x2, 3), round(y2, 3)]
    if len(parts) != 1:
        raise PluginError("Use a named curve such as ease-out-expo, or cubic-bezier x1 y1 x2 y2.")
    return [parts[0]]


def _read_animation(anim_root: KdlNode | None, name: str) -> dict[str, Any]:
    base = {
        "name": name, "present": False, "enabled": True, "kind": "spring", "animationKind": "spring",
        "durationMs": 250, "curve": "ease-out-expo", "dampingRatio": 1.0, "stiffness": 1000,
        "epsilon": 0.0001, "customShader": False,
    }
    node = _get_child(anim_root, name)
    if node is None:
        return base
    base["present"] = True
    off = _get_child(node, "off")
    enabled = off is None
    base["enabled"] = enabled
    base["customShader"] = any(c.name == "custom-shader" for c in node.children)
    spring = _get_child(node, "spring")
    dur = _get_child(node, "duration-ms")
    curve = _get_child(node, "curve")
    easing = _get_child(node, "easing")
    if spring is not None and dur is None and curve is None and easing is None:
        anim_kind = "spring"
        base["dampingRatio"] = float(spring.props.get("damping-ratio", 1.0))
        base["stiffness"] = float(spring.props.get("stiffness", 1000))
        base["epsilon"] = float(spring.props.get("epsilon", 0.0001))
    else:
        anim_kind = "easing"
        if dur is not None and dur.args:
            try:
                base["durationMs"] = int(float(dur.args[0]))
            except (TypeError, ValueError):
                pass
        if curve is not None and curve.args:
            if str(curve.args[0]) == "cubic-bezier" and len(curve.args) > 1:
                base["curve"] = "cubic-bezier " + " ".join(_curve_arg_text(x) for x in curve.args[1:])
            elif len(curve.args) > 1:
                base["curve"] = " ".join(str(x) for x in curve.args)
            else:
                base["curve"] = str(curve.args[0])
        elif easing is not None:
            bez = _get_child(easing, "bezier")
            if bez is not None and bez.args:
                base["curve"] = "bezier " + " ".join(str(x) for x in bez.args)
            elif easing.args:
                base["curve"] = " ".join(str(x) for x in easing.args)
    base["animationKind"] = anim_kind
    base["kind"] = "off" if not enabled else anim_kind
    return base


def _read_animations(flat: list[KdlNode]) -> list[dict[str, Any]]:
    root = _find(flat, ["animations"])
    out = []
    for name, label, glyph in ANIMATIONS:
        a = _read_animation(root, name)
        a["label"] = label
        a["glyph"] = glyph
        if a["animationKind"] == "spring":
            detail = f"spring · damping {a['dampingRatio']} · stiffness {a['stiffness']:g} · eps {a['epsilon']:g}"
        else:
            detail = f"easing {a['durationMs']} ms · {a['curve']}"
        if not a["enabled"]:
            detail = "Disabled"
        elif not a["present"]:
            detail = "Default · " + detail
        if a.get("customShader"):
            detail = detail + " · custom shader"
        a["summary"] = detail
        out.append(a)
    return out


def op_animation(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    op = req.get("op", "set")
    name = str(req.get("name") or "").strip()
    if not name or any(c.isspace() for c in name):
        raise PluginError("Invalid animation name.")
    root = _find(flat, ["animations"])
    if op == "clear":
        if root is not None:
            for c in list(root.children):
                if c.name == name:
                    root.children.remove(c)
            if not root.children and not root.args and not root.props:
                _remove_node(flat, root)
        return
    if op == "enable":
        enabled = req.get("enabled") is True or str(req.get("enabled")).lower() == "true"
        if not enabled:
            root = _ensure(flat, ["animations"], primary)
            root.has_block = True
            node = _anim_ensure_node(root, name, primary)
            if _get_child(node, "off") is None:
                off = KdlNode("off")
                off.leading_trivia = "\n"
                node.children.insert(0, off)
        else:
            if root is None:
                return
            node = _get_child(root, name)
            if node is None:
                return
            _anim_remove_children(node, {"off"})
            if not node.children and not node.args and not node.props:
                root.children.remove(node)
            if not root.children and not root.args and not root.props:
                _remove_node(flat, root)
        return
    if op == "duration":
        try:
            dur = int(float(req.get("durationMs", 250)))
        except (TypeError, ValueError):
            raise PluginError("Duration must be a number of milliseconds.")
        if dur < 1 or dur > 100000:
            raise PluginError("Duration must be between 1 and 100000 ms.")
        root = _ensure(flat, ["animations"], primary)
        root.has_block = True
        node = _anim_ensure_node(root, name, primary)
        _anim_remove_children(node, {"spring", "easing"})
        _anim_set_child(node, "duration-ms", [dur])
        _force_anim_multiline(node)
        return
    if op == "curve":
        curve_args = _animation_curve_args(req.get("curve"))
        root = _ensure(flat, ["animations"], primary)
        root.has_block = True
        node = _anim_ensure_node(root, name, primary)
        _anim_remove_children(node, {"spring", "easing"})
        _anim_set_child(node, "curve", curve_args)
        _force_anim_multiline(node)
        return
    if op != "set":
        raise PluginError(f"Unknown animation operation: {op}")
    root = _ensure(flat, ["animations"], primary)
    root.has_block = True
    old = _get_child(root, name)
    extras = [c for c in old.children if c.name not in ANIM_KNOWN_CHILDREN] if old is not None else []
    node = KdlNode(name=name)
    node.leading_trivia = old.leading_trivia if old is not None else "\n"
    node.has_block = True
    node.source_file = old.source_file if old is not None and old.source_file else (root.source_file or Path(primary))
    kind = req.get("kind", "spring")
    children: list[KdlNode] = []
    if kind == "off":
        child = KdlNode("off")
        child.leading_trivia = "\n"
        children.append(child)
    elif kind == "spring":
        child = KdlNode("spring")
        child.props = {
            "damping-ratio": _number(req.get("dampingRatio", 1.0), float),
            "stiffness": _number(req.get("stiffness", 1000), int),
            "epsilon": _number(req.get("epsilon", 0.0001), float),
        }
        child.leading_trivia = "\n"
        children.append(child)
    else:
        try:
            dur = int(float(req.get("durationMs", 250)))
        except (TypeError, ValueError):
            raise PluginError("Duration must be a number of milliseconds.")
        dur_node = KdlNode("duration-ms")
        dur_node.args = [dur]
        dur_node.leading_trivia = "\n"
        curve_node = KdlNode("curve")
        curve_node.args = _animation_curve_args(req.get("curve") or "ease-out-expo")
        curve_node.leading_trivia = "\n"
        children.extend([dur_node, curve_node])
    for extra in extras:
        extra.leading_trivia = "\n"
        children.append(extra)
    node.children = children
    node.children_trailing_trivia = ""
    _set_anim_sources(node, root.source_file or Path(primary))
    _set_child(root, node)


# --------------------------------------------------------------------------- animation presets


def _anim_preset_source(source_id: Any) -> dict[str, Any]:
    sid = str(source_id or "").strip()
    for source in ANIM_PRESET_SOURCES:
        if sid in (source["id"], source["slug"]):
            return source
    raise PluginError(f"Unknown animation preset source: {source_id}")


def _anim_preset_name(name: Any) -> str:
    value = str(name or "").strip()
    if (not value or "/" in value or "\\" in value or value in (".", "..")
            or not value.endswith(".kdl") or len(value) > 200):
        raise PluginError("Invalid preset file name.")
    return value


def _anim_display_name(stem: str) -> str:
    return stem.replace("-", " ").replace("_", " ").title()


def _anim_state(paths: dict[str, Any]) -> dict[str, Any]:
    raw = _read_json(paths["anim_state"], {})
    if not isinstance(raw, dict):
        raw = {}
    prev = raw.get("prevAnimations")
    active = raw.get("activePreset")
    return {
        "activePreset": active if isinstance(active, str) and active else None,
        "prevAnimations": prev if isinstance(prev, str) else None,
    }


def _list_local_presets(paths: dict[str, Any]) -> list[dict[str, Any]]:
    base = paths["presets"]
    out: list[dict[str, Any]] = []
    if not base.is_dir():
        return out
    titles = {s["slug"]: s["title"] for s in ANIM_PRESET_SOURCES}
    for sub in sorted(base.iterdir(), key=lambda p: p.name):
        if not sub.is_dir():
            continue
        for f in sorted(sub.glob("*.kdl"), key=lambda p: p.name):
            out.append({
                "source": sub.name,
                "slug": sub.name,
                "sourceLabel": titles.get(sub.name, sub.name),
                "name": f.name,
                "displayName": _anim_display_name(f.stem),
                "local": True,
            })
    return out


def _anim_info(data_dir: str) -> dict[str, Any]:
    paths = data_paths(data_dir)
    state = _anim_state(paths)
    return {
        "activePreset": state["activePreset"],
        "canRestore": state["prevAnimations"] is not None,
        "localPresets": _list_local_presets(paths),
        "sources": [
            {k: s[k] for k in ("id", "title", "description", "repo")}
            for s in ANIM_PRESET_SOURCES
        ],
    }


def _url_fetch(url: str, timeout: float = 12.0) -> str:
    req = urllib.request.Request(url, headers={
        "User-Agent": "niri-settings/0.1",
        "Accept": "application/vnd.github+json",
    })
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8")
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        reason = getattr(exc, "reason", exc)
        raise PluginError(f"Unable to fetch {url}: {reason}", "network")


def _cmd_animations_info(data_dir: str) -> dict[str, Any]:
    return {"info": _anim_info(data_dir)}


def _cmd_preset_fetch(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    source = _anim_preset_source(req.get("source"))
    paths = data_paths(data_dir)
    cache = _read_json(paths["preset_cache"], {})
    if not isinstance(cache, dict):
        cache = {}
    cached = cache.get(source["id"])
    if (req.get("refresh") is not True and isinstance(cached, dict)
            and isinstance(cached.get("entries"), list)
            and time.time() - float(cached.get("timestamp") or 0) <= ANIM_PRESET_CACHE_TTL):
        return {"source": source["id"], "entries": cached["entries"], "cached": True}
    raw = _url_fetch(source["api"])
    try:
        listing = json.loads(raw)
    except ValueError:
        raise PluginError("The preset source did not return valid JSON.", "network")
    if not isinstance(listing, list):
        raise PluginError("The preset source returned an unexpected response.", "network")
    entries = []
    for item in listing:
        if not isinstance(item, dict):
            continue
        name = item.get("name")
        if not isinstance(name, str) or item.get("type") != "file" or not name.endswith(".kdl"):
            continue
        entries.append({
            "name": name,
            "displayName": _anim_display_name(name[:-4]),
            "downloadUrl": item.get("download_url") or source["raw"].format(name=urllib.parse.quote(name)),
            "htmlUrl": item.get("html_url") or source["repo"],
        })
    entries.sort(key=lambda e: e["displayName"].lower())
    cache[source["id"]] = {"timestamp": time.time(), "entries": entries}
    _write_json(paths["preset_cache"], cache)
    return {"source": source["id"], "entries": entries, "cached": False}


def _validate_preset_text(text: str) -> KdlNode:
    try:
        nodes = kdl.parse_kdl(text)
    except Exception as exc:
        raise PluginError(f"Preset is not valid KDL: {exc}")
    anim = next((n for n in nodes if n.name == "animations"), None)
    if anim is None:
        raise PluginError("Preset has no animations block — nothing applied.")
    return anim


def _cmd_preset_download(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    source = _anim_preset_source(req.get("source"))
    name = _anim_preset_name(req.get("name"))
    paths = data_paths(data_dir)
    url = source["raw"].format(name=urllib.parse.quote(name))
    text = _url_fetch(url)
    _validate_preset_text(text)
    dest = paths["presets"] / source["slug"] / name
    _atomic_write(dest, text)
    return {"source": source["id"], "name": name, "info": _anim_info(data_dir)}


def _cmd_preset_delete(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    source = _anim_preset_source(req.get("source"))
    name = _anim_preset_name(req.get("name"))
    paths = data_paths(data_dir)
    dest = paths["presets"] / source["slug"] / name
    if not dest.is_file():
        raise PluginError("Downloaded preset not found.")
    dest.unlink()
    try:
        dest.parent.rmdir()
    except OSError:
        pass
    return {"source": source["id"], "name": name, "info": _anim_info(data_dir)}


def op_anim_preset(flat: list[KdlNode], req: dict[str, Any], primary: str, data_dir: str) -> None:
    op = req.get("op", "apply")
    paths = data_paths(data_dir)
    state = _anim_state(paths)
    if op == "restore":
        prev = state["prevAnimations"]
        if prev is None:
            raise PluginError("No previous animations snapshot is available.")
        user_anim = _find(flat, ["animations"])
        snap_anim = None
        if prev.strip():
            try:
                snap_nodes = kdl.parse_kdl(prev)
            except Exception as exc:
                raise PluginError(f"Saved animations snapshot is not valid KDL: {exc}")
            snap_anim = next((n for n in snap_nodes if n.name == "animations"), None)
        if snap_anim is None:
            if user_anim is not None:
                _remove_node(flat, user_anim)
        else:
            if user_anim is None:
                user_anim = _ensure(flat, ["animations"], primary)
                user_anim.leading_trivia = snap_anim.leading_trivia or "\n"
            user_anim.has_block = True
            user_anim.args = list(snap_anim.args)
            user_anim.props = dict(snap_anim.props)
            user_anim.children = list(snap_anim.children)
            _set_anim_sources(user_anim, user_anim.source_file or Path(primary))
            _force_anim_multiline(user_anim)
        _write_json(paths["anim_state"], {"activePreset": None, "prevAnimations": None})
        return
    if op != "apply":
        raise PluginError(f"Unknown animation preset operation: {op}")
    source = _anim_preset_source(req.get("source"))
    name = _anim_preset_name(req.get("name"))
    display = str(req.get("displayName") or "").strip() or _anim_display_name(name[:-4])
    if req.get("local") is True:
        path = paths["presets"] / source["slug"] / name
        if not path.is_file():
            raise PluginError("Downloaded preset was not found.")
        try:
            text = path.read_text()
        except OSError as exc:
            raise PluginError(f"Could not read preset: {exc}")
    else:
        url = source["raw"].format(name=urllib.parse.quote(name))
        text = _url_fetch(url)
    preset_anim = _validate_preset_text(text)
    user_anim = _find(flat, ["animations"])
    prev = state["prevAnimations"]
    if prev is None:
        if user_anim is not None:
            snap = KdlNode(name="animations")
            snap.args = list(user_anim.args)
            snap.props = dict(user_anim.props)
            snap.children = list(user_anim.children)
            prev = kdl.write_kdl([snap])
        else:
            prev = ""
    state["prevAnimations"] = prev
    state["activePreset"] = display
    _write_json(paths["anim_state"], state)
    if user_anim is None:
        user_anim = _ensure(flat, ["animations"], primary)
        user_anim.leading_trivia = "\n"
    user_anim.has_block = True
    user_anim.args = list(preset_anim.args)
    user_anim.props = dict(preset_anim.props)
    user_anim.children = list(preset_anim.children)
    _set_anim_sources(user_anim, user_anim.source_file or Path(primary))
    _force_anim_multiline(user_anim)


def _number(v: Any, typ):
    try:
        return typ(float(v)) if typ is int else typ(v)
    except (TypeError, ValueError):
        raise PluginError(f"Invalid number: {v!r}")


def _read_presets(flat: list[KdlNode], target: str) -> list[dict[str, Any]]:
    name = "preset-column-widths" if target == "column" else "preset-window-heights"
    node = _find(flat, ["layout", name])
    out = []
    if node is None:
        return out
    for c in node.children:
        if c.name in ("proportion", "fixed") and c.args:
            out.append({"index": len(out), "mode": c.name, "value": c.args[0],
                        "text": f"{c.name} {c.args[0]}"})
    return out


def op_preset(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    target = "window" if req.get("target") == "window" else "column"
    name = "preset-column-widths" if target == "column" else "preset-window-heights"
    path = ["layout", name]
    op = req.get("op", "add")
    req_mode = req.get("mode", "proportion")
    req_value = req.get("value", 0.5 if req_mode == "proportion" else 800)
    if op in ("add", "update"):
        if req_mode not in ("proportion", "fixed"):
            raise PluginError("Width preset mode must be proportion or fixed.")
        spec = _parse_column_width(f"{req_mode} {req_value}")
        assert spec is not None
        mode, val = spec
    node = _find(flat, path)
    idx = req.get("index")
    try:
        idx = int(idx) if idx is not None else None
    except (TypeError, ValueError):
        raise PluginError("Invalid preset index.")
    if op == "add":
        node = _ensure(flat, path, primary)
        node.has_block = True
        child = KdlNode(name=mode)
        child.args = [val]
        child.leading_trivia = "\n"
        node.children.append(child)
        return
    if node is None:
        raise PluginError("No presets configured.")
    children = [c for c in node.children if c.name in ("proportion", "fixed")]
    if idx is None or not (0 <= idx < len(children)):
        raise PluginError("Preset not found.")
    child = children[idx]
    if op == "update":
        new = KdlNode(name=mode)
        new.args = [val]
        new.leading_trivia = child.leading_trivia
        node.children[node.children.index(child)] = new
    elif op == "remove":
        node.children.remove(child)
        if not node.children and not node.args and not node.props:
            _remove_node(flat, node)
    else:
        raise PluginError(f"Unknown preset operation: {op}")


def _read_env(flat: list[KdlNode]) -> list[dict[str, Any]]:
    node = _find(flat, ["environment"])
    out = []
    if node is None:
        return out
    for c in node.children:
        out.append({"index": len(out), "name": c.name,
                    "value": c.args[0] if c.args else ""})
    return out


def op_env(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    op = req.get("op", "add")
    name = str(req.get("name") or "").strip()
    value = req.get("value")
    value = "" if value is None else str(value)
    if op in ("add", "update"):
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", name):
            raise PluginError("Environment variable names must match [A-Za-z_][A-Za-z0-9_]*.")
    node = _find(flat, ["environment"])
    idx = req.get("index")
    try:
        idx = int(idx) if idx is not None else None
    except (TypeError, ValueError):
        raise PluginError("Invalid environment index.")
    if op == "add":
        node = _ensure(flat, ["environment"], primary)
        node.has_block = True
        child = KdlNode(name=name)
        child.args = [value]
        child.leading_trivia = "\n"
        node.children.append(child)
        return
    if node is None or idx is None or not (0 <= idx < len(node.children)):
        raise PluginError("Environment entry not found.")
    child = node.children[idx]
    if op == "update":
        new = KdlNode(name=name)
        new.args = [value]
        new.leading_trivia = child.leading_trivia
        node.children[idx] = new
    elif op == "remove":
        node.children.pop(idx)
        if not node.children and not node.args and not node.props:
            _remove_node(flat, node)
    else:
        raise PluginError(f"Unknown environment operation: {op}")


STARTUP_NAMES = {"spawn": "spawn-at-startup", "spawn-sh": "spawn-sh-at-startup"}


def _read_startup(flat: list[KdlNode]) -> list[dict[str, Any]]:
    out = []
    for n in flat:
        if n.name not in ("spawn-at-startup", "spawn-sh-at-startup"):
            continue
        kind = "spawn-sh" if n.name == "spawn-sh-at-startup" else "spawn"
        if kind == "spawn":
            text = _args_text(n.args)
        else:
            text = str(n.args[0]) if n.args else ""
        out.append({"index": len(out), "kind": kind, "text": text, "summary": text})
    return out


def op_startup(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    op = req.get("op", "add")
    kind = "spawn-sh" if req.get("kind") == "spawn-sh" else "spawn"
    text = str(req.get("text") or "").strip()
    nodes = [n for n in flat if n.name in ("spawn-at-startup", "spawn-sh-at-startup")]
    idx = req.get("index")
    try:
        idx = int(idx) if idx is not None else None
    except (TypeError, ValueError):
        raise PluginError("Invalid startup index.")

    def make_node(lead: str) -> KdlNode:
        if not text:
            raise PluginError("Command cannot be empty.")
        node = KdlNode(name=STARTUP_NAMES[kind])
        node.leading_trivia = lead
        if kind == "spawn":
            args = _parse_args(text)
            if not args:
                raise PluginError("Command cannot be empty.")
            node.args = args
        else:
            node.args = [text]
        return node

    if op == "add":
        node = make_node("\n")
        node.source_file = Path(primary)
        node._primary_order = _next_order(flat, primary)
        # Insert right after the last startup node if any, but ordering is handled by _primary_order.
        flat.append(node)
        return
    if idx is None or not (0 <= idx < len(nodes)):
        raise PluginError("Startup entry not found.")
    node = nodes[idx]
    if op == "update":
        new = make_node(node.leading_trivia)
        new.source_file = node.source_file
        new._primary_order = getattr(node, "_primary_order", 0)
        flat[flat.index(node)] = new
    elif op == "remove":
        flat.remove(node)
    elif op in ("move-up", "move-down"):
        j = idx - 1 if op == "move-up" else idx + 1
        if 0 <= j < len(nodes):
            other = nodes[j]
            a, b = getattr(node, "_primary_order", 0), getattr(other, "_primary_order", 0)
            node._primary_order, other._primary_order = b, a
            ia, ib = flat.index(node), flat.index(other)
            flat[ia], flat[ib] = flat[ib], flat[ia]
    else:
        raise PluginError(f"Unknown startup operation: {op}")


# --------------------------------------------------------------------------- outputs


def _configured_outputs(flat: list[KdlNode]) -> list[dict[str, Any]]:
    names: list[str] = []
    nodes: dict[str, KdlNode] = {}
    for n in flat:
        if n.name == "output" and n.args and isinstance(n.args[0], str):
            name = n.args[0]
            if name not in nodes:
                names.append(name)
            nodes[name] = n
    out = []
    for name in names:
        n = nodes[name]
        pos = _get_child(n, "position")
        mode = _get_child(n, "mode")
        scale = _get_child(n, "scale")
        transform = _get_child(n, "transform")
        vrr = _get_child(n, "variable-refresh-rate")
        out.append({
            "name": name,
            "configured": True,
            "fields": {
                "off": _child_flag(n, "off"),
                "mode": str(mode.args[0]) if mode and mode.args else "",
                "scale": scale.args[0] if scale and scale.args else None,
                "transform": str(transform.args[0]) if transform and transform.args else "",
                "x": pos.props.get("x") if pos is not None else None,
                "y": pos.props.get("y") if pos is not None else None,
                "vrr": vrr is not None,
                "vrrOnDemand": bool(vrr.props.get("on-demand", False)) if vrr is not None else False,
            },
        })
    return out


def _live_outputs() -> dict[str, Any]:
    try:
        proc = subprocess.run(["niri", "msg", "--json", "outputs"], capture_output=True,
                              text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return {}
    if proc.returncode != 0:
        return {}
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return {}
    out = {}
    for name, info in (data or {}).items():
        logical = info.get("logical") or {}
        modes = []
        for m in info.get("modes") or []:
            modes.append({
                "width": m.get("width"), "height": m.get("height"),
                "refresh": (m.get("refresh_rate") or 0) / 1000.0,
                "preferred": bool(m.get("is_preferred")),
                "current": (info.get("modes") or []).index(m) == info.get("current_mode"),
            })
        out[name] = {
            "make": info.get("make"), "model": info.get("model"),
            "modes": modes,
            "logical": {
                "x": logical.get("x"), "y": logical.get("y"),
                "width": logical.get("width"), "height": logical.get("height"),
                "scale": logical.get("scale"), "transform": logical.get("transform"),
            },
            "vrrSupported": bool(info.get("vrr_supported")),
            "vrrEnabled": bool(info.get("vrr_enabled")),
        }
    return out


def op_output_set(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    name = str(req.get("name") or "").strip()
    field = str(req.get("field") or "").strip()
    value = req.get("value")
    if not name:
        raise PluginError("Output name is missing.")
    node = None
    for n in flat:
        if n.name == "output" and n.args and n.args[0] == name:
            node = n
    if node is None:
        node = _ensure(flat, ["output"], primary)
        node.args = [name]

    def ensure_child(child_name: str) -> KdlNode:
        child = _get_child(node, child_name)
        if child is None:
            child = KdlNode(child_name)
            child.leading_trivia = "\n"
            node.children.append(child)
            node.has_block = True
        return child

    def remove_child(child_name: str) -> None:
        child = _get_child(node, child_name)
        if child is not None:
            node.children.remove(child)

    if field == "off":
        enabled = value is True or str(value).lower() == "true"
        if enabled:
            ensure_child("off")
        else:
            remove_child("off")
    elif field in ("mode", "scale", "transform"):
        text = "" if value is None else str(value).strip()
        if not text:
            remove_child(field)
        else:
            child = ensure_child(field)
            if field == "mode":
                if not re.match(r"^\d+x\d+(\.\d+)?(@\d+(\.\d+)?)?$", text):
                    raise PluginError("Mode must look like 1920x1080 or 1920x1080@144.")
                child.args = [text]
            elif field == "scale":
                try:
                    num = float(text)
                except ValueError:
                    raise PluginError("Scale must be a number.")
                if not (0.25 <= num <= 10):
                    raise PluginError("Scale must be between 0.25 and 10.")
                child.args = [int(num) if num.is_integer() else num]
            else:
                allowed = ["normal", "90", "180", "270", "flipped", "flipped-90",
                           "flipped-180", "flipped-270"]
                if text not in allowed:
                    raise PluginError("Invalid transform.")
                child.args = [text]
    elif field in ("x", "y"):
        if value in (None, ""):
            pos = _get_child(node, "position")
            if pos is not None:
                pos.props.pop(field, None)
                if not pos.props:
                    node.children.remove(pos)
        else:
            pos = ensure_child("position")
            other = "y" if field == "x" else "x"
            try:
                pos.props[field] = int(float(value))
            except (TypeError, ValueError):
                raise PluginError("Position must be an integer.")
            if other not in pos.props:
                # niri requires both x and y on `position`; seed the other axis from the live layout.
                live_logical = (_live_outputs().get(name) or {}).get("logical") or {}
                try:
                    pos.props[other] = int(live_logical.get(other) or 0)
                except (TypeError, ValueError):
                    pos.props[other] = 0
    elif field == "vrr":
        enabled = value is True or str(value).lower() == "true"
        if enabled:
            ensure_child("variable-refresh-rate")
        else:
            remove_child("variable-refresh-rate")
    elif field == "vrr-on-demand":
        enabled = value is True or str(value).lower() == "true"
        if enabled:
            child = ensure_child("variable-refresh-rate")
            child.props["on-demand"] = True
        else:
            child = _get_child(node, "variable-refresh-rate")
            if child is not None:
                child.props.pop("on-demand", None)
    else:
        raise PluginError(f"Unknown output field: {field}")
    # Drop a completely empty output block only if the user removed its only settings?
    # Keep configured output nodes; they are intentional.


def op_output_add(flat: list[KdlNode], req: dict[str, Any], primary: str) -> None:
    name = str(req.get("name") or "").strip()
    if not name or any(ch.isspace() for ch in name):
        raise PluginError("Enter a valid output connector name, for example eDP-1 or HDMI-A-1.")
    for n in flat:
        if n.name == "output" and n.args and n.args[0] == name:
            raise PluginError(f"An output block for {name} already exists.")
    node = KdlNode(name="output")
    node.args = [name]
    node.source_file = Path(primary)
    node.leading_trivia = "\n"
    node._primary_order = _next_order(flat, primary)
    node.has_block = True
    node.children_trailing_trivia = ""
    flat.append(node)


def op_output_remove(flat: list[KdlNode], req: dict[str, Any]) -> None:
    name = str(req.get("name") or "").strip()
    found = False
    for n in list(flat):
        if n.name == "output" and n.args and n.args[0] == name:
            flat.remove(n)
            found = True
    if not found:
        raise PluginError("Output block not found.")


# --------------------------------------------------------------------------- state


def _norm_json(v: Any) -> str:
    return json.dumps(v, sort_keys=True, default=str)


def _core_lists(flat: list[KdlNode]) -> dict[str, Any]:
    binds = _read_binds(flat)
    return {
        "binds": binds,
        "bindConflicts": _conflicts(binds),
        "windowRules": _read_rules(flat, "window"),
        "layerRules": _read_rules(flat, "layer"),
        "animations": _read_animations(flat),
        "presetWidths": _read_presets(flat, "column"),
        "presetHeights": _read_presets(flat, "window"),
        "environment": _read_env(flat),
        "startup": _read_startup(flat),
    }


LIST_LABELS = {
    "binds": "keybinds", "windowRules": "window rules", "layerRules": "layer rules",
    "animations": "animations", "presetWidths": "column width presets",
    "presetHeights": "window height presets", "environment": "environment variables",
    "startup": "startup commands", "outputs": "output settings",
}


def _state(data_dir: str) -> dict[str, Any]:
    paths = data_paths(data_dir)
    primary = primary_path()
    orig_files = _read_orig_files()
    oflat, otouched, owarn = _flatten(orig_files, primary)
    draft = None
    raw_draft = _read_json(paths["draft"], None)
    if isinstance(raw_draft, dict) and isinstance(raw_draft.get("files"), dict):
        base = raw_draft.get("base") or {}
        current_base = {p: hashlib.sha256(t.encode()).hexdigest() for p, t in orig_files.items()}
        if base == current_base:
            draft = raw_draft["files"]
        else:
            # External edit while a draft was pending: never overwrite it.
            try:
                paths["draft"].unlink()
            except OSError:
                pass
            try:
                paths["undo"].unlink()
            except OSError:
                pass
            owarn = list(owarn) + ["Discarded a stale unsaved draft because the config changed on disk."]
    files = dict(draft) if draft is not None else dict(orig_files)
    flat, touched, warnings = _flatten(files, primary)

    fields = {key: _field_read(flat, f) for key, f in FIELDS.items()}
    ofields = {key: _field_read(oflat, f) for key, f in FIELDS.items()}
    changed_fields = [k for k in FIELDS if _norm_json(fields[k]["value"]) != _norm_json(ofields[k]["value"])]

    lists = _core_lists(flat)
    olists = _core_lists(oflat)
    CORE_LISTS = ("binds", "windowRules", "layerRules", "animations", "presetWidths",
                  "presetHeights", "environment", "startup")
    changed_lists = [k for k in CORE_LISTS if _norm_json(lists[k]) != _norm_json(olists[k])]

    changed_groups = set()
    for key in changed_fields:
        page = next((p["id"] for p in PAGES if key in PAGE_FIELDS[p["id"]]), None)
        if page:
            changed_groups.add(page)
    key_to_list = {
        "binds": "keybinds", "windowRules": "window-rules", "layerRules": "layer-rules",
        "animations": "animations", "presetWidths": "layout", "presetHeights": "layout",
        "environment": "environment", "startup": "environment",
    }
    for name in changed_lists:
        changed_groups.add(key_to_list.get(name, "about"))

    undo = _read_json(paths["undo"], {"undo": [], "redo": []})
    if not isinstance(undo, dict):
        undo = {"undo": [], "redo": []}
    undo_stack = undo.get("undo") if isinstance(undo.get("undo"), list) else []
    redo_stack = undo.get("redo") if isinstance(undo.get("redo"), list) else []

    # dirty compares draft files with originals (draft may include extra files).
    dirty = False
    if draft is not None:
        dirty = any(draft.get(k) != orig_files.get(k) for k in set(draft) | set(orig_files))
        if not dirty:
            draft = None

    warnings_all = []
    for w in list(owarn) + list(warnings):
        if w not in warnings_all:
            warnings_all.append(w)
    live = _live_outputs()
    cfg_outputs = _configured_outputs(flat)
    by_name = {o["name"]: o for o in cfg_outputs}
    for name, info in live.items():
        if name in by_name:
            by_name[name]["live"] = info
            by_name[name]["fields"]["live"] = True
        else:
            cfg_outputs.append({"name": name, "configured": False, "live": info,
                                "fields": {"off": False, "mode": "", "scale": None, "transform": "",
                                           "x": None, "y": None, "vrr": False, "vrrOnDemand": False}})
    for o in cfg_outputs:
        o.setdefault("live", None)
        o["running"] = bool(live)
    lists["outputs"] = cfg_outputs
    if _norm_json(_configured_outputs(flat)) != _norm_json(_configured_outputs(oflat)):
        if "outputs" not in changed_lists:
            changed_lists.append("outputs")
        changed_groups.add("outputs")

    # Pending count is the number of changed fields plus changed list groups.
    pending = len(changed_fields) + len(changed_lists)
    if dirty and pending == 0:
        pending = 1
    return {
        "primary": primary,
        "configDir": str(Path(primary).parent),
        "dirty": bool(dirty),
        "pending": pending,
        "changedFields": changed_fields,
        "changedGroups": sorted(changed_groups),
        "changedLists": changed_lists,
        "fields": fields,
        "lists": lists,
        "warnings": warnings_all,
        "sourceFiles": sorted(touched | set(files)),
        "canUndo": len(undo_stack) > 0,
        "canRedo": len(redo_stack) > 0,
        "niriRunning": bool(os.environ.get("NIRI_SOCKET")),
        "draft": bool(draft is not None),
        "listLabels": LIST_LABELS,
    }


# --------------------------------------------------------------------------- draft / undo


def _begin_edit(data_dir: str) -> tuple[dict[str, Any], str, dict[str, str], list[KdlNode], set[str], list[str], dict[str, Any]]:
    """Load current files (draft or originals), flatten and return editing context."""
    paths = data_paths(data_dir)
    primary = primary_path()
    orig_files = _read_orig_files()
    raw_draft = _read_json(paths["draft"], None)
    draft_files = None
    if isinstance(raw_draft, dict) and isinstance(raw_draft.get("files"), dict):
        base = raw_draft.get("base") or {}
        if base == {p: hashlib.sha256(t.encode()).hexdigest() for p, t in orig_files.items()}:
            draft_files = raw_draft["files"]
        else:
            for k in ("draft", "undo"):
                try:
                    paths[k].unlink()
                except OSError:
                    pass
    current = dict(draft_files) if draft_files is not None else dict(orig_files)
    flat, touched, warnings = _flatten(current, primary)
    ctx = {
        "paths": paths, "primary": primary, "orig": orig_files, "current": current,
        "draft_raw": raw_draft,
    }
    return ctx, primary, current, flat, touched, warnings, paths


def _commit_edit(data_dir: str, ctx: dict[str, Any], flat: list[KdlNode], touched: set[str],
                 push_undo: bool = True) -> dict[str, Any]:
    paths = data_paths(data_dir)
    primary = ctx["primary"]
    new_files = _serialize(ctx["current"], flat, touched, primary)
    undo_doc = _read_json(paths["undo"], {"undo": [], "redo": []})
    if not isinstance(undo_doc, dict):
        undo_doc = {"undo": [], "redo": []}
    undo_stack = undo_doc.get("undo") if isinstance(undo_doc.get("undo"), list) else []
    redo_stack = undo_doc.get("redo") if isinstance(undo_doc.get("redo"), list) else []
    if push_undo:
        undo_stack.append(ctx["current"])
        undo_stack = undo_stack[-UNDO_LIMIT:]
        redo_stack = []
    base = {p: hashlib.sha256(t.encode()).hexdigest() for p, t in ctx["orig"].items()}
    _write_json(paths["undo"], {"undo": undo_stack, "redo": redo_stack})
    _write_json(paths["draft"], {"base": base, "files": new_files})
    return _state(data_dir)


def _cmd_set(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    key = str(req.get("key") or "")
    if key not in FIELDS:
        raise PluginError(f"Unknown setting: {key}", "unknown_field")
    ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
    _apply_field(flat, FIELDS[key], req.get("value"), primary)
    return {"state": _commit_edit(data_dir, ctx, flat, touched)}


def _cmd_reset(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    key = str(req.get("key") or "")
    if key not in FIELDS:
        raise PluginError(f"Unknown setting: {key}", "unknown_field")
    ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
    _reset_field(flat, FIELDS[key], primary)
    return {"state": _commit_edit(data_dir, ctx, flat, touched)}


def _cmd_discard(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    paths = data_paths(data_dir)
    for k in ("draft", "undo"):
        try:
            paths[k].unlink()
        except OSError:
            pass
    return {"state": _state(data_dir)}


def _cmd_undo(req: dict[str, Any], data_dir: str, redo: bool = False) -> dict[str, Any]:
    paths = data_paths(data_dir)
    primary = primary_path()
    orig_files = _read_orig_files()
    undo_doc = _read_json(paths["undo"], {"undo": [], "redo": []})
    if not isinstance(undo_doc, dict):
        undo_doc = {"undo": [], "redo": []}
    src_key, dst_key = ("redo", "undo") if redo else ("undo", "redo")
    src = undo_doc.get(src_key) or []
    dst = undo_doc.get(dst_key) or []
    if not src:
        raise PluginError("Nothing to redo." if redo else "Nothing to undo.")
    current = None
    raw_draft = _read_json(paths["draft"], None)
    if isinstance(raw_draft, dict) and isinstance(raw_draft.get("files"), dict):
        current = raw_draft["files"]
    if current is None:
        ctx, p, files, flat, touched, warn, _ = _begin_edit(data_dir)
        current = _serialize(files, flat, touched, p)
    restored = src.pop()
    dst.append(current)
    _write_json(paths["undo"], {src_key: src, dst_key: dst})
    base = {p: hashlib.sha256(t.encode()).hexdigest() for p, t in orig_files.items()}
    _write_json(paths["draft"], {"base": base, "files": restored})
    # If the restored snapshot equals the original files, drop the draft cleanly.
    state = _state(data_dir)
    if restored == orig_files:
        for k in ("draft", "undo"):
            try:
                paths[k].unlink()
            except OSError:
                pass
        return {"state": _state(data_dir)}
    return {"state": state}


# --------------------------------------------------------------------------- validation, diff, save, backups


def _niri_validate(files: dict[str, str], primary: str, data_dir: str) -> tuple[bool, str]:
    """Validate a virtual file set with `niri validate` using includes rewritten into a temp dir."""
    tmp = Path(tempfile.mkdtemp(prefix="validate-", dir=data_dir))
    try:
        base = Path(primary).parent
        mapping: dict[str, str] = {}
        for i, path in enumerate(files):
            p = Path(path)
            try:
                rel = p.relative_to(base)
                target = tmp / "cfg" / rel
            except ValueError:
                target = tmp / "ext" / str(i) / p.name
            mapping[path] = str(target)
        primary_mapped = mapping.get(primary)
        if primary_mapped is None:
            primary_mapped = str(tmp / "cfg" / Path(primary).name)
            mapping[primary] = primary_mapped
        flat, touched, _ = _flatten(files, primary)
        groups: dict[str, list[KdlNode]] = {}
        for node in flat:
            src = str(node.source_file or primary)
            if node.name == "include" and node.args:
                tgt = _include_target(src, node.args[0])
                if tgt in mapping:
                    node.args[0] = mapping[tgt]
            groups.setdefault(src, []).append(node)
        for path in set(files) | set(groups):
            nodes = groups.get(path, [])
            if path == primary:
                nodes = sorted(nodes, key=lambda n: getattr(n, "_primary_order", 0))
            target = Path(mapping.get(path, str(tmp / "ext" / "unknown")))
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(kdl.write_kdl(nodes))
        try:
            proc = subprocess.run(["niri", "validate", "-c", primary_mapped],
                                  capture_output=True, text=True, timeout=15)
        except FileNotFoundError:
            raise PluginError("The niri command was not found. Install niri to validate and save.", "missing_niri")
        except subprocess.SubprocessError as exc:
            raise PluginError(f"Could not run niri validate: {exc}")
        if proc.returncode == 0:
            return True, ""
        out = (proc.stderr or "") + (proc.stdout or "")
        return False, ANSI_RE.sub("", out).strip()[:6000]
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _unified_diff(orig_files: dict[str, str], files: dict[str, str]) -> str:
    chunks = []
    for path in sorted(set(orig_files) | set(files)):
        a = orig_files.get(path, "")
        b = files.get(path, "")
        if a == b:
            continue
        try:
            rel = os.path.relpath(path, Path(primary_path()).parent)
        except ValueError:
            rel = path
        diff = "".join(difflib.unified_diff(a.splitlines(keepends=True), b.splitlines(keepends=True),
                                            fromfile=f"a/{rel}", tofile=f"b/{rel}", n=3))
        chunks.append(diff)
    return "".join(chunks)


def _prune_backups(backups_dir: Path, limit: int = BACKUP_LIMIT) -> None:
    if not backups_dir.is_dir():
        return
    dirs = [p for p in backups_dir.iterdir() if p.is_dir()]
    dirs.sort(key=lambda p: p.name, reverse=True)
    for p in dirs[limit:]:
        shutil.rmtree(p, ignore_errors=True)


def _make_backup(data_dir: str, files: dict[str, str], kind: str = "manual") -> dict[str, Any]:
    paths = data_paths(data_dir)
    backups = paths["backups"]
    backups.mkdir(parents=True, exist_ok=True)
    ts = time.strftime("%Y-%m-%d_%H-%M-%S")
    name = ts
    suffix = 1
    while (backups / name).exists():
        suffix += 1
        name = f"{ts}-{suffix}"
    bdir = backups / name
    (bdir / "f").mkdir(parents=True, exist_ok=True)
    entries = []
    for i, (path, text) in enumerate(sorted(files.items())):
        rel = f"f/{i}.kdl"
        (bdir / rel).write_text(text)
        try:
            display = os.path.relpath(path, str(Path(primary_path()).parent))
        except ValueError:
            display = path
        entries.append({"path": path, "display": display, "file": rel})
    primary = primary_path()
    manifest = {"name": name, "created": time.strftime("%Y-%m-%dT%H:%M:%S"), "kind": kind,
                "primary": primary, "files": entries}
    _write_json(bdir / "manifest.json", manifest)
    _prune_backups(backups)
    return manifest


def _list_backups(data_dir: str) -> list[dict[str, Any]]:
    bdir = data_paths(data_dir)["backups"]
    out = []
    if not bdir.is_dir():
        return out
    for d in sorted(bdir.iterdir(), key=lambda p: p.name, reverse=True):
        if not d.is_dir():
            continue
        m = _read_json(d / "manifest.json", None)
        if not isinstance(m, dict):
            continue
        out.append({"name": d.name, "created": m.get("created", ""), "kind": m.get("kind", "save"),
                    "files": [f.get("display", f.get("path", "")) for f in m.get("files", [])]})
    return out


def _load_backup_files(name: str, data_dir: str) -> tuple[dict[str, str], dict[str, Any]]:
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        raise PluginError("Invalid backup name.")
    bdir = data_paths(data_dir)["backups"] / name
    m = _read_json(bdir / "manifest.json", None)
    if not isinstance(m, dict):
        raise PluginError("Backup manifest is missing or unreadable.")
    files = {}
    for entry in m.get("files", []):
        try:
            files[entry["path"]] = (bdir / entry["file"]).read_text()
        except (OSError, KeyError):
            raise PluginError(f"Backup file is missing: {entry.get('display', entry.get('path', '?'))}")
    return files, m


def _write_files_real(files: dict[str, str], orig_files: dict[str, str]) -> list[str]:
    written = []
    for path, text in files.items():
        p = Path(path)
        # Ensure parent exists even for newly introduced includes.
        p.parent.mkdir(parents=True, exist_ok=True)
        if orig_files.get(path) == text and Path(os.path.realpath(p) if p.is_symlink() else p).exists():
            continue
        _atomic_write(p, text)
        written.append(path)
    return written


def _cmd_save(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    paths = data_paths(data_dir)
    primary = primary_path()
    orig_files = _read_orig_files()
    raw_draft = _read_json(paths["draft"], None)
    if not isinstance(raw_draft, dict) or not isinstance(raw_draft.get("files"), dict):
        raise PluginError("There are no unsaved changes.", "no_changes")
    files = raw_draft["files"]
    if all(files.get(k) == orig_files.get(k) for k in set(files) | set(orig_files)) and set(files) == set(orig_files):
        raise PluginError("There are no unsaved changes.", "no_changes")
    ok, output = _niri_validate(files, primary, data_dir)
    if not ok:
        raise PluginError("niri validate rejected the configuration:\n" + output, "validation_failed")
    _make_backup(data_dir, orig_files, "save")
    _write_files_real(files, orig_files)
    for k in ("draft", "undo"):
        try:
            paths[k].unlink()
        except OSError:
            pass
    return {"state": _state(data_dir), "validated": True}


def _cmd_backups(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    return {"backups": _list_backups(data_dir)}


def _cmd_backup_create(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    orig_files = _read_orig_files()
    if not orig_files:
        raise PluginError("No niri config was found to back up.")
    m = _make_backup(data_dir, orig_files, "manual")
    return {"backups": _list_backups(data_dir), "created": m["name"]}


def _cmd_restore(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    name = str(req.get("name") or "")
    files, manifest = _load_backup_files(name, data_dir)
    primary = manifest.get("primary") or primary_path()
    if primary not in files:
        raise PluginError("This backup does not contain the primary config file.")
    ok, output = _niri_validate(files, primary, data_dir)
    if not ok:
        raise PluginError("niri validate rejected this backup:\n" + output, "validation_failed")
    orig_files = _read_orig_files()
    _make_backup(data_dir, orig_files, "pre-restore")
    _write_files_real(files, orig_files)
    paths = data_paths(data_dir)
    for k in ("draft", "undo"):
        try:
            paths[k].unlink()
        except OSError:
            pass
    return {"state": _state(data_dir), "restored": name}


def _cmd_delete_backup(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    name = str(req.get("name") or "")
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        raise PluginError("Invalid backup name.")
    bdir = data_paths(data_dir)["backups"] / name
    if not bdir.is_dir():
        raise PluginError("Backup not found.")
    shutil.rmtree(bdir)
    return {"backups": _list_backups(data_dir)}


def _load_payload(data_dir: str) -> dict[str, Any]:
    state = _state(data_dir)
    return {
        "pages": PAGES,
        "curveOptions": CURVES,
        "state": state,
        "about": _about_info(),
    }


def _cmd_set_config(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    raw_path = str(req.get("config") or "").strip()
    if not raw_path:
        raise PluginError("Enter a path to a Niri config file.")
    path = os.path.normpath(os.path.abspath(os.path.expanduser(raw_path)))
    p = Path(path)
    if not p.exists():
        raise PluginError(f"No config file found at {path}.")
    if not p.is_file():
        raise PluginError(f"That path is not a file: {path}")
    try:
        p.read_text()
    except (OSError, UnicodeError) as exc:
        raise PluginError(f"Could not read {path}: {exc}")
    if _state(data_dir).get("dirty"):
        raise PluginError("Save or discard your changes before opening another config.", "dirty")
    global _CONFIG_OVERRIDE
    _CONFIG_OVERRIDE = path
    paths = data_paths(data_dir)
    _atomic_write(paths["config_path"], path)
    for k in ("draft", "undo"):
        try:
            paths[k].unlink()
        except OSError:
            pass
    try:
        paths["anim_state"].unlink()
    except OSError:
        pass
    return _load_payload(data_dir)


def _raw_files(data_dir: str) -> dict[str, Any]:
    ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
    orig = ctx["orig"]
    keys = sorted(set(current) | set(orig))
    ordered: list[str] = []
    if primary in keys:
        ordered.append(primary)
    for path in keys:
        if path != primary:
            ordered.append(path)
    base_dir = Path(primary).parent
    files = []
    for path in ordered:
        display = os.path.relpath(path, base_dir)
        if display.startswith(".."):
            display = path
        content = current.get(path)
        if content is None:
            content = orig.get(path, "")
        files.append({
            "path": path,
            "display": display,
            "content": content,
            "modified": current.get(path) != orig.get(path),
            "primary": path == primary,
        })
    return {"files": files, "primary": primary}


def _cmd_raw_files(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    raw = _raw_files(data_dir)
    raw["state"] = _state(data_dir)
    return raw


def _cmd_raw_save(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    raw_path = str(req.get("path") or "").strip()
    text = req.get("text")
    if not isinstance(text, str):
        raise PluginError("Raw config text must be a string.")
    ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
    allowed = set(current) | set(ctx["orig"]) | {primary}
    wanted = os.path.normpath(os.path.abspath(os.path.expanduser(raw_path))) if raw_path else ""
    match = None
    for path in allowed:
        if path == raw_path or path == wanted:
            match = path
            break
    if match is None:
        raise PluginError("That file is not part of the current Niri configuration.")
    new_files = dict(current)
    new_files[match] = text
    if current.get(match) == text:
        raw = _raw_files(data_dir)
        raw["state"] = _state(data_dir)
        return raw
    undo_doc = _read_json(paths["undo"], {"undo": [], "redo": []})
    if not isinstance(undo_doc, dict):
        undo_doc = {"undo": [], "redo": []}
    undo_stack = undo_doc.get("undo") if isinstance(undo_doc.get("undo"), list) else []
    undo_stack.append(dict(current))
    undo_stack = undo_stack[-UNDO_LIMIT:]
    base = {p: hashlib.sha256(t.encode()).hexdigest() for p, t in ctx["orig"].items()}
    _write_json(paths["undo"], {"undo": undo_stack, "redo": []})
    _write_json(paths["draft"], {"base": base, "files": new_files})
    raw = _raw_files(data_dir)
    raw["state"] = _state(data_dir)
    return raw


def _editor_argv(data_dir: str) -> list[str] | None:
    """Editor command from the plugin data dir; None means use the desktop default."""
    try:
        text = data_paths(data_dir)["editor_command"].read_text().strip()
    except OSError:
        text = ""
    if not text:
        return None
    try:
        argv = shlex.split(text)
    except ValueError as exc:
        raise PluginError(f"Editor command: {exc}.")
    if not argv:
        return None
    if not shutil.which(argv[0]):
        raise PluginError(f"Editor not found: {argv[0]}", "missing_editor")
    return argv


def _cmd_open_config(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
    allowed = set(current) | set(ctx["orig"]) | {primary}
    wanted = str(req.get("path") or "").strip()
    target = primary
    if wanted:
        norm = os.path.normpath(os.path.abspath(os.path.expanduser(wanted)))
        match = next((p for p in allowed if p == wanted or p == norm), None)
        if match is None:
            raise PluginError("That file is not part of the current Niri configuration.")
        target = match
    argv = _editor_argv(data_dir)
    if argv is None:
        if not shutil.which("xdg-open"):
            raise PluginError(
                "xdg-open was not found. Write an editor command to "
                f"{paths['editor_command']} to choose one.",
                "missing_editor",
            )
        argv = ["xdg-open"]
    try:
        subprocess.Popen(
            argv + [target],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as exc:
        raise PluginError(f"Could not open the editor: {exc}")
    return {"path": target, "editor": " ".join(argv)}


def _cmd_load(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    primary = primary_path()
    if not Path(primary).exists():
        raise PluginError(f"No niri config found at {primary}. Start niri once or create the file.", "no_config")
    _state(data_dir)  # validates/discards stale drafts as a side effect
    return _load_payload(data_dir)


def _about_info() -> dict[str, Any]:
    niri_version = ""
    try:
        proc = subprocess.run(["niri", "--version"], capture_output=True, text=True, timeout=3)
        niri_version = (proc.stdout or proc.stderr or "").strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return {
        "pluginId": "zayaan/niri-settings",
        "version": "0.1.0",
        "niriVersion": niri_version,
        "configPath": primary_path(),
        "inspiration": "Inspired by NiriMod (MIT) and Umbriel Settings. Vendored KDL parser from NiriMod (MIT).",
    }


def _cmd_review(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    paths = data_paths(data_dir)
    primary = primary_path()
    orig = _read_orig_files()
    raw = _read_json(paths["draft"], None)
    files = raw.get("files") if isinstance(raw, dict) and isinstance(raw.get("files"), dict) else orig
    return {"diff": _unified_diff(orig, files), "dirty": files != orig,
            "sourceFiles": sorted(files), "primary": primary}


def _cmd_validate(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    """Validate the draft without saving (review page)."""
    paths = data_paths(data_dir)
    primary = primary_path()
    raw = _read_json(paths["draft"], None)
    if not isinstance(raw, dict) or not isinstance(raw.get("files"), dict):
        return {"valid": True, "message": "No changes to validate."}
    ok, output = _niri_validate(raw["files"], primary, data_dir)
    return {"valid": ok, "output": output}


def _cmd_about(req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    return {"about": _about_info(), "backups": _list_backups(data_dir)}


def _dispatch(command: str, req: dict[str, Any], data_dir: str) -> dict[str, Any]:
    if command == "load":
        return _cmd_load(req, data_dir)
    if command == "set-config":
        return _cmd_set_config(req, data_dir)
    if command == "raw-files":
        return _cmd_raw_files(req, data_dir)
    if command == "raw-save":
        return _cmd_raw_save(req, data_dir)
    if command == "open-config":
        return _cmd_open_config(req, data_dir)
    if command == "state":
        return {"state": _state(data_dir)}
    if command == "set":
        return _cmd_set(req, data_dir)
    if command == "reset":
        return _cmd_reset(req, data_dir)
    if command == "discard":
        return _cmd_discard(req, data_dir)
    if command == "undo":
        return _cmd_undo(req, data_dir, False)
    if command == "redo":
        return _cmd_undo(req, data_dir, True)
    if command == "save":
        return _cmd_save(req, data_dir)
    if command == "review":
        return _cmd_review(req, data_dir)
    if command == "validate":
        return _cmd_validate(req, data_dir)
    if command == "animations-info":
        return _cmd_animations_info(data_dir)
    if command == "preset-fetch":
        return _cmd_preset_fetch(req, data_dir)
    if command == "preset-download":
        return _cmd_preset_download(req, data_dir)
    if command == "preset-delete":
        return _cmd_preset_delete(req, data_dir)
    if command == "anim-preset":
        ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
        op_anim_preset(flat, req, primary, data_dir)
        return {"state": _commit_edit(data_dir, ctx, flat, touched), "animInfo": _anim_info(data_dir)}
    if command in ("bind", "rule", "animation", "preset", "env", "startup", "output-set",
                   "output-add", "output-remove"):
        ctx, primary, current, flat, touched, warnings, paths = _begin_edit(data_dir)
        if command == "bind":
            op_bind(flat, req, primary)
        elif command == "rule":
            op_rule(flat, req, primary)
        elif command == "animation":
            op_animation(flat, req, primary)
        elif command == "preset":
            op_preset(flat, req, primary)
        elif command == "env":
            op_env(flat, req, primary)
        elif command == "startup":
            op_startup(flat, req, primary)
        elif command == "output-set":
            op_output_set(flat, req, primary)
        elif command == "output-add":
            op_output_add(flat, req, primary)
        elif command == "output-remove":
            op_output_remove(flat, req)
        return {"state": _commit_edit(data_dir, ctx, flat, touched)}
    if command == "backups":
        return _cmd_backups(req, data_dir)
    if command == "backup-create":
        return _cmd_backup_create(req, data_dir)
    if command == "restore":
        return _cmd_restore(req, data_dir)
    if command == "delete-backup":
        return _cmd_delete_backup(req, data_dir)
    if command == "about":
        return _cmd_about(req, data_dir)
    raise PluginError(f"Unknown command: {command}", "unknown_command")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Niri Settings plugin backend")
    parser.add_argument("command")
    parser.add_argument("--request", required=True)
    parser.add_argument("--response", required=True)
    parser.add_argument("--data-dir", required=True)
    args = parser.parse_args(argv)
    try:
        raw = Path(args.request).read_text()
        try:
            req = json.loads(raw) if raw.strip() else {}
        except ValueError as exc:
            raise PluginError(f"Invalid request JSON: {exc}")
        if req is None or req == []:
            req = {}
        if not isinstance(req, dict):
            raise PluginError("Request must be a JSON object.")
        data_dir = args.data_dir
        Path(data_dir).mkdir(parents=True, exist_ok=True)
        load_config_override(data_dir)
        result = _dispatch(args.command, req, data_dir)
        _atomic_write(Path(args.response), json.dumps(result))
        print(json.dumps({"ok": True}))
        return 0
    except PluginError as exc:
        print(json.dumps({"ok": False, "error": exc.message, "code": exc.code}))
        return 0
    except Exception as exc:  # unexpected: still speak the protocol
        print(json.dumps({"ok": False, "error": f"Unexpected backend error: {type(exc).__name__}: {exc}", "code": "internal"}))
        return 0


if __name__ == "__main__":
    sys.exit(main())
