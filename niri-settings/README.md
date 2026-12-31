# Niri Settings

A [Noctalia](https://noctalia.dev) panel plugin for editing the
[Niri](https://github.com/YaLTeR/niri) compositor configuration without leaving
the shell. It is a smaller, draft-based port of
[NiriMod](https://github.com/srinivasr/nirimod), inspired by Umbriel Settings:
Python handles KDL parsing, validation and safe writes, while Luau draws the
panel.

Changes are never written straight from a control. Every edit goes into a
draft, can be undone or discarded, is shown as a unified diff, and is validated
with `niri validate` before the original files are backed up and atomically
replaced.

## Requirements

- Noctalia with plugin API 43 (built against Noctalia v5.8.0).
- `python3` (standard library only; the backend has no pip dependencies).
- `niri` on `PATH` for validation and live output information.
- Niri's config at `$NIRI_CONFIG` or `$XDG_CONFIG_HOME/niri/config.kdl`
  (default `~/.config/niri/config.kdl`). Untouched source files, including files
  imported with `include`, are read so validation sees the complete config.

## Install

This repository is a Noctalia plugin source. Its root `catalog.toml` indexes
the single plugin in `niri-settings/`.

1. Add the repository as a source and refresh it:

   ```sh
   noctalia msg plugins source add niri-settings git https://github.com/Zatan16/niri-settings
   noctalia msg plugins update niri-settings
   ```

   For a local checkout, add its path instead:

   ```sh
   noctalia msg plugins source add niri-settings path "$HOME/Zayaan/github repos/niri-settings"
   ```

2. Enable the plugin:

   ```sh
   noctalia msg plugins enable zayaan/niri-settings
   ```

3. Open the panel with the bar widget, a Noctalia keybind, or:

   ```sh
   noctalia msg panel-open zayaan/niri-settings:main
   ```

## What it edits

The side navigation has these pages:

- **Layout** — gaps, center focused column, default column width and display,
  struts, tab indicator and quick column-width presets.
- **Appearance** — focus ring, border, shadow, blur, corner radius and
  clipboard/overview visuals.
- **Input** — keyboard xkb settings, repeat, touchpad, mouse and trackpoint.
- **Outputs** — live outputs from `niri msg --json outputs` with per-output
  mode, scale, position, transform, VRR, focus and on-demand VRR. Works offline
  from the config; live data is shown when niri IPC is available.
- **Keybinds** — add, edit, reorder and remove binds, with duplicate-combo
  conflict detection and per-bind `repeat`/`cooldown`/`allow-when-locked`.
- **Window Rules / Layer Rules** — form-based editors for `window-rule` and
  `layer-rule` blocks (app-id/title/namespace regexes, layer, exclude
  conditions, toggles and common actions), with a raw KDL mode for anything
  not covered. Unknown directives already in a rule are kept untouched, and
  edits are validated with `niri validate` before save.
- **Animations** — NiriMod-style page with Custom and Presets tabs. Custom has
  global enable/slowdown controls, an interactive cubic-bezier editor with
  visual preview and quick curve presets, and grouped per-animation rows for
  enabling, duration, easing curve or spring settings. Presets lists locally
  downloaded presets plus the Nirimation and Niri Animation Collection GitHub
  collections with download, apply, and restore-previous support. Applying a
  preset only edits the draft and keeps shaders intact.
- **Desktop** — cursor, overview, clipboard, gesture and screenshot options.
- **Environment & Startup** — `environment { ... }` variables and
  `spawn-at-startup` entries.
- **Review & Save** — unified diff of the draft against the originals, a
  Validate button, errors, and Save.
- **Raw Config** — plain KDL editor for the primary config and every included
  file, with a file dropdown, exact-text preservation (comments and spacing
  are kept), Apply to draft, Validate and External editor (opens the file on
  disk with `xdg-open`, or a command saved in `editor-command` inside the
  plugin data directory). Unsaved text stays local until
  applied; validation uses the normal `niri validate` draft pipeline.
- **Backups** — create, inspect and restore snapshots kept in the plugin data
  directory.
- **About** — plugin, config path, source files, Niri version and session
  information.

The home screen offers search across all fields and cards for each page. Its
**Config file** section has an editable config path with Open and Reload from
disk buttons (the choice is remembered in `config-path` inside the plugin data
directory), plus Edit file, Backups and About shortcuts. The bar widget shows
whether there are unsaved changes and opens the panel on click; its display
(`icon`, `icon_text`, `text`) and icon are configurable in the panel/widget
settings.

### Shortcuts

- `Ctrl+F` focuses search (or the current page filter).
- `Ctrl+S` saves the draft (after validation).
- `Alt+Left` returns to the previous page.
- `Ctrl+Z` / `Ctrl+Y` undo and redo draft edits.

## Safety model

- **Draft**: edits are stored in the plugin data directory (`draft.json`),
  keyed by the original files' hashes. If a config file changes on disk while
  a draft exists, the stale draft is discarded rather than overwriting the new
  content.
- **Undo**: up to 50 steps are kept in `undo.json` for the current draft.
- **Validation**: Save writes temporary files with the same include layout,
  runs `niri validate`, and refuses to save if validation fails.
- **Backup and write**: before writing, the original files are copied to
  `backups/` with a timestamp; changed files are then replaced atomically
  (temp file in the same directory + rename). Unchanged files are not touched.
- **Restore**: restoring a backup validates it first, makes a pre-restore
  backup, and restores the files atomically.
- **Theme-managed include**: when adding new nodes the plugin prefers nodes
  in the primary config file, and untouched lines keep their existing
  formatting. Files imported with `include` (such as `noctalia.kdl`) remain
  readable and editable; the About page notes that Noctalia's theming may
  regenerate colors written to `noctalia.kdl`.

The data directory is Noctalia's plugin data directory for this plugin,
usually `~/.local/state/noctalia/plugins/data/zayaan/niri-settings/`
(`draft.json`, `undo.json`, `config-path`, optional `editor-command`,
`animations-state.json`,
`preset-cache.json`, `presets/`, `backups/`). Animation preset listing and
downloads contact GitHub only when the Presets tab is opened or a preset is
applied/downloaded; downloaded presets are stored locally in `presets/`.

Niri watches its config file and reloads on changes; the plugin does not run
`niri msg action` or restart niri. Output changes that Niri only applies from a
new config, and rules that need a compositor reload, follow Niri's normal
behavior after save.

## Layout

```
niri-settings/
  plugin.toml            manifest: widget settings + panel entry
  panel.luau             Noctalia panel entry
  bar.luau               bar widget entry
  translations/en.json   manifest label/description translations
  lib/
    helper.luau          async JSON request/response bridge to the backend
    kit.luau             UI primitives and theme helpers
    fields.luau          generic field renderer
    shell.luau           UI state, pages, editors and event handlers
  niri_settings.py       stdlib Python backend: schema, draft, validation, save
  niri_core/kdl.py       KDL parser/writer vendored from NiriMod (MIT)
  LICENSE                MIT license and third-party notices
```

The browser-style UI talks to `niri_settings.py` by writing a JSON request to
`<data-dir>/run/` and running `python3 niri_settings.py <command> --request ...
--response ... --data-dir ...`. The backend prints a small status envelope and
writes the response JSON; no arguments are passed on the command line, so
large drafts and diffs are not limited by argv size.

## Notes and limitations

- Outputs show live state only when a Niri session is running and
  `NIRI_SOCKET` is present; otherwise configuration already in the file is
  still editable.
- Window and layer rules use forms for common conditions and actions; use the
  Raw KDL switch for directives not covered by the form. Mistakes are reported
  by `niri validate` and nothing is saved until they are fixed.
- Dragging is not supported for reordering: keybinds and rules use Move up and
  Move down buttons.
- The schema covers common Niri options; options not exposed in the forms are
  preserved in the file as long as they are untouched.
- `niri_core/kdl.py` is a focused subset parser. It preserves unknown blocks
  and formatting by performing targeted edits and keeping sources byte-for-byte
  when unchanged.
- Requires `python3` and `niri` at runtime; the plugin declares both as
  dependencies so Noctalia can show a missing-dependency notice.

## Credits and license

- Niri Settings: MIT, Copyright (c) 2026 zayaan.
- KDL parser/writer in `niri_core/kdl.py`: vendored from
  [NiriMod](https://github.com/srinivasr/nirimod), MIT,
  Copyright (c) 2026 srinivasr.
- Inspired by NiriMod and Umbriel Settings.

See [LICENSE](LICENSE) for the full license texts.
