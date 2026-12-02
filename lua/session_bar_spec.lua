-- session_bar_spec: pure-helper cases for the session_bar plugin.
-- Run with /spec. No window is opened; only the helpers run.

local sb = require("session_bar")
local t = sb._test

local cases = {}

cases.readable_fg_luminance = function(check)
  check.eq(t.readable_fg("#ffffff"), "#101010", "white bg -> dark ink")
  check.eq(t.readable_fg("#000000"), "#f0f0f0", "black bg -> light ink")
  check.eq(t.readable_fg("#7f7f7f"), "#f0f0f0", "luminance 127 stays light ink")
  check.eq(t.readable_fg("#808080"), "#101010", "luminance 128 flips to dark ink")
  check.eq(t.readable_fg("#7fffff"), "#101010", "bright cyan bg -> dark ink")
  check.eq(t.readable_fg("default"), "default")
  check.eq(t.readable_fg("blue"), "default", "a non-hex name defers to the theme")
end

cases.fade_keeps_a_hex_a_hex = function(check)
  local faded = t.fade("#ff0000")
  check.eq(faded.fg:match("^#%x%x%x%x%x%x$") ~= nil, true, "still a hex color")
end

cases.fade_of_a_name_asks_the_terminal_to_dim = function(check)
  -- A palette or ANSI name has no RGB to blend, whatever the theme's
  -- background is, so the fallback is deterministic.
  local faded = t.fade("blue")
  check.eq(faded.fg, "blue", "the name stays as it is")
  check.eq(faded.dim, true, "a name has no RGB to blend")
end

cases.label_width_counts_a_trailing_cell = function(check)
  check.eq(t.label_width("[abc]"), 6, "5 cells plus the separating blank")
end

