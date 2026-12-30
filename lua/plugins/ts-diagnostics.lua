-- TypeScript/JavaScript diagnostics (errors, warnings, go-to-definition) via vtsls, OFF by default.
--   <Leader>ue   toggle the TS server on/off (also `:TsDiagnostics [on|off]`)
-- The server is a separate process: starting it never blocks the editor, and errors appear as soon as
-- tsserver has loaded the project. While it loads, a small animated "TS" badge sits in the bottom-right corner
-- (spinner + pulsing opacity + colour shimmer), flashes green when ready, then disappears. tsserver only
-- reports diagnostics for open buffers, like VSCode. It uses the workspace's own TypeScript
-- (autoUseWorkspaceTsdk). While it is off, goto-definition.lua keeps using its ripgrep fallback.
local SERVER = "vtsls"
local NOTIFY_ID = "ts_diagnostics"

local function notify(msg, level, timeout)
  vim.notify(msg, level or vim.log.levels.INFO, { id = NOTIFY_ID, title = "TS diagnostics", timeout = timeout })
end

-- Badge ---------------------------------------------------------------------------------------------------
local badge = {}
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SHADES = 16 -- colour steps of the shimmer
local HL_SHADE, HL_READY = "TsDiagBadge", "TsDiagBadgeReady"
local BADGE_W = 6

local function define_hl()
  local function get(name, key, fallback)
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    return ok and hl[key] or fallback
  end
  local function mix(a, b, t)
    local function ch(c, s) return bit.band(bit.rshift(c, s), 0xff) end
    local r = ch(a, 16) + (ch(b, 16) - ch(a, 16)) * t
    local g = ch(a, 8) + (ch(b, 8) - ch(a, 8)) * t
    local bl = ch(a, 0) + (ch(b, 0) - ch(a, 0)) * t
    return bit.lshift(math.floor(r + 0.5), 16) + bit.lshift(math.floor(g + 0.5), 8) + math.floor(bl + 0.5)
  end
  local text = get("Normal", "bg", 0x1e1e1e)
  local c1, c2 = get("DiagnosticInfo", "fg", 0x3794ff), get("Special", "fg", 0xc586c0)
  for i = 0, SHADES - 1 do
    -- ping-pong between the two colours: 0 -> 1 -> 0
    local t = (1 - math.cos(i / SHADES * 2 * math.pi)) / 2
    vim.api.nvim_set_hl(0, HL_SHADE .. i, { fg = text, bg = mix(c1, c2, t), bold = true })
  end
  vim.api.nvim_set_hl(0, HL_READY, { fg = text, bg = get("DiagnosticOk", "fg", 0x4ec9b0), bold = true })
end
define_hl()
vim.api.nvim_create_autocmd("ColorScheme", { callback = define_hl })

-- last text row, just above the statusline (and the command line)
local function badge_row() return math.max(vim.o.lines - vim.o.cmdheight - 2, 0) end

local function badge_alive() return badge.win and vim.api.nvim_win_is_valid(badge.win) end

local function badge_stop_timer()
  if badge.timer then
    badge.timer:stop()
    badge.timer:close()
    badge.timer = nil
  end
end

local function badge_close()
  badge_stop_timer()
  if badge_alive() then vim.api.nvim_win_close(badge.win, true) end
  if badge.buf and vim.api.nvim_buf_is_valid(badge.buf) then vim.api.nvim_buf_delete(badge.buf, { force = true }) end
  badge = {}
end

local function badge_place()
  if badge_alive() then
    vim.api.nvim_win_set_config(badge.win, { relative = "editor", row = badge_row(), col = vim.o.columns - BADGE_W - 2 })
  end
end
vim.api.nvim_create_autocmd({ "VimResized", "OptionSet" }, { pattern = { "*", "cmdheight" }, callback = badge_place })

