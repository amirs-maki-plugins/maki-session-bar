# maki-session-bar

A session title bar for [maki](https://github.com/tontinton/maki): a
`[session-name]` block on the lower line of the input box border, plus a
per-session color that paints the name block and the border together.

```
────────────────[ my refactoring ]
```

The block is the whole window. The rule it sits on is the host's, so it
keeps the theme's own color and the mode tint, and the bar's window is
only as wide as the label.

## What it does

- Shows the focused session's title, truncated to 30 display cells.
- `/color [color]` sets the color of the name block and the input box border
  together. No argument opens a picker built from the theme's own palette.
  `default` or `reset` restores the theme's colors.
- Optional automatic colors. A new session takes a color from the pool. A
  color you set yourself is never replaced. A resumed session keeps its
  color.
- While the agent works, the rule fades toward the theme's background and
  comes back when the turn ends. The name block keeps its color.
- The color is remembered per session id in
  `~/.local/state/maki/session_colors.json`.
- The terminal window title follows the session name and cwd.

## Automatic colors

Set `auto_color` in your global `init.lua`:

```lua
maki.setup({
  plugins = {
    ["maki-session-bar"] = { auto_color = "herdr" },
  },
})
```

| Value | Effect |
|-------|--------|
| `"off"` | Default. Only `/color` picks a color. |
| `"herdr"` | Use an automatic color only inside a Herdr pane. |
| `"always"` | Use an automatic color in every session. |

Inside Herdr, the plugin keeps a live-pane registry in
`~/.local/state/maki/session_bar_panes.json`. A new session skips every
color a live pane holds. If the whole pool is taken, it reuses a color that
no live pane in its own tab holds. A dead pane never blocks a color.

The registry is pruned on each write. Entries from another Herdr server are
ignored, because each entry records a hash of `HERDR_SOCKET_PATH`. When
`herdr pane list` fails or times out, the plugin picks by hash alone and
logs a warning.

## Swatches

The picker and the automatic pool use one list:

1. The running theme's palette colors, with palette references resolved and
   UI roles such as `background` removed.
2. Colors too close to the theme background, which would disappear into the
   chrome.
3. The named swatches. A hue the theme does not define is synthesized with
   the theme's median saturation and lightness, inside a band that reads
   above the background.

When the theme has no palette, the plugin uses its built-in hex colors.

## Install

Declare it in your global `init.lua` (`~/.config/maki/init.lua`), then
restart maki and accept the install prompt:

```lua
maki.pack.add({
  { src = "https://github.com/amirs-maki-plugins/maki-session-bar" },
})
```

## Requirements

- maki 0.7.0 or newer (`SessionCwdChanged`, session-scoped windows).
- The border repaint needs `maki.ui.set_theme_style`. Without it the plugin
  does not register `/color` at all, and the bar still shows the title with
  the theme's own border.
- The picker reads the running palette through `maki.ui.get_theme_palette`,
  and the fade needs `maki.ui.theme_color("background")`. Without them the
  picker falls back to the built-in swatches, and the fade falls back to the
  terminal's dim attribute.
- Automatic colors need the `env` and `run` permissions. `env` reads the
  `HERDR_*` variables. `run` calls `herdr pane list` from `HERDR_BIN_PATH`.
  The package manifest asks for both.

## Limits

- The color belongs to a session, not to a pane. Two sessions in one pane
  can show two colors, one after the other.
- The taken-color filter needs a working `herdr` binary. Without it, only
  the hash pick applies.
- Two panes that assign a color at the same moment can pick the same color.
  The plugin re-reads the registry and re-rolls once. This is best effort.
- With more live panes than pool colors, colors repeat. A tab stays distinct
  until it holds more panes than the pool has colors.
- The swatch module is shared with `maki-progress-bar`, so its color list
  changes too.

## Specs

The pure helpers are covered by `/spec`:

```
maki /spec session_bar_spec
maki /spec swatches_spec
```
