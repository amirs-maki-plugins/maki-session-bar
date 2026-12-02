-- swatches: the shared color list plugins offer for user-facing color
-- picks — the /color picker in session_bar and the progress_bar tool's
-- `color` option. One list, so both always offer the same colors.
--
-- Theme palette colors come first, then a canonical set of named hues whose
-- saturation and lightness follow the running theme, so they read on it
-- instead of clashing. Entries that share one hex merge into one row labeled
-- with every name. resolve() maps any name — merged labels included — to its
-- hex, so a caller paints with the hex directly and never depends on the
-- theme resolving the name.
--
-- color_pool() is the flat list auto color assignment draws from: the theme
-- palette colors, minus ones too close to the background, then every swatch.

local SWATCHES = {
  { name = "blue",    hue = 215 },
  { name = "cyan",    hue = 190 },
  { name = "teal",    hue = 172 },
  { name = "green",   hue = 130 },
  { name = "yellow",  hue = 48 },
  { name = "orange",  hue = 25 },
  { name = "red",     hue = 2 },
  { name = "pink",    hue = 330 },
  { name = "purple",  hue = 280 },
  { name = "violet",  hue = 262 },
  { name = "magenta", hue = 305 },
  { name = "sky",     hue = 200 },
  { name = "slate",   hue = 220 },
}

-- Used when the theme has no palette to derive saturation and lightness from.
local FALLBACK_SWATCHES = {
  blue = "#1e6bb8",
  cyan = "#0e7490",
  teal = "#0f766e",
  green = "#15803d",
  yellow = "#a16207",
  orange = "#c2410c",
  red = "#b91c1c",
  pink = "#ec4899",
  purple = "#7c3aed",
  violet = "#8b5cf6",
  magenta = "#a21caf",
  sky = "#0ea5e9",
  slate = "#334155",
}

-- Palette entries that are UI roles, not colors a user picks: maki paints
-- backgrounds and selection bars from them, and they would only clutter a
-- picker.
local HIDDEN_PALETTE_NAMES = {
  background = true,
  background_2 = true,
  foreground = true,
  current_line = true,
  selection = true,
  highlight_high = true,
  highlight_med = true,
  highlight_low = true,
  comment = true,
  comment_lighter = true,
  mode_build = true,
  mode_plan = true,
  mode_bash = true,
}

local HEX_PATTERN = "^#%x%x%x%x%x%x$"
-- A pool color this close to the background would disappear into the chrome.
local MIN_CONTRAST = 1.6
-- Synthesized swatches stay in a band that reads above the background.
local DARK_LIGHTNESS_BAND = { 0.45, 0.72 }
local LIGHT_LIGHTNESS_BAND = { 0.20, 0.45 }

local function hidden_name(name)
  return HIDDEN_PALETTE_NAMES[name] or name:match("^comment")
end

local function hex_rgb(hex)
  if type(hex) ~= "string" then
    return nil
  end
  local r, g, b = hex:match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then
    return nil
  end
  return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
end

local function channel_luminance(c)
  c = c / 255
  if c <= 0.03928 then
    return c / 12.92
  end
  return ((c + 0.055) / 1.055) ^ 2.4
end

local function relative_luminance(hex)
  local r, g, b = hex_rgb(hex)
  if not r then
    return nil
  end
  return 0.2126 * channel_luminance(r) + 0.7152 * channel_luminance(g) + 0.0722 * channel_luminance(b)
end

local function contrast(a, b)
  local la, lb = relative_luminance(a), relative_luminance(b)
  if not la or not lb then
    return nil
  end
  if la < lb then
    la, lb = lb, la
  end
  return (la + 0.05) / (lb + 0.05)
end

local function rgb_to_hsl(r, g, b)
  r, g, b = r / 255, g / 255, b / 255
  local max, min = math.max(r, g, b), math.min(r, g, b)
  local l = (max + min) / 2
  if max == min then
    return 0, 0, l
  end
  local d = max - min
  local s = l > 0.5 and d / (2 - max - min) or d / (max + min)
  local h
  if max == r then
    h = (g - b) / d + (g < b and 6 or 0)
  elseif max == g then
    h = (b - r) / d + 2
  else
    h = (r - g) / d + 4
  end
  return h * 60, s, l
end

local function hue_to_rgb(p, q, t)
  if t < 0 then
    t = t + 1
  elseif t > 1 then
    t = t - 1
  end
  if t < 1 / 6 then
    return p + (q - p) * 6 * t
  end
  if t < 1 / 2 then
    return q
  end
  if t < 2 / 3 then
    return p + (q - p) * (2 / 3 - t) * 6
  end
  return p
end