local function badge_loading()
  if badge_alive() then return end
  badge_close()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    row = badge_row(),
    col = vim.o.columns - BADGE_W - 2,
    width = BADGE_W,
    height = 1,
    style = "minimal",
    border = "none",
    focusable = false,
    zindex = 200,
    noautocmd = true,
  })
  badge = { buf = buf, win = win, timer = vim.uv.new_timer() }
  local frame = 0
  badge.timer:start(
    0,
    50,
    vim.schedule_wrap(function()
      if not badge_alive() then return end
      frame = frame + 1
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { " " .. SPIN[frame % #SPIN + 1] .. " TS " })
      -- slow colour glide (~3 s loop) and a smooth opacity pulse (~2 s period), both on the same window
      vim.wo[win].winhighlight = "Normal:" .. HL_SHADE .. math.floor(frame / 3) % SHADES
      vim.wo[win].winblend = math.floor(45 + 35 * math.sin(frame * 0.16))
    end)
  )
end

local function badge_ready()
  if not badge_alive() then return end
  badge_stop_timer()
  vim.api.nvim_buf_set_lines(badge.buf, 0, -1, false, { "  ✓ TS " })
  vim.wo[badge.win].winhighlight = "Normal:" .. HL_READY
  -- fade out over ~0.6 s after a short hold
  vim.defer_fn(function()
    if not badge_alive() then return end
    local win, b = badge.win, 0
    local t = vim.uv.new_timer()
    badge.timer = t
    t:start(
      0,
      30,
      vim.schedule_wrap(function()
        b = b + 6
        if b >= 100 or not vim.api.nvim_win_is_valid(win) then return badge_close() end
        vim.wo[win].winblend = b
      end)
    )
  end, 900)
end

-- Toggle / lifecycle --------------------------------------------------------------------------------------
local function set(on)
  if on == nil then on = not vim.g.ts_diagnostics end
  vim.g.ts_diagnostics = on
  vim.lsp.enable(SERVER, on)
  if on then
    notify("On (starts when a TS/JS file is open)", nil, 2500)
  else
    badge_close()
    notify("Off", nil, 1500)
  end
end

do
  local group = vim.api.nvim_create_augroup("ts_diagnostics_badge", { clear = true })
  local active, seen = {}, false
  local function settle() -- debounce: tsserver emits several begin/end pairs while loading
    vim.defer_fn(function()
      if vim.tbl_isempty(active) and seen then badge_ready() end
    end, 400)
  end
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if not client or client.name ~= SERVER then return end
      if badge_alive() and badge.timer then return end -- another buffer attaching during the same load
      active, seen = {}, false
      badge_loading()
      vim.defer_fn(function() -- safety net: server never reported progress
        if not seen then
          seen = true
          settle()
        end
      end, 20000)
    end,
  })
  vim.api.nvim_create_autocmd("LspProgress", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if not client or client.name ~= SERVER then return end
      local token, value = ev.data.params.token, ev.data.params.value
      if value.kind == "end" then
        active[token] = nil
        settle()
      else
        seen = true
        active[token] = true
      end
    end,
  })
  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(ev)
      local client = vim.lsp.get_client_by_id(ev.data.client_id)
      if client and client.name == SERVER and #vim.lsp.get_clients { name = SERVER } <= 1 then badge_close() end
    end,
  })
end

vim.api.nvim_create_user_command("TsDiagnostics", function(o)
  set(o.args == "on" and true or o.args == "off" and false or nil)
end, { nargs = "?", complete = function() return { "on", "off" } end })

---@type LazySpec
return {
  {
    "WhoIsSethDaniel/mason-tool-installer.nvim",
    optional = true,
    opts = function(_, opts)
      opts.ensure_installed = require("astrocore").list_insert_unique(opts.ensure_installed, { SERVER })
    end,
  },
  {
    "AstroNvim/astrolsp",
    opts = {
      -- AstroNvim enables every installed mason server at startup; `false` keeps vtsls off until toggled.
      handlers = { [SERVER] = false },
      config = {
        [SERVER] = {
          settings = {
            complete_function_calls = false,
            vtsls = { autoUseWorkspaceTsdk = true },
            typescript = {
              tsserver = { maxTsServerMemory = 4096 },
              disableAutomaticTypeAcquisition = true,
              updateImportsOnFileMove = { enabled = "never" },
            },
            javascript = { updateImportsOnFileMove = { enabled = "never" } },
          },
        },
      },
    },
  },
  {
    "AstroNvim/astrocore",
    opts = {
      mappings = {
        n = {
          ["<Leader>ue"] = { function() set() end, desc = "Toggle TS diagnostics (tsserver)" },
        },
      },
    },
  },
}
