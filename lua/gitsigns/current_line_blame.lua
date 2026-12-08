local async = require('gitsigns.async')
local BlameFormatter = require('gitsigns.blame_formatter')
local debounce = require('gitsigns.debounce')
local util = require('gitsigns.util')

local cache = require('gitsigns.cache').cache
local Config = require('gitsigns.config')
local config = Config.config
local schema = require('gitsigns.config').schema
local error_once = require('gitsigns.message').error_once

local api = vim.api

local namespace = api.nvim_create_namespace('gitsigns_blame')
local update_tasks = {} --- @type table<integer, Gitsigns.async.Task<nil>?>

local M = {}

--- @param bufnr integer
local function reset(bufnr)
  if not api.nvim_buf_is_valid(bufnr) then
    return
  end
  api.nvim_buf_del_extmark(bufnr, namespace, 1)
  vim.b[bufnr].gitsigns_blame_line_dict = nil
end

--- @param virt_text Gitsigns.BlameFmtChunk[]
--- @return string
local function flatten_virt_text(virt_text)
  local res = {} ---@type string[]
  for _, part in ipairs(virt_text) do
    res[#res + 1] = part[1]
  end
  return table.concat(res)
end

--- @param winid integer?
--- @return integer
local function win_width(winid)
  winid = winid or api.nvim_get_current_win()
  local wininfo = vim.fn.getwininfo(winid)[1]
  local textoff = wininfo and wininfo.textoff or 0
  return api.nvim_win_get_width(winid) - textoff
end

--- @param bufnr integer
--- @param lnum integer
--- @return integer
local function line_len(bufnr, lnum)
  local line = assert(api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, true)[1])
  local len = api.nvim_strwidth(line)

  -- Add width of inline virtual text (e.g., inlay hints)
  local extmarks = api.nvim_buf_get_extmarks(
    bufnr,
    -1,
    { lnum - 1, 0 },
    { lnum - 1, -1 },
    { details = true }
  )

  for _, extmark in ipairs(extmarks) do
    local details = extmark[4]
    if details and details.virt_text and details.virt_text_pos == 'inline' then
      for _, vt in ipairs(details.virt_text) do
        len = len + api.nvim_strwidth(vt[1])
      end
    end
  end

  return len
end

---@param bcache Gitsigns.CacheEntry
---@param blame_info Gitsigns.BlameInfoPublic
---@return Gitsigns.BlameFmtChunk[]
local function get_blame_virt_text(bcache, blame_info)
  local git_obj = bcache.git_obj
  local use_nc = blame_info.author == 'Not Committed Yet'
  local config_key = use_nc and 'current_line_blame_formatter_nc' or 'current_line_blame_formatter'
  local fallback_formatter = use_nc and schema.current_line_blame_formatter_nc.default
    or schema.current_line_blame_formatter.default

  local clb_formatter = use_nc and config.current_line_blame_formatter_nc
    or config.current_line_blame_formatter

  if type(clb_formatter) == 'function' then
    local ok, result = pcall(clb_formatter, git_obj.repo.username, blame_info)
    if not ok then
      error_once('Failed running config.%s, using default:\n   %s', config_key, result)
      clb_formatter = fallback_formatter
    else
      local ok_chunks, chunks = pcall(BlameFormatter.sanitize_chunks, result)
      if ok_chunks then
        return chunks
      end

      error_once('Invalid return from config.%s, using default:\n   %s', config_key, chunks)
      clb_formatter = fallback_formatter
    end
  end

  --- @cast clb_formatter string EmmyLuaLs/emmylua-analyzer-rust#372

  return {
    {
      BlameFormatter.expand_string(clb_formatter, git_obj.repo.username, blame_info, {
        self_author_text = 'You',
      }),
      'GitSignsCurrentLineBlame',
    },
  }
end

