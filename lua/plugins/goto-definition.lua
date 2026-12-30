-- VSCode-style "go to definition": <F12>, Ctrl+Click, and `gd`.
-- With an LSP attached it uses the server. Otherwise (only lua_ls is installed here, so TS/Python/AS/Unbound
-- all land here) it runs an async ripgrep over the repo, limited to the current file's language, shows a
-- "Looking for ..." notification while it works, and jumps straight to the closest match. Only when several
-- equally-close matches exist does it open a picker (pre-filled, no second search).
-- Jump back with <C-o>.
local NOTIFY_ID = "goto_definition"
local ext_groups = {
  { "ts", "tsx", "js", "jsx", "mjs", "cjs" },
  { "py", "pyi" },
  { "lua" },
}
local running -- the in-flight rg, so a new request cancels the old one

local function notify(msg, level, timeout)
  vim.notify(msg, level or vim.log.levels.INFO, { id = NOTIFY_ID, title = "Go to definition", timeout = timeout })
end

-- Centered loader popup with an animated braille spinner.
local loader = {}
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local HEIGHT = 4
local ns = vim.api.nvim_create_namespace "goto_definition_loader"

local function loader_stop()
  if loader.timer then
    loader.timer:stop()
    loader.timer:close()
  end
  if loader.win and vim.api.nvim_win_is_valid(loader.win) then vim.api.nvim_win_close(loader.win, true) end
  if loader.buf and vim.api.nvim_buf_is_valid(loader.buf) then vim.api.nvim_buf_delete(loader.buf, { force = true }) end
  loader = {}
end

local function loader_start(word)
  loader_stop()
  local label = "Looking for definition"
  local width = math.max(#label + 8, vim.fn.strdisplaywidth(word) + 8)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  loader.buf = buf
  local frame = 0

  local function draw()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local function center(s)
      local pad = math.floor((width - vim.fn.strdisplaywidth(s)) / 2)
      return string.rep(" ", pad) .. s
    end
    local lines = { "", center(SPIN[frame % #SPIN + 1] .. "  " .. label), center(word), "" }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { end_col = #lines[2], hl_group = "Special" })
    vim.api.nvim_buf_set_extmark(buf, ns, 2, 0, { end_col = #lines[3], hl_group = "Title" })
    frame = frame + 1
  end

  local function open()
    if not loader.buf then return end
    draw()
    local ui = vim.api.nvim_list_uis()[1]
    local cols, rows = ui and ui.width or vim.o.columns, ui and ui.height or vim.o.lines
    loader.win = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      row = math.floor((rows - HEIGHT) / 2),
      col = math.floor((cols - width) / 2),
      width = width,
      height = HEIGHT,
      style = "minimal",
      border = "rounded",
      focusable = false,
      zindex = 250,
      noautocmd = true,
    })
    vim.wo[loader.win].winhighlight = "Normal:NormalFloat,FloatBorder:Special"
    vim.wo[loader.win].winblend = 8
  end

  loader.timer = vim.uv.new_timer()
  -- small delay so instant lookups don't flash a popup, then animate at ~16 fps
  loader.timer:start(
    120,
    60,
    vim.schedule_wrap(function()
      if not loader.buf then return end
      if not loader.win then return open() end
      draw()
    end)
  )
end

local function jump(item)
  vim.cmd "normal! m'" -- keep <C-o> working
  if vim.fs.normalize(vim.api.nvim_buf_get_name(0)) ~= item.file then
    vim.cmd.edit(vim.fn.fnameescape(item.file))
  end
  vim.api.nvim_win_set_cursor(0, { item.lnum, math.max(item.col - 1, 0) })
  vim.cmd "normal! zz"
end

-- Closest to the current file first: same file, then the longest shared path prefix.
local function rank(items, from)
  local function score(item)
    if item.file == from then return math.huge end
    local n = 0
    for i = 1, math.min(#item.file, #from) do
      if item.file:byte(i) ~= from:byte(i) then break end
      n = n + 1
    end
    return n
  end
  for _, it in ipairs(items) do
    it.score = score(it)
  end
  table.sort(items, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.file ~= b.file then return a.file < b.file end
    return a.lnum < b.lnum
  end)
end

local function grep_definition(word)
  if running then pcall(running.kill, running, 15) end
  local cwd = vim.uv.cwd()
  local from = vim.fs.normalize(vim.api.nvim_buf_get_name(0))
  local ext = vim.fn.fnamemodify(from, ":e")
  local w = word:gsub("%$", "\\$")
  local pattern = "\\b(def|class|function|interface|namespace|var|let|const|enum|type)\\s+" .. w .. "\\b"
    .. "|^\\s*" .. w .. "\\s*(:[^=]+)?=[^=]"
  local cmd = { "rg", "--vimgrep", "--no-messages", "--max-columns", "300", "-e", pattern }
  for _, group in ipairs(ext_groups) do
    if vim.tbl_contains(group, ext) then
      for _, e in ipairs(group) do
        vim.list_extend(cmd, { "-g", "*." .. e })
      end
    end
  end

  loader_start(word)
  local handle
  handle = vim.system(cmd, { cwd = cwd, text = true, timeout = 20000 }, function(res)
    vim.schedule(function()
      if running ~= handle then return end -- superseded by a newer request
      running = nil
      loader_stop()
      local items = {}
      for line in (res.stdout or ""):gmatch "[^\r\n]+" do
        local file, lnum, col, text = line:match "^(.-):(%d+):(%d+):(.*)$"
        if file then
          file = vim.fs.normalize(vim.fn.fnamemodify(cwd .. "/" .. file, ":p"))
          items[#items + 1] = { file = file, lnum = tonumber(lnum), col = tonumber(col), text = vim.trim(text) }
        end
      end
      if #items == 0 then
        if res.code == 124 then return notify("Search for '" .. word .. "' timed out", vim.log.levels.WARN, 3000) end
        return notify("No definition found for '" .. word .. "'", vim.log.levels.WARN, 3000)
      end
      rank(items, from)
      if #items == 1 or items[1].score ~= items[2].score then
        notify(vim.fn.fnamemodify(items[1].file, ":.") .. ":" .. items[1].lnum, nil, 1500)
        return jump(items[1])
      end
      notify("", nil, 1) -- dismiss the progress message before the picker opens
      local picks = {}
      for _, it in ipairs(items) do
        picks[#picks + 1] = { text = it.file .. " " .. it.text, file = it.file, pos = { it.lnum, it.col - 1 } }
      end
      require("snacks").picker.pick {
        title = "Definition: " .. word .. " (" .. #items .. ")",
        items = picks,
        format = "file",
        preview = "file",
      }
    end)
  end)
  running = handle
end

local function goto_definition()
  for _, client in ipairs(vim.lsp.get_clients { bufnr = 0 }) do
    if client:supports_method "textDocument/definition" then return vim.lsp.buf.definition() end
  end
  local word = vim.fn.expand "<cword>"
  if word == "" then return end
  grep_definition(word)
end

---@type LazySpec
return {
  "AstroNvim/astrocore",
  opts = {
    mappings = {
      n = {
        ["<F12>"] = { goto_definition, desc = "Go to definition" },
        ["gd"] = { goto_definition, desc = "Go to definition" },
        ["<C-LeftMouse>"] = {
          function()
            local pos = vim.fn.getmousepos()
            if pos.winid == 0 then return end
            vim.api.nvim_set_current_win(pos.winid)
            pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, pos.column - 1 })
            goto_definition()
          end,
          desc = "Go to definition (Ctrl+Click)",
        },
      },
    },
  },
}