local function hsl_to_hex(h, s, l)
  local r, g, b
  if s == 0 then
    r, g, b = l, l, l
  else
    local q = l < 0.5 and l * (1 + s) or l + s - l * s
    local p = 2 * l - q
    h = (h % 360) / 360
    r = hue_to_rgb(p, q, h + 1 / 3)
    g = hue_to_rgb(p, q, h)
    b = hue_to_rgb(p, q, h - 1 / 3)
  end
  return string.format("#%02x%02x%02x", math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
end

local function lightness_band(background)
  local lum = relative_luminance(background)
  if lum and lum > 0.5 then
    return LIGHT_LIGHTNESS_BAND[1], LIGHT_LIGHTNESS_BAND[2]
  end
  return DARK_LIGHTNESS_BAND[1], DARK_LIGHTNESS_BAND[2]
end

local function resolve_hex(pal, value)
  local seen = {}
  while type(value) == "string" and not value:match(HEX_PATTERN) do
    if seen[value] then
      return nil
    end
    seen[value] = true
    value = pal[value]
  end
  return value
end

-- Palette colors in display order, references resolved. An entry that never
-- reaches a hex color is skipped, and a cycle ends the chain.
local function visible_palette(pal)
  local names = {}
  for name in pairs(pal) do
    if type(name) == "string" and not hidden_name(name) then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  local out = {}
  for _, name in ipairs(names) do
    local hex = resolve_hex(pal, pal[name])
    if hex and hex:match(HEX_PATTERN) then
      out[#out + 1] = { name = name, hex = hex }
    end
  end
  return out
end

local function palette_colors(pal, background)
  local out = {}
  for _, entry in ipairs(visible_palette(pal)) do
    local ratio = background and contrast(entry.hex, background)
    if not ratio or ratio >= MIN_CONTRAST then
      out[#out + 1] = entry
    end
  end
  return out
end

local function median(values)
  if #values == 0 then
    return nil
  end
  table.sort(values)
  local mid = math.floor((#values + 1) / 2)
  if #values % 2 == 1 then
    return values[mid]
  end
  return (values[mid] + values[mid + 1]) / 2
end

local function synthesized_swatches(pal, background)
  local visible = visible_palette(pal)
  if #visible == 0 then
    local out = {}
    for _, sw in ipairs(SWATCHES) do
      out[#out + 1] = { name = sw.name, hex = FALLBACK_SWATCHES[sw.name] }
    end
    return out
  end
  local sats, lights = {}, {}
  for _, entry in ipairs(visible) do
    local r, g, b = hex_rgb(entry.hex)
    local _, s, l = rgb_to_hsl(r, g, b)
    sats[#sats + 1] = s
    lights[#lights + 1] = l
  end
  local sat = median(sats)
  local light = median(lights)
  local lo, hi = lightness_band(background)
  light = math.min(math.max(light, lo), hi)
  local out = {}
  for _, sw in ipairs(SWATCHES) do
    out[#out + 1] = { name = sw.name, hex = hsl_to_hex(sw.hue, sat, light) }
  end
  return out
end

-- The merged list, theme colors first (alphabetical), then the canonical
-- SWATCHES for names the theme does not name. Entries that share one hex
-- merge into a single row labeled with every name, so the same color never
-- shows twice.
local function swatch_list()
  local pal = maki.ui.get_theme_palette and maki.ui.get_theme_palette() or {}
  local background = maki.ui.theme_color and maki.ui.theme_color("background")
  local raw = {}
  local themed = {}
  for _, entry in ipairs(visible_palette(pal)) do
    themed[entry.name] = true
    raw[#raw + 1] = { name = entry.name, hex = entry.hex, theme = true }
  end
  for _, sw in ipairs(synthesized_swatches(pal, background)) do
    if not themed[sw.name] then
      raw[#raw + 1] = { name = sw.name, hex = sw.hex }
    end
  end

  local list, by_hex = {}, {}
  for _, sw in ipairs(raw) do
    local entry = by_hex[sw.hex]
    if entry then
      entry.label = entry.label .. "/" .. sw.name
    else
      entry = { label = sw.name, hex = sw.hex, theme = sw.theme or false }
      by_hex[sw.hex] = entry
      list[#list + 1] = entry
    end
  end
  return list
end

local function build_pool(pal, background)
  local list, seen = {}, {}
  local function add(hex)
    if hex and hex:match(HEX_PATTERN) and not seen[hex] then
      seen[hex] = true
      list[#list + 1] = hex
    end
  end
  for _, entry in ipairs(palette_colors(pal, background)) do
    add(entry.hex)
  end
  for _, sw in ipairs(synthesized_swatches(pal, background)) do
    add(sw.hex)
  end
  return list
end

local pool
local function color_pool()
  if not pool then
    local pal = maki.ui.get_theme_palette and maki.ui.get_theme_palette() or {}
    local background = maki.ui.theme_color and maki.ui.theme_color("background")
    pool = build_pool(pal, background)
  end
  return pool
end

-- Name to hex: any name a swatch_list row carries, merged labels included
-- ("magenta" matches "violet/magenta"). Nil for a name the list does not
-- offer. Hex is never an input — callers paint with the hex this returns.
local function resolve(name)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  for _, sw in ipairs(swatch_list()) do
    for part in sw.label:gmatch("[^/]+") do
      if part == name then
        return sw.hex
      end
    end
  end
  return nil
end

return {
  swatch_list = swatch_list,
  resolve = resolve,
  color_pool = color_pool,
  _test = {
    hex_rgb = hex_rgb,
    rgb_to_hsl = rgb_to_hsl,
    hsl_to_hex = hsl_to_hex,
    relative_luminance = relative_luminance,
    contrast = contrast,
    lightness_band = lightness_band,
    visible_palette = visible_palette,
    palette_colors = palette_colors,
    synthesized_swatches = synthesized_swatches,
    build_pool = build_pool,
    MIN_CONTRAST = MIN_CONTRAST,
  },
}
