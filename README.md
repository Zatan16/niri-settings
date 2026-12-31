# Niri Settings for Noctalia

A Noctalia panel plugin for editing the [Niri](https://github.com/YaLTeR/niri)
compositor configuration from the shell: layout, appearance, input, outputs,
keybinds, window and layer rules, animations, desktop options, environment,
startup commands and raw KDL files. Edits go through a validated draft with
undo, diff review, backups and safe atomic writes.

## Install

```sh
noctalia msg plugins source add niri-settings git https://github.com/Zatan16/niri-settings
noctalia msg plugins update niri-settings
noctalia msg plugins enable zayaan/niri-settings
```

For a local checkout, add it as a path source instead:

```sh
noctalia msg plugins source add niri-settings path /path/to/niri-settings
```

Then open the panel from the bar widget, a Noctalia keybind, or:

```sh
noctalia msg panel-open zayaan/niri-settings:main
```

## Repository layout

```
.
├── catalog.toml            # Noctalia source catalog
└── niri-settings/          # plugin directory (matches the id suffix)
    ├── plugin.toml
    ├── panel.luau
    ├── bar.luau
    ├── niri_settings.py
    ├── niri_core/kdl.py
    ├── lib/
    ├── translations/en.json
    └── README.md           # full documentation
```

See [niri-settings/README.md](niri-settings/README.md) for features, safety
model, data files and development notes.

## Requirements

- Noctalia with plugin API 43 (built against Noctalia v5.8.0)
- `python3` (standard library only)
- `niri` on `PATH` for validation and live output information

## License

MIT — see [LICENSE](LICENSE).
