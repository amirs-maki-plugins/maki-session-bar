-- session_bar: shows [session-name] on the lower line of the prompt box.
--
-- Commands:
--   /color [color]    set the color of the name block and the
--                              input box border together; no argument opens
--                              a picker (swatch names only). "default" or
--                              "reset" restores the theme's own colors.
--
-- The bar draws its name block only: the host draws the border line the
-- block sits on, so the line keeps the theme's own color and mode tint.
--
-- The name is truncated to 30 display cells. The color is per-session:
-- /color applies it live through maki.ui.set_theme_style and records it
-- in ~/.local/state/maki/session_colors.json, so a session restored
-- after a restart comes back with the color it left with.
--
-- Data flow: the title and the cwd arrive as autocmd payloads and land in a
-- per-session cache; a render is pure cache work and never reads the
-- session. maki.session.read() runs once per session, on first sight of it
-- (startup, focus switch), because a title set before this run never
-- arrives as an event. The bar shows every real title, auto-generated ones
-- included.

local ListNav = require("maki.list_nav")
local TextInput = require("maki.text_input")
local swatches = require("swatches")

local PLUGIN = "session_bar"
local MAX_CELLS = 30
-- A host without set_theme_style cannot repaint the border, so the bar
-- offers no /color command there instead of one that does nothing.
local CAN_PAINT = maki.ui.set_theme_style ~= nil
-- A host-side close re-opens the window, but not forever: at most
-- REOPEN_BUDGET re-opens per REOPEN_WINDOW_S, so a host that keeps
-- closing the window cannot spin the plugin.
local REOPEN_BUDGET = 3
local REOPEN_WINDOW_S = 30
local REOPEN_DELAY_MS = 100

local PICKER_TITLE = "Session name + border color"
local PICKER_FOOTER = { { "<CR>", "select" }, { "<Esc>", "cancel" } }
local PICKER_QUERY_PREFIX = "\xe2\x9d\xaf "
local PICKER_INDENT = "  "
local PICKER_RIGHT_PAD = 2
local PICKER_MIN_GAP = 2
-- The border's two rows; the query line and its spacer are counted apart.
local PICKER_CHROME = 2
local NO_MATCHES = "  (no matches)"

local AUTO_COLOR_OFF = "off"
local AUTO_COLOR_HERDR = "herdr"
local AUTO_COLOR_ALWAYS = "always"

local config = maki.api.register_options({
  auto_color = {
    default = AUTO_COLOR_OFF,
    desc = 'Color each session automatically: "off", "herdr" (only inside Herdr), or "always".',
  },
})

local AUTO_COLOR = config.auto_color
if AUTO_COLOR ~= AUTO_COLOR_OFF and AUTO_COLOR ~= AUTO_COLOR_HERDR and AUTO_COLOR ~= AUTO_COLOR_ALWAYS then
  maki.log.error(PLUGIN .. ": unknown auto_color " .. tostring(AUTO_COLOR) .. ", using off")
  AUTO_COLOR = AUTO_COLOR_OFF
end

local uv = maki.uv
local herdr_pane = uv.os_getenv("HERDR_PANE_ID")
local herdr_socket = uv.os_getenv("HERDR_SOCKET_PATH") or ""
local herdr_tab = uv.os_getenv("HERDR_TAB_ID") or ""
local herdr_bin = uv.os_getenv("HERDR_BIN_PATH")
local in_herdr = uv.os_getenv("HERDR_ENV") == "1" and herdr_pane ~= nil and herdr_pane ~= ""
local auto_enabled = AUTO_COLOR == AUTO_COLOR_ALWAYS or (AUTO_COLOR == AUTO_COLOR_HERDR and in_herdr)
local auto_pane = in_herdr and herdr_pane or nil

local opts = {
  name_color = nil, -- nil = the theme's own border color
}

-- Whether this session's agent is working, seeded from the session read and
-- kept current by SessionStatusChanged. Only "working" fades the rule.
local working = {}
-- Whether this session waits on a prompt or form, kept by SessionStatusChanged.
local needs_input = {}
-- How far the rule fades toward the background while the agent works.
local DIM_FACTOR = 0.47
-- The color is remembered per session id in session_colors.json: /color
-- writes it, and the focus handler re-applies it when the session comes
-- back (a restart, a tab switch). A session without a saved entry runs
-- on the theme's own colors.

-- ---------------------------------------------------------------- color ----