cases.short_title_truncates_with_ellipsis = function(check)
  check.eq(t.short_title("short", 15), "short")
  check.eq(t.short_title("exactly-15-chars!", 15), "exactly-15-cha…",
    "16 chars cut to 14 cells + ellipsis = 15")
  local long = string.rep("a", 40)
  local cut = t.short_title(long, 15)
  check.eq(#cut, 17, "14 ascii bytes + the 3-byte ellipsis")
  check.eq(cut:sub(15), "…")
end

cases.short_title_wide_runes = function(check)
  -- "█" is one cell, "…"-safe cut; emoji are wide: cut before overrun
  local emoji = "🎉🎉🎉🎉"
  local cut = t.short_title(emoji, 5)
  check.eq(cut, "🎉🎉…", "wide runes cut at the cell budget, not the byte count")
end

cases.mac_short_collapses_parents = function(check)
  check.eq(t.mac_short("/Users/amir/Documents/inference/vllm"), "/U/a/D/i/vllm")
  check.eq(t.mac_short("/Users/amir"), "/U/amir")
  check.eq(t.mac_short("/"), "/")
  check.eq(t.mac_short("/single"), "/single", "one component is untouched")
end

cases.win_title_composition_without_cwd = function(check)
  check.eq(t.win_title("t", nil), "t (maki)")
  check.eq(t.win_title(nil, nil), "maki")
end

cases.win_title_composition_with_cwd = function(check)
  check.eq(t.win_title("t", "~/D/i/vllm"), "t - ~/D/i/vllm (maki)")
  check.eq(t.win_title(nil, "/tmp"), "maki - /tmp")
end

cases.short_cwd_shortens_under_home = function(check)
  local home = (maki.uv and maki.uv.os_homedir and maki.uv.os_homedir()) or "/home/x"
  check.eq(t.short_cwd("/"), "/")
  check.eq(t.short_cwd(""), nil, "empty cwd is no cwd")
  check.eq(t.short_cwd(nil), nil)
  check.eq(t.short_cwd(home), "~", "home itself collapses to ~")
  check.eq(t.short_cwd(home .. "/Documents"), "~/Documents",
    "a single component under home stays whole")
  check.eq(t.short_cwd(home .. "/Documents/inference"), "~/D/inference",
    "parents keep their first letter")
end

cases.canonical_color_names_hex_default = function(check)
  check.eq(t.valid_color("default"), "default")
  check.eq(t.valid_color("red"):match("^#%x%x%x%x%x%x$") ~= nil, true,
    "a swatch name resolves to a hex (the theme may override the default)")
  check.eq(t.valid_color("#ff0000"), "#ff0000", "a hex the picker hands over passes through")
  check.eq(t.valid_color("mauve"), nil, "a non-swatch name is rejected")
  check.eq(t.valid_color(""), nil)
  check.eq(t.valid_color(nil), nil)
end

cases.valid_saved_color_hex_or_default = function(check)
  check.eq(t.valid_saved_color("#ff8800"), true)
  check.eq(t.valid_saved_color("default"), true)
  check.eq(t.valid_saved_color("#ff880"), false, "5 digits")
  check.eq(t.valid_saved_color("red"), false, "names are never stored, hex is")
  check.eq(t.valid_saved_color(42), false)
  check.eq(t.valid_saved_color(nil), false)
end

cases.sanitize_colors_drops_bad_entries = function(check)
  local clean = t.sanitize_colors({
    ["abc"] = "#ff8800",
    ["def"] = "red",
    [""] = "#ffffff",
    ["ghi"] = 7,
    [8] = "#ffffff",
  })
  check.eq(clean["abc"], "#ff8800")
  check.eq(clean["def"], nil, "a non-hex value is dropped")
  check.eq(clean[""], nil, "an empty sid is dropped")
  check.eq(clean["ghi"], nil, "a non-string value is dropped")
  check.eq(clean[8], nil, "a numeric sid is dropped")
  check.eq(t.sanitize_colors("junk")["abc"], nil, "a non-table decodes to nothing")
end

cases.filter_rows_matches_every_word_in_any_order = function(check)
  local rows = { { label = "default (theme)" }, { label = "violet/magenta" }, { label = "green" } }
  check.eq(#t.filter_rows(rows, ""), 3, "an empty query keeps every row")
  check.eq(#t.filter_rows(rows, "magenta violet"), 1, "words match in any order")
  check.eq(t.filter_rows(rows, "violet")[1].label, "violet/magenta")
  check.eq(#t.filter_rows(rows, "mauve"), 0, "a word no row has leaves nothing")
  check.eq(#t.filter_rows(rows, "the"), 1, "a match inside the label counts")
end

local POOL = { "#111111", "#222222", "#333333", "#444444" }

local function taken(values)
  local out = {}
  for _, color in ipairs(values) do
    out[color] = true
  end
  return out
end

cases.hash_index_is_stable_and_spreads = function(check)
  check.eq(t.fnv1a32("w8:pA:sid"), t.fnv1a32("w8:pA:sid"), "the same seed hashes the same")
  local buckets = {}
  for i = 1, 100 do
    buckets[t.fnv1a32("w8:pA:sid" .. i) % #POOL + 1] = true
  end
  local distinct = 0
  for _ in pairs(buckets) do
    distinct = distinct + 1
  end
  check.is(distinct > 1, true, "100 seeds land in more than one pool slot")
end

cases.taken_colors_ignore_dead_panes = function(check)
  local registry = {
    live = { server = "s", tab = "w8:t1", session = "a", color = "#111111" },
    dead = { server = "s", tab = "w8:t2", session = "b", color = "#222222" },
  }
  local live = { live = true }
  local colors = t.taken_from(registry, "s", live, nil, "w8:pA")
  check.eq(colors["#111111"], true, "a live pane's color is taken")
  check.eq(colors["#222222"], nil, "a dead pane's color is free")
end

cases.every_color_taken_falls_back_to_the_tab_free_choice = function(check)
  local all = taken(POOL)
  local tab_taken = taken({ POOL[1], POOL[2], POOL[3] })
  check.eq(t.pick_auto_color(POOL, "seed", all, tab_taken), POOL[4],
    "with every color taken, pick one no pane in the tab holds")
end

cases.a_full_tab_may_repeat_a_color = function(check)
  local all = taken(POOL)
  local choice = t.pick_auto_color(POOL, "seed", all, all)
  check.eq(choice, POOL[t.fnv1a32("seed") % #POOL + 1],
    "a tab with more panes than colors reuses the hash pick")
end

cases.a_new_session_in_the_same_pane_can_change_color = function(check)
  local first = t.pick_auto_color(POOL, "w8:pA:sid1", {}, {})
  local other
  for i = 2, 100 do
    local choice = t.pick_auto_color(POOL, "w8:pA:sid" .. i, {}, {})
    if choice ~= first then
      other = choice
      break
    end
  end
  check.is(other ~= nil, true, "a new session id can hash to a different color")
end

cases.a_saved_entry_blocks_assignment = function(check)
  local saved = { manual = "#111111", reset = "default" }
  local function pick(sid)
    return t.auto_pick({ sid = sid, saved = saved, pool = POOL, seed = sid, taken = {}, tab_taken = {} })
  end
  check.eq(pick("manual"), nil, "a manual color wins")
  check.eq(pick("reset"), nil, "\"default\" is still a saved entry")
  check.is(pick("fresh") ~= nil, true, "a session with no entry is assigned")
end

cases.prune_drops_panes_missing_from_the_live_list = function(check)
  local registry = {
    live = { server = "s" },
    dead = { server = "s" },
    elsewhere = { server = "other" },
  }
  local removed = t.prune_into(registry, "s", { live = true })
  check.is(registry.live ~= nil, true, "a live pane stays")
  check.eq(registry.dead, nil, "a pane herdr no longer reports is pruned")
  check.is(registry.elsewhere ~= nil, true, "another server's entry is left alone")
  check.eq(#removed, 1)
end

cases.a_failed_herdr_list_falls_back_to_the_hash_pick = function(check)
  local registry = { p1 = { server = "s", tab = "t", session = "a", color = "#111111" } }
  local colors = t.taken_from(registry, "s", nil, nil, "p2")
  check.eq(next(colors), nil, "no live list means no taken filter")
  check.eq(t.pick_auto_color(POOL, "seed", colors, {}), POOL[t.fnv1a32("seed") % #POOL + 1])
end

cases.color_row_paints_the_selected_row_in_its_own_color = function(check)
  local row = { label = "red", value = "#ff0000", hex = "#ff0000" }
  local width = 30
  local selected = t.color_row(row, true, width, "#202020")
  check.eq(selected[1][2].fg, "#ff0000", "the label wears the swatch color")
  check.eq(selected[1][2].bg, "#202020", "over the selection background")
  local unselected = t.color_row(row, false, width, "#202020")
  check.eq(unselected[1][2], "item", "an unselected label stays an ordinary row")

  local w = 0
  for _, span in ipairs(selected) do
    w = w + maki.ui.display_width(span[1])
  end
  check.eq(w, width, "the row fills the window width")

  local plain = t.color_row({ label = "default (theme)" }, true, width, "#202020")
  check.eq(plain[1][2], "selected", "a row with no color keeps the selection style")
end

return { cases = cases, name = "session_bar" }