--- @param bcache Gitsigns.CacheEntry
--- @param lnum integer
--- @param blame_info Gitsigns.BlameInfo
--- @param opts Gitsigns.CurrentLineBlameOpts
local function handle_blame_info(bcache, lnum, blame_info, opts)
  local bufnr = bcache.bufnr
  blame_info = util.convert_blame_info(blame_info)

  local virt_text = get_blame_virt_text(bcache, blame_info)
  local virt_text_str = flatten_virt_text(virt_text)

  vim.b[bufnr].gitsigns_blame_line_dict = blame_info
  vim.b[bufnr].gitsigns_blame_line = virt_text_str

  if opts.virt_text then
    local virt_text_pos = opts.virt_text_pos
    -- If right_align and the text is too long, move to eol so the line isn't
    -- obscured and the blame is truncated.
    if virt_text_pos == 'right_align' then
      local win = vim.fn.bufwinid(bufnr)
      if api.nvim_strwidth(virt_text_str) > (win_width(win) - line_len(bufnr, lnum)) then
        virt_text_pos = 'eol'
      end
    end
    api.nvim_buf_set_extmark(bufnr, namespace, lnum - 1, 0, {
      id = 1,
      virt_text = virt_text,
      virt_text_pos = virt_text_pos,
      priority = opts.virt_text_priority,
      hl_mode = 'combine',
    })
  end
end

--- @param winid integer
--- @return integer lnum
local function get_lnum(winid)
  return api.nvim_win_get_cursor(winid)[1]
end

--- @param winid integer
--- @param lnum integer
--- @return boolean
local function foldclosed(winid, lnum)
  ---@return boolean
  return api.nvim_win_call(winid, function()
    return vim.fn.foldclosed(lnum) ~= -1
  end)
end

---@return boolean
local function insert_mode()
  return api.nvim_get_mode().mode == 'i'
end

--- Update function, must be called in async context
--- @async
--- @param bufnr integer
local function update(bufnr)
  async.schedule()
  if not config.current_line_blame or not api.nvim_buf_is_valid(bufnr) then
    return
  end

  if insert_mode() then
    return
  end

  local winid = api.nvim_get_current_win()

  if bufnr ~= api.nvim_win_get_buf(winid) then
    return
  end

  local lnum = get_lnum(winid)

  -- Can't show extmarks on folded lines so skip
  if foldclosed(winid, lnum) then
    return
  end

  local bcache = cache[bufnr]
  if not bcache or not bcache.git_obj.object_name then
    return
  end

  local opts = config.current_line_blame_opts

  local blame_info = bcache:get_blame(lnum, opts)

  if not api.nvim_win_is_valid(winid) or bufnr ~= api.nvim_win_get_buf(winid) then
    return
  end

  if not blame_info then
    reset(bufnr)
    return
  end

  if lnum ~= get_lnum(winid) then
    -- Cursor has moved during events; abort and tr-trigger another update
    update(bufnr)
    return
  end

  handle_blame_info(bcache, lnum, blame_info, opts)
end

-- TODO(lewis6991): opts.delay is always defined as the schema set
-- deep_extend=true
M.update = debounce.debounce_trailing(
  function()
    return config.current_line_blame_opts.delay
  end,
  --- @param bufnr integer
  function(bufnr)
    if update_tasks[bufnr] then
      return
    end

    local task = async.run(update, bufnr)
    update_tasks[bufnr] = task
    task:await(function(err)
      if update_tasks[bufnr] ~= task then
        return
      end
      update_tasks[bufnr] = nil
      if err then
        error(task:traceback(err), 0)
      end
    end)
  end
)

function M.refresh()
  for bufnr, task in pairs(update_tasks) do
    update_tasks[bufnr] = nil
    task:close()
  end

  for k in pairs(cache) do
    reset(k)
  end

  if not config.current_line_blame then
    return
  end

  -- show current buffer line blame immediately
  M.update(api.nvim_get_current_buf())
end

local function configure()
  M.refresh()

  local group = api.nvim_create_augroup('gitsigns.current_line_blame', {})

  if not config.current_line_blame then
    return
  end

  local update_events = { 'BufEnter', 'CursorMoved', 'CursorMovedI', 'WinResized' }
  local reset_events = { 'InsertEnter', 'BufLeave' }

  if config.current_line_blame_opts.use_focus then
    update_events[#update_events + 1] = 'FocusGained'
    reset_events[#reset_events + 1] = 'FocusLost'
  end

  api.nvim_create_autocmd(update_events, {
    group = group,
    callback = function(args)
      reset(args.buf)
      M.update(args.buf)
    end,
  })

  api.nvim_create_autocmd(reset_events, {
    group = group,
    callback = function(args)
      reset(args.buf)
    end,
  })

  api.nvim_create_autocmd('OptionSet', {
    group = group,
    pattern = { 'fileformat', 'bomb', 'eol' },
    callback = function(args)
      reset(args.buf)
    end,
  })
end

do -- Module-level activation
  configure()

  Config.subscribe({ 'current_line_blame', 'current_line_blame_opts' }, function()
    configure()
  end)
end

return M