local function name_bg()
  if opts.name_color then
    -- a palette name ("blue"), hex, or "default"; spans and
    -- set_theme_style both resolve names against the running theme
    return opts.name_color
  end
  -- no saved color: the color the theme gives the input box at rest, so
  -- the name block always matches the rule the input box paints
  local style = maki.ui.theme_style and maki.ui.theme_style("mode_build")
  local c = style and style.fg
  if c and c ~= "default" then
    return c
  end
  return "#808080"
end

local function readable_fg(bg)
  if bg == "default" then
    return "default"
  end
  local r, g, b = bg:match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then
    return "default" -- a palette name or ANSI index: the theme picks its own ink
  end
  local lum = 0.2126 * tonumber(r, 16) + 0.7152 * tonumber(g, 16) + 0.0722 * tonumber(b, 16)
  return lum > 127 and "#101010" or "#f0f0f0"
end

-- --------------------------------------------------------------- title -----

local function short_title(title, max)
  if maki.ui.display_width(title) <= max then
    return title
  end
  local cut, w = 0, 0
  local i = 1
  while i <= #title do
    local b = title:byte(i)
    local cl = 1
    if b >= 0xF0 then
      cl = 4
    elseif b >= 0xE0 then
      cl = 3
    elseif b >= 0xC0 then
      cl = 2
    end
    local ch = title:sub(i, i + cl - 1)
    local cw = maki.ui.display_width(ch)
    if w + cw > max - 1 then
      break
    end
    w = w + cw
    cut = i + cl - 1
    i = i + cl
  end
  return title:sub(1, cut) .. "…"
end

-- ------------------------------------------------------------------ bar ----

local bar_win
local bar_buf
local last_win_title
local apply_border_style -- forward declaration; defined in the colors section
local rule_style -- forward declaration; defined in the colors section
local apply_session_color -- forward declaration; defined in the colors section
local auto_color_for -- forward declaration; defined in the auto color section
local record_pane -- forward declaration; defined in the auto color section
local watch_close -- forward declaration; defined in the events section

-- What the bar knows about each session: { title, cwd } keyed by session
-- id, filled by autocmd payloads. Rendering reads only this cache.
local cache = {}
-- The session on screen. The focus event sets it, and so does a title
-- event for the focused tab (a reset or a load swaps the id in place).
local cur_id

-- session id -> the chat on screen. Absent means "main".
local focused_tasks = {}

local function bar_label(title)
  return "[" .. short_title(title, MAX_CELLS) .. "]"
end

local function focused_task(sid)
  return focused_tasks[sid] or "main"
end

-- Only the main chat always keeps its input box. A finished or moved call
-- draws the "esc back" hint. A running subagent still has a box, so its
-- tab loses the bar too, since the host gives no signal for the box.
local function focused_chat_takes_messages()
  return focused_task(cur_id) == "main"
end

local function bar_wanted()
  local e = cur_id and cache[cur_id]
  local title = e and e.title
  return title and title ~= "" and title ~= "New session"
    and not needs_input[cur_id]
    and focused_chat_takes_messages()
end

local function entry(sid)
  if not sid then
    return nil
  end
  local e = cache[sid]
  if not e then
    e = {}
    cache[sid] = e
  end
  return e
end

local function guard(fn, what)
  local ok, err = pcall(fn)
  if not ok then
    maki.log.error(PLUGIN .. ": " .. what .. " failed: " .. tostring(err))
  end
end

local function close_bar()
  if bar_win then
    pcall(function() bar_win:close() end)
    bar_win = nil
  end
  bar_buf = nil
end

-- terminal title: "<title> - <short cwd> (maki)" when titled, "maki - <short
-- cwd>" when not. The cwd collapses like macOS window titles do: every
-- component except the last keeps its first letter
-- (~/Documents/inference/vllm -> ~/D/i/vllm); under ~ the first component
-- stays whole.
local function mac_short(path)
  local prefix = ""
  local rest = path
  if rest:sub(1, 1) == "/" then
    prefix = "/"
    rest = rest:sub(2)
  end
  local parts = {}
  for part in rest:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  if #parts <= 1 then
    return path
  end
  local out = {}
  for i, part in ipairs(parts) do
    if i == #parts then
      out[i] = part
    else
      out[i] = part:sub(1, 1)
    end
  end
  return prefix .. table.concat(out, "/")
end

