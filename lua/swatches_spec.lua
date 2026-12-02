-- swatches_spec: cases for the shared swatch module.
-- Run with /spec.

local swatches = require("swatches")
local t = swatches._test

local cases = {}

local function names_to_hex(list)
  local out = {}
  for _, entry in ipairs(list) do
    out[entry.name] = entry.hex
  end
  return out
end

cases.pool_is_theme_first_then_swatches_without_duplicates = function(check)
  local pool = t.build_pool({ zed = "#996633", alpha = "#336699" }, "#000000")
  check.eq(pool[1], "#336699", "theme colors come first, sorted by name")
  check.eq(pool[2], "#996633")
  local seen = {}
  for _, hex in ipairs(pool) do
    check.eq(seen[hex], nil, "no duplicate hex in the pool: " .. hex)
    seen[hex] = true
  end
end

cases.a_near_background_color_is_dropped = function(check)
  local colors = names_to_hex(t.palette_colors({
    background = "#101010",
    dim = "#111111",
    bright = "#808080",
  }, "#101010"))
  check.eq(colors.dim, nil, "a color too close to the background is dropped")
  check.eq(colors.background, nil, "a hidden UI role is never a swatch")
  check.eq(colors.bright, "#808080", "a readable color stays")
end

cases.synthesized_swatches_stay_inside_the_lightness_band = function(check)
  local pal = { red = "#cc3333", green = "#33cc33", blue = "#3333cc" }
  local lo, hi = t.lightness_band("#101010")
  for _, sw in ipairs(t.synthesized_swatches(pal, "#101010")) do
    check.is(sw.hex:match("^#%x%x%x%x%x%x$") ~= nil, true, sw.name .. " answers #rrggbb")
    local r, g, b = t.hex_rgb(sw.hex)
    local _, _, l = t.rgb_to_hsl(r, g, b)
    check.is(l >= lo - 0.01 and l <= hi + 0.01, true, sw.name .. " stays in the band")
  end
end

cases.an_empty_palette_falls_back_to_the_built_in_hexes = function(check)
  local synth = t.synthesized_swatches({}, "#101010")
  check.is(#synth > 0, true, "the canonical swatches still exist")
  for _, sw in ipairs(synth) do
    check.is(sw.hex:match("^#%x%x%x%x%x%x$") ~= nil, true, sw.name .. " answers #rrggbb")
  end
  check.is(#t.build_pool({}, "#101010") > 0, true, "the pool is never empty")
end

cases.palette_references_resolve_recursively = function(check)
  local by_name = names_to_hex(t.visible_palette({
    a = "b",
    b = "c",
    c = "#123456",
    loop1 = "loop2",
    loop2 = "loop1",
    bad = "nope",
    background = "#ffffff",
  }))
  check.eq(by_name.a, "#123456", "a chain of names resolves")
  check.eq(by_name.b, "#123456")
  check.eq(by_name.c, "#123456")
  check.eq(by_name.loop1, nil, "a cycle is skipped")
  check.eq(by_name.bad, nil, "an unresolvable name is skipped")
  check.eq(by_name.background, nil, "a hidden UI role is skipped")
end

cases.resolve_known_names = function(check)
  for _, name in ipairs({ "red", "cyan", "blue", "green", "slate" }) do
    local hex = swatches.resolve(name)
    check.is(hex ~= nil, true, name .. " resolves")
    check.is(hex:match("^#%x%x%x%x%x%x$") ~= nil, true, name .. " answers #rrggbb")
  end
end

cases.resolve_merged_label_alias = function(check)
  -- gruvbox maps purple and pink to the same hex, so on that theme the
  -- merged row is "pink/purple": both names must resolve.
  local p = swatches.resolve("purple")
  local k = swatches.resolve("pink")
  check.is(p ~= nil, true, "purple resolves")
  check.is(k ~= nil, true, "pink resolves")
end

cases.resolve_rejects_garbage = function(check)
  check.eq(swatches.resolve(""), nil)
  check.eq(swatches.resolve("mauve"), nil)
  check.eq(swatches.resolve(nil), nil)
  check.eq(swatches.resolve(7), nil)
end

cases.hex_is_never_an_input = function(check)
  check.eq(swatches.resolve("#ff0000"), nil, "hex input is not a swatch name")
end

cases.swatch_list_shape = function(check)
  local list = swatches.swatch_list()
  check.is(#list > 0, true, "the list is not empty")
  local seen = {}
  for _, sw in ipairs(list) do
    check.is(type(sw.label) == "string", true, "row has a label")
    check.is(sw.hex:match("^#%x%x%x%x%x%x$") ~= nil, true, "row has #rrggbb: " .. tostring(sw.label))
    check.eq(seen[sw.hex], nil, "no duplicate hex rows: " .. sw.hex)
    seen[sw.hex] = true
  end
end

cases.every_list_name_resolves = function(check)
  for _, sw in ipairs(swatches.swatch_list()) do
    for part in sw.label:gmatch("[^/]+") do
      check.eq(swatches.resolve(part), sw.hex, "label part resolves: " .. part)
    end
  end
end

return { cases = cases, name = "swatches" }