local function short_cwd(cwd)
  if not cwd or cwd == "" then
    return nil
  end
  if maki.uv and maki.uv.os_homedir then
    local home = maki.uv.os_homedir()
    if home and home ~= "" and cwd:sub(1, #home) == home then
      local rest = cwd:sub(#home + 1)
      if rest == "" then
        return "~"
      end
      return "~/" .. mac_short(rest:sub(2))
    end
  end
  return mac_short(cwd)
end

local function win_title(title, cwd)
  if cwd then
    if title then
      return title .. " - " .. cwd .. " (maki)"
    end
    return "maki - " .. cwd
  end
  if title then
    return title .. " (maki)"
  end
  return "maki"
end

-- (Re)writes the bar's single line into the persistent buffer: one blank
-- cell, then the name block with the running-task badge when there is one.
-- The window is no wider than that, so the host draws the rest of the
-- border line underneath it.
local function paint_line(label, nbg, nfg)
  if not bar_buf then
    return
  end
  bar_buf:set_lines({
    { { " ", {} }, { label, { fg = nfg, bg = nbg, bold = true } } },
  })
end

-- One blank cell before the block, so the theme's line does not run into it.
local function label_width(label)
  return maki.ui.display_width(label) + 1
end

-- The window follows the label when the title changes width.
local bar_width
local function fit_width(win, label)
  local width = label_width(label)
  if width == bar_width then
    return
  end
  bar_width = width
  if win then
    pcall(function()
      win:set_config({ width = width })
    end)
  end
end

local function render_bar()
  local e = cur_id and cache[cur_id]
  local title = e and e.title
  local cwd = e and e.cwd
  apply_border_style(rule_style())
  local show_bar = bar_wanted()

  -- terminal window title follows the session name and cwd; untruncated,
  -- and shown for any real title, user-set or auto-generated.
  if maki.ui.set_window_title then
    local display = (title and title ~= "" and title ~= "New session") and title or nil
    local wt = win_title(display, short_cwd(cwd))
    if wt ~= last_win_title then
      pcall(maki.ui.set_window_title, wt)
      last_win_title = wt
    end
  end

  if not show_bar then
    close_bar()
    return
  end

  local label = bar_label(title)
  local nbg = name_bg()

  -- One persistent window: resizes and title changes rewrite its buffer
  -- with set_lines instead of tearing the window down, so the bar never
  -- flickers against the input box it sits on.
  if bar_win and bar_win.is_open and bar_win:is_open() and bar_buf then
    paint_line(label, nbg, readable_fg(nbg))
    fit_width(bar_win, label)
    return
  end

  local buf = maki.ui.buf({ scratch = true })
  bar_buf = buf
  paint_line(label, nbg, readable_fg(nbg))

  local wopts = {
    anchor = "SE",
    row = -1, -- the prompt box's bottom border line
    col = 0, -- flush against the right edge of that line
    width = label_width(label),
    height = 1,
    border = "none",
    focus = false,
    zindex = 40,
  }
  if cur_id then
    -- A window belongs to one session and closes when its tab loses focus,
    -- so the bar must name the session it currently paints for.
    wopts.session = cur_id
  end
  local ok, win = pcall(maki.ui.open_win, buf, wopts)
  if ok then
    bar_win = win
    bar_width = label_width(label)
    watch_close(win)
  else
    maki.log.error(PLUGIN .. ": open_win failed: " .. tostring(win))
    bar_win = nil
    bar_buf = nil
    bar_width = nil
  end
end

-- --------------------------------------------------------------- events ----

-- First sight of a session: read it once. A title set before this run (a
-- loaded or resumed tab) never arrives as an event, so the cache has to be
-- seeded; from then on the payloads keep it current. Runs inside an autocmd
-- callback, which may suspend while the UI answers the read.
local function seed(sid)
  local e = entry(sid)
  if e.seeded then
    return
  end
  local snap, err = maki.session.read({ session = sid })
  if snap then
    e.seeded = true
    working[sid] = snap.status == "working"
    needs_input[sid] = snap.status == "needs_input"
    if snap.title and snap.title ~= "" then
      e.title = snap.title
    end
    if snap.cwd and snap.cwd ~= "" then
      e.cwd = snap.cwd
    end
  elseif err and err ~= "no interactive UI attached" then
    maki.log.error(PLUGIN .. ": session read: " .. tostring(err))
  end
  if auto_enabled then
    guard(function()
      auto_color_for(sid)
    end, "auto color")
  end
end

local function sync_focused_task(sid)
  focused_tasks[sid] = "main"
  for _, row in ipairs(maki.task.list() or {}) do
    if row.focused and row.id then
      focused_tasks[sid] = row.id
      return
    end
  end
end

maki.api.create_autocmd({
  "SessionTitleChanged",
  "SessionFocusChanged",
  "SessionCwdChanged",
}, {
  callback = function(ev)
    local d = ev.data or {}
    if d.session_id == nil then
      return
    end
    if d.focused == false then
      return
    end
    if ev.event == "SessionFocusChanged" or d.session_id ~= cur_id then
      cur_id = d.session_id
    end
    local e = entry(d.session_id)
    if ev.event == "SessionTitleChanged" then
      e.title = d.title
      render_bar()
    elseif ev.event == "SessionCwdChanged" then
      e.cwd = d.cwd
      render_bar()
    else
      -- A tab taking focus may hold a title this run never heard about.
      seed(d.session_id)
      sync_focused_task(d.session_id)
      -- the borders follow the focused session's saved color
      apply_session_color(d.session_id)
      render_bar()
    end
  end,
})

maki.api.create_autocmd("TaskFocusChanged", {
  callback = function(ev)
    local d = ev.data or {}
    if not d.session_id then
      return
    end
    focused_tasks[d.session_id] = d.id or "main"
    if d.session_id == cur_id then
      guard(render_bar, "task focus render")
    end
  end,
})

maki.api.create_autocmd({ "SessionReset", "SessionEnd" }, {
  callback = function(ev)
    local sid = (ev.data or {}).session_id or ""
    working[sid] = nil
    needs_input[sid] = nil
    focused_tasks[sid] = nil
  end,
})

-- A turn starts or ends. Only the rule changes: it fades toward the
-- background while the agent in front works, the way the host dims its own
-- chrome, and comes back to the session's color when the turn ends.
maki.api.create_autocmd("SessionStatusChanged", {
  callback = function(ev)
    local d = ev.data or {}
    if not d.session_id then
      return
    end
    working[d.session_id] = d.status == "working"
    needs_input[d.session_id] = d.status == "needs_input"
    if d.session_id == cur_id then
      apply_border_style(rule_style())
      render_bar()
    end
  end,
})

-- A close from the host is not the end of the bar. The host closes
-- session windows on its own (a reset, a reload, a tab juggle, a
-- sleep/wake cycle), and no title, cwd or focus autocmd follows some of
-- those, so a bar that only re-rendered on events would stay gone. A
-- close therefore re-opens the window when the session is still focused
-- and its title still warrants a bar; a session that lost its tab stays
-- closed, because its focus event re-opens the bar when it returns.
local reopens, last_reopen = 0, 0
watch_close = function(win)
  if not win then
    return
  end
  maki.async.spawn(function()
    while bar_win == win do
      local ev = win:recv()
      if not ev or ev.type == "close" then
        bar_win = nil
        bar_buf = nil
        local wanted = bar_wanted()
        local now = os.time()
        if now - last_reopen > REOPEN_WINDOW_S then
          reopens = 0
        end
        if wanted and reopens < REOPEN_BUDGET and maki.session.current() == cur_id then
          reopens = reopens + 1
          last_reopen = now
          maki.defer_fn(function()
            guard(render_bar, "reopen")
          end, REOPEN_DELAY_MS)
        end
        return
      end
    end
  end)
end

-- -------------------------------------------------------------- colors ----

-- The picker list and name-to-hex resolution live in the shared swatches
-- module, so every plugin that offers a color pick offers the same colors
-- (progress_bar's `color` option uses it too).
local swatch_list = swatches.swatch_list

-- ------------------------------------------------------ saved colors ----
-- session id -> hex, in ~/.local/state/maki/session_colors.json. /color
-- writes it; the focus handler reads it, so a restored session keeps
-- its color and a session without one resets the borders to the theme.

local COLORS_FILE = "~/.local/state/maki/session_colors.json"
local saved_colors

local function valid_saved_color(value)
  return value == "default" or type(value) == "string"
    and value:match("^#%x%x%x%x%x%x$") ~= nil
end

local function sanitize_colors(t)
  local out = {}
  if type(t) == "table" then
    for sid, c in pairs(t) do
      if type(sid) == "string" and sid ~= "" and valid_saved_color(c) then
        out[sid] = c
      end
    end
  end
  return out
end

local function load_colors()
  if not saved_colors then
    saved_colors = {}
    local text = maki.fs.read(COLORS_FILE)
    if text and text ~= "" then
      local t, err = maki.json.decode(text)
      if t then
        saved_colors = sanitize_colors(t)
      else
        maki.log.error(PLUGIN .. ": colors file: " .. tostring(err))
      end
    end
  end
  return saved_colors
end

local function persist_color(sid, value)
  if not sid then
    return -- no session to key it under; applied live only
  end
  load_colors()
  if value == nil then
    saved_colors[sid] = nil
  else
    saved_colors[sid] = value
  end
  local s, err = maki.json.encode(saved_colors)
  if not s then
    maki.log.error(PLUGIN .. ": encode colors: " .. tostring(err))
    return
  end
  local ok, werr = maki.fs.write(COLORS_FILE, s)
  if not ok then
    maki.log.error(PLUGIN .. ": write colors: " .. tostring(werr))
  end
end

-- --------------------------------------------------------- auto color ----
-- A new session takes the next pool color no live pane in this Herdr server
-- holds. The pane registry keeps those colors across processes: each maki
-- writes its own pane's entry, and only panes `herdr pane list` still reports
-- count as taken, so a closed pane never blocks a color.

local REGISTRY_FILE_NAME = "session_bar_panes.json"
local HERDR_LIST_TIMEOUT_MS = 500
local U32 = 4294967296
local FNV_OFFSET = 2166136261
local FNV_PRIME = 16777619

local function mul32(h, prime)
  local lo = h % 65536
  local hi = (h - lo) / 65536
  return ((lo * prime) % U32 + (hi * prime % 65536) * 65536) % U32
end

local function fnv1a32(text)
  local h = FNV_OFFSET
  for i = 1, #text do
    h = bit32.bxor(h, text:byte(i))
    h = mul32(h, FNV_PRIME)
  end
  return h
end

local state_dir = maki.env.state_dir and maki.env.state_dir()
local REGISTRY_FILE = state_dir and (state_dir .. "/" .. REGISTRY_FILE_NAME) or nil
local server_id = string.format("%08x", fnv1a32(herdr_socket))

local panes, panes_loaded

local function valid_pane_entry(entry)
  return type(entry) == "table"
    and type(entry.server) == "string"
    and type(entry.tab) == "string"
    and type(entry.session) == "string"
    and type(entry.color) == "string"
    and entry.color:match("^#%x%x%x%x%x%x$") ~= nil
end

local function load_panes()
  if panes_loaded then
    return panes
  end
  panes_loaded = true
  panes = {}
  if not REGISTRY_FILE then
    return panes
  end
  local text = maki.fs.read(REGISTRY_FILE)
  if not text or text == "" then
    return panes
  end
  local t, err = maki.json.decode(text)
  if type(t) ~= "table" then
    if err then
      maki.log.error(PLUGIN .. ": panes file: " .. tostring(err))
    end
    return panes
  end
  for pane, entry in pairs(t) do
    if type(pane) == "string" and valid_pane_entry(entry) then
      panes[pane] = entry
    end
  end
  return panes
end

local function prune_into(registry, server, live)
  local removed = {}
  if not live then
    return removed
  end
  for pane, entry in pairs(registry) do
    if entry.server == server and not live[pane] then
      registry[pane] = nil
      removed[#removed + 1] = pane
    end
  end
  return removed
end

local function write_panes(live)
  if not REGISTRY_FILE then
    return
  end
  load_panes()
  prune_into(panes, server_id, live)
  local s, err = maki.json.encode(panes)
  if not s then
    maki.log.error(PLUGIN .. ": encode panes: " .. tostring(err))
    return
  end
  local ok, werr = maki.fs.write(REGISTRY_FILE, s)
  if not ok then
    maki.log.error(PLUGIN .. ": write panes: " .. tostring(werr))
  end
end

local function reload_panes()
  panes_loaded = false
  return load_panes()
end

-- Pane ids `herdr pane list` still reports, or nil when herdr cannot answer.
local function live_panes()
  if not herdr_bin or herdr_bin == "" then
    return nil
  end
  local id, err = maki.fn.jobstart({ herdr_bin, "pane", "list" }, { stderr = false, tail = 200 })
  if not id then
    maki.log.warn(PLUGIN .. ": herdr pane list: " .. tostring(err))
    return nil
  end
  local result, werr = maki.fn.jobwait(id, HERDR_LIST_TIMEOUT_MS)
  if not result then
    maki.fn.jobstop(id)
    maki.log.warn(PLUGIN .. ": herdr pane list: " .. tostring(werr))
    return nil
  end
  if result.exit_code ~= 0 then
    maki.log.warn(PLUGIN .. ": herdr pane list exited " .. tostring(result.exit_code))
    return nil
  end
  local data = maki.json.decode(result.stdout)
  local rows = data and data.result and data.result.panes
  if type(rows) ~= "table" then
    maki.log.warn(PLUGIN .. ": herdr pane list: unexpected output")
    return nil
  end
  local live = {}
  for _, row in ipairs(rows) do
    if type(row) == "table" and type(row.pane_id) == "string" then
      live[row.pane_id] = true
    end
  end
  return live
end

local function taken_from(registry, server, live, tab, skip_pane)
  local taken = {}
  if not live then
    return taken
  end
  for pane, entry in pairs(registry) do
    if pane ~= skip_pane
      and entry.server == server
      and live[pane]
      and (tab == nil or entry.tab == tab)
    then
      taken[entry.color] = true
    end
  end
  return taken
end

local function taken_colors(live, tab, skip_pane)
  return taken_from(load_panes(), server_id, live, tab, skip_pane)
end

local function first_free(pool, index, taken)
  for offset = 0, #pool - 1 do
    local color = pool[(index - 1 + offset) % #pool + 1]
    if not taken[color] then
      return color
    end
  end
  return nil
end

local function pick_auto_color(pool, seed, taken, tab_taken)
  if #pool == 0 then
    return nil
  end
  local index = fnv1a32(seed) % #pool + 1
  local choice = first_free(pool, index, taken)
  if not choice then
    choice = first_free(pool, index, tab_taken)
  end
  if not choice then
    choice = pool[index]
  end
  return choice, index
end

local function auto_pick(args)
  if type(args.sid) ~= "string" or args.sid == "" then
    return nil
  end
  if args.saved and args.saved[args.sid] ~= nil then
    return nil
  end
  return (pick_auto_color(args.pool, args.seed, args.taken or {}, args.tab_taken or {}))
end

-- Another process can claim the same color between our read and our write.
-- Re-read the registry once and move to a free color if a live pane took it.
local function reroll(sid, pane, live, pool, index)
  if not live then
    return nil
  end
  reload_panes()
  local mine = panes[pane]
  if not mine then
    return nil
  end
  for other, entry in pairs(panes) do
    if other ~= pane and entry.server == server_id and live[other] and entry.color == mine.color then
      local taken = taken_colors(live, nil, pane)
      local replacement = first_free(pool, index, taken)
      if not replacement or replacement == mine.color then
        return nil
      end
      mine.color = replacement
      mine.ts = os.time()
      persist_color(sid, replacement)
      write_panes(live)
      return replacement
    end
  end
  return nil
end

-- Keep this pane's registry entry in step with the focused session's color,
-- so other panes treat it as taken.
record_pane = function(sid, color)
  if not auto_enabled or not auto_pane or not sid then
    return
  end
  load_panes()
  local current = panes[auto_pane]
  if type(color) == "string" and color:match("^#%x%x%x%x%x%x$") then
    if current
      and current.server == server_id
      and current.tab == herdr_tab
      and current.session == sid
      and current.color == color
    then
      return
    end
    panes[auto_pane] = { server = server_id, tab = herdr_tab, session = sid, color = color, ts = os.time() }
  elseif not current then
    return
  else
    panes[auto_pane] = nil
  end
  write_panes(nil)
end

auto_color_for = function(sid)
  if not auto_enabled or type(sid) ~= "string" or sid == "" then
    return nil
  end
  local saved = load_colors()
  if saved[sid] ~= nil then
    return nil
  end
  local pool = swatches.color_pool()
  if #pool == 0 then
    return nil
  end
  local live = auto_pane and live_panes() or nil
  local seed = auto_pane and (auto_pane .. ":" .. sid) or sid
  local choice = auto_pick({
    sid = sid,
    saved = saved,
    pool = pool,
    seed = seed,
    taken = auto_pane and taken_colors(live, nil, auto_pane) or {},
    tab_taken = auto_pane and taken_colors(live, herdr_tab, auto_pane) or {},
  })
  if not choice then
    return nil
  end
  persist_color(sid, choice)
  if auto_pane then
    load_panes()
    panes[auto_pane] = { server = server_id, tab = herdr_tab, session = sid, color = choice, ts = os.time() }
    write_panes(live)
    local index = fnv1a32(seed) % #pool + 1
    choice = reroll(sid, auto_pane, live, pool, index) or choice
  end
  return choice
end

-- The focused session's color: nil means the theme's own. Skipped when
-- the wanted color is already on screen, so a focus event never churns
-- the theme.
apply_session_color = function(sid)
  local c = sid and load_colors()[sid] or nil
  record_pane(sid, c)
  if c == opts.name_color then
    return
  end
  opts.name_color = c
  apply_border_style(rule_style())
end

-- ------------------------------------------------------------- theme io ----
-- The rule's color lives in the maki theme, outside the plugin. /color keeps
-- the two in step: the same hex paints the rule and the [name] block, and
-- the rule fades toward the background while the agent works.

local function rgb(hex)
  if type(hex) ~= "string" then
    return nil
  end
  local r, g, b = hex:match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then
    return nil
  end
  return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
end

local function lerp(from, to, t)
  return math.floor(from + (to - from) * t + 0.5)
end

-- A hex color blends cell by cell toward the background, which is the same
-- fade the host applies to its own chrome. A palette or ANSI color has no
-- RGB here, so it falls back to the terminal's dim attribute.
local function fade(hex)
  local r, g, b = rgb(hex)
  local br, bg, bb = rgb(maki.ui.theme_color and maki.ui.theme_color("background"))
  if not r or not br then
    return { fg = hex, dim = true }
  end
  return {
    fg = string.format(
      "#%02x%02x%02x",
      lerp(r, br, DIM_FACTOR),
      lerp(g, bg, DIM_FACTOR),
      lerp(b, bb, DIM_FACTOR)
    ),
  }
end

-- What the rule should be: the session's color, faded while the agent
-- works, and nothing at all when the session has no color, so the theme's
-- own rule and its busy style apply.
rule_style = function()
  local color = opts.name_color
  if not color or color == "default" then
    return nil
  end
  if working[cur_id] then
    return fade(color)
  end
  return { fg = color }
end

-- A paint of the same style is not repeated: the host rebuilds the whole
-- theme for one call, and the bar renders on every tick.
local last_painted
apply_border_style = function(style)
  if not CAN_PAINT then
    return
  end
  local key = {}
  if style then
    key[#key + 1] = tostring(style.fg)
    key[#key + 1] = style.dim and "dim" or ""
  end
  key = table.concat(key, "|")
  if key == last_painted then
    return
  end
  last_painted = key
  -- one key paints the whole rule: the transcript separator and the input
  -- box border
  maki.ui.set_theme_style("separator", style)
end

local function canonical_color(value)
  if type(value) ~= "string" or value == "" then
    return nil
  end
  if value == "default" then
    return "default"
  end
  -- the picker hands over the hex already; typed input is a swatch name
  if value:match("^#%x%x%x%x%x%x$") then
    return value
  end
  return swatches.resolve(value)
end

local function set_color(value)
  local c = canonical_color(value)
  if not c then
    maki.ui.flash("'" .. tostring(value) .. "' is not a color. Use a swatch name (see the picker) or 'default'.")
    return
  end
  opts.name_color = c
  apply_border_style(rule_style())
  persist_color(cur_id, c)
  record_pane(cur_id, c)
  guard(render_bar, "render")
end

-- A name matches when every word of the query is in it, in any order.
local function matches_all(label, query)
  local hay = label:lower()
  for word in query:lower():gmatch("%S+") do
    if not hay:find(word, 1, true) then
      return false
    end
  end
  return true
end

local function filter_rows(rows, query)
  local out = {}
  for _, row in ipairs(rows) do
    if matches_all(row.label, query) then
      out[#out + 1] = row
    end
  end
  return out
end

-- The selected row's label takes the color it would apply, so the picker
-- shows the choice and not only its name. The chip on every row keeps a
-- swatch readable before it is picked.
local function color_row(row, selected, width, sel_bg)
  local label = PICKER_INDENT .. row.label
  local base = "item"
  if selected then
    base = row.hex and { fg = row.hex, bg = sel_bg } or "selected"
  end
  local spans = { { label, base } }
  local used = maki.ui.display_width(label)
  if row.hex then
    local chip = "  " .. row.label .. "  "
    local pad = width - used - maki.ui.display_width(chip) - PICKER_RIGHT_PAD
    if pad >= PICKER_MIN_GAP then
      spans[#spans + 1] = { string.rep(" ", pad), base }
      spans[#spans + 1] = { chip, { bg = row.hex, fg = readable_fg(row.hex) } }
      used = width - PICKER_RIGHT_PAD
    end
  end
  if used < width then
    spans[#spans + 1] = { string.rep(" ", width - used), base }
  end
  return spans
end

-- ListPicker paints every selected label with one theme style, and this
-- picker wants the row to wear its own color, so it draws its own list.
local function open_color_picker(rows)
  local input = TextInput.new()
  local sel_bg = maki.ui.theme_style and (maki.ui.theme_style("item_selected") or {}).bg
  local shown, cursor = rows, 1
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = PICKER_TITLE,
    footer = PICKER_FOOTER,
    height = #rows + PICKER_CHROME + 2,
    reserved_bottom = 1,
  })
  local width, height = win.width, win.height

  local function draw()
    local lines = {}
    for _, line in ipairs(input:render(PICKER_QUERY_PREFIX).lines) do
      lines[#lines + 1] = line
    end
    lines[#lines + 1] = {}
    local first = #lines + 1
    if #shown == 0 then
      lines[first] = { { NO_MATCHES, "dim" } }
    else
      for i, row in ipairs(shown) do
        lines[first + i - 1] = color_row(row, i == cursor, width, sel_bg)
      end
    end
    win:set_config({ reserved_top = first - 1 })
    buf:set_lines(lines)
    if #shown > 0 then
      win:set_cursor(first + cursor - 1)
    end
  end

  while true do
    draw()
    local ev = win:recv()
    if not ev or ev.type == "close" then
      return nil
    end
    if ev.type == "resize" then
      width, height = ev.width, ev.height
    elseif ev.type == "key" then
      local key = ev.key
      if key == "<Esc>" or key == "<C-c>" then
        win:close()
        return nil
      elseif key == "<CR>" then
        if #shown > 0 then
          win:close()
          return shown[cursor]
        end
      elseif
        not ListNav.handle_key(key, cursor, { count = #shown, page = math.max(height - PICKER_CHROME, 1) }, function(to)
          cursor = to
        end)
      then
        if input:handle_key(key) == TextInput.Result.CHANGED then
          shown = filter_rows(rows, input:value())
          cursor = 1
        end
      end
    end
  end
end

local function pick_color()
  local rows = {
    { label = "default (theme)", value = nil },
  }
  for _, sw in ipairs(swatch_list()) do
    -- the hex is what gets applied; the names are only a label
    -- here, so the color never depends on later resolution
    rows[#rows + 1] = { label = sw.label, value = sw.hex, hex = sw.hex }
  end
  local choice = open_color_picker(rows)
  if choice then
    if choice.value == nil then
      -- "default (theme)": same as reset
      opts.name_color = nil
      apply_border_style(rule_style())
      persist_color(cur_id, "default")
      record_pane(cur_id, nil)
      guard(render_bar, "render")
      return
    end
    set_color(choice.value)
  end
end

if CAN_PAINT then
  maki.api.register_command({
    name = "/color",
    description = "Set the session-name and border color: /color [name|default|reset]",
    nargs = "*",
    handler = function(copts)
      local fargs = copts.fargs or {}

      if #fargs == 0 then
        pick_color()
        return
      end

      local cmd = fargs[1]

      if cmd == "reset" then
        opts.name_color = nil
        apply_border_style(rule_style())
        persist_color(cur_id, "default")
        record_pane(cur_id, nil)
        guard(render_bar, "render")
        return
      end

      if fargs[2] == nil then
        set_color(cmd)
        return
      end

      maki.ui.flash("Usage: /color [name|default] | reset")
    end,
  })
end

-- first paint once the UI has settled. A restored session emits no title
-- event (the host seeds last_title from the loaded title), so if no focus
-- event arrived either, ask the host which session is focused and seed it
-- here instead of painting an empty cache.
maki.defer_fn(function()
  if not cur_id then
    local sid = maki.session.current()
    if sid and sid ~= "" then
      cur_id = sid
      seed(sid)
      sync_focused_task(sid)
      apply_session_color(sid)
    end
  end
  guard(render_bar, "first render")
end, 300)

-- Test seam: the pure helpers, for session_bar_spec (run via /spec).
return {
  _test = {
    readable_fg = readable_fg,
    short_title = short_title,
    mac_short = mac_short,
    win_title = win_title,
    short_cwd = short_cwd,
    valid_color = canonical_color,
    matches_all = matches_all,
    filter_rows = filter_rows,
    color_row = color_row,
    valid_saved_color = valid_saved_color,
    sanitize_colors = sanitize_colors,
    fade = fade,
    label_width = label_width,
    fnv1a32 = fnv1a32,
    pick_auto_color = pick_auto_color,
    auto_pick = auto_pick,
    taken_from = taken_from,
    prune_into = prune_into,
  },
}
