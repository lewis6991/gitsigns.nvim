local api = vim.api
local DiffBuffers = require('gitsigns.diff_buffers')
local FileTree = require('gitsigns.file_tree')
local util = require('gitsigns.util')

local M = {}

--- Bind q only while a full-file comparison window is current.
--- @param buffers table<integer, integer> Window to backing buffer.
local function bind_backing_quit(buffers)
  local group =
    api.nvim_create_augroup('gitsigns_patch_backing_' .. api.nvim_get_current_tabpage(), {})
  local mapped, restore
  local function enter()
    local win = api.nvim_get_current_win()
    if not restore and buffers[win] == api.nvim_get_current_buf() then
      mapped = win
      restore = util.temporary_normal_mapping('q', function()
        vim.cmd.tabclose({ mods = { hide = true } })
      end, 'Close full file diff')
    end
  end

  local function leave()
    if restore then
      restore()
      mapped, restore = nil, nil
    end
  end

  api.nvim_create_autocmd({ 'WinEnter', 'BufEnter' }, { group = group, callback = enter })

  api.nvim_create_autocmd({ 'WinLeave', 'BufLeave' }, {
    group = group,
    callback = function()
      if api.nvim_get_current_win() == mapped then
        leave()
      end
    end,
  })

  api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = vim.tbl_map(tostring, vim.tbl_keys(buffers)),
    callback = function(args)
      local win = assert(tonumber(args.match)) --[[@as integer]]
      if win == mapped then
        leave()
      end
      buffers[win] = nil
      if not next(buffers) then
        api.nvim_del_augroup_by_id(group)
      end
    end,
  })
  enter()
end

--- Follow a saved patch row through changes in the live backing buffer.
--- @param source Gitsigns.PatchSource
--- @param buf    integer
--- @param lnum   integer
--- @return integer
local function backing_lnum(source, buf, lnum)
  local lines = source.lines
  local live = api.nvim_buf_get_lines(buf, 0, -1, false)
  if not lines or #lines == 0 or vim.deep_equal(lines, live) then
    return lnum
  end

  --- @diagnostic disable-next-line: deprecated
  local diff = vim.text and vim.text.diff or vim.diff

  local changes = diff(
    table.concat(lines, '\n') .. '\n',
    table.concat(live, '\n') .. '\n',
    { result_type = 'indices' }
  ) --[[@as Gitsigns.RawHunk[] ]]

  local offset = 0
  for _, change in ipairs(changes) do
    local first, count, start, replacement = unpack(change)
    if count == 0 then
      if lnum <= first then
        break
      end
    elseif lnum < first then
      break
    elseif lnum < first + count then
      -- A removed line lands on the following line, subject to the buffer bounds.
      return replacement == 0 and start + 1 or start + math.min(lnum - first, replacement - 1)
    end
    offset = offset + replacement - count
  end
  return lnum + offset
end

--- Populate the new tab with the two sides of a native diff.
--- @param row    Gitsigns.PatchViewRow
--- @param file   Gitsigns.PatchFile
--- @param old    integer
--- @param new    integer
--- @param gutter table<string, string | boolean | integer>
local function show_backing_diff(row, file, old, new, gutter)
  local mods = { keepalt = true }
  local right = api.nvim_get_current_win()
  vim.bo.bufhidden = 'wipe'
  vim.cmd.buffer({ args = { tostring(new) }, mods = mods })
  util.open_buf(old, 'diffsplit', { vertical = true, split = 'aboveleft' })
  local left = api.nvim_get_current_win()
  api.nvim_set_current_win(right)
  vim.cmd.diffupdate({ mods = mods })

  for _, win in ipairs({ left, right }) do
    for name, value in pairs(gutter) do
      api.nvim_set_option_value(name, value, { win = win, scope = 'local' })
    end
    -- Start with the whole file visible. Native fold commands can close its context.
    vim.wo[win].foldlevel = 99
  end

  local on_old = row.source == file.old
    or (
      not row.source and (file.new.kind == 'missing' or (file.new.lines and #file.new.lines == 0))
    )
  local win = on_old and left or right
  local source = on_old and file.old or file.new
  local buf = on_old and old or new
  local lnum = backing_lnum(source, buf, row.lnum or source.first_change or 1)
  api.nvim_set_current_win(win)
  local count = api.nvim_buf_line_count(buf)
  api.nvim_win_set_cursor(win, { math.max(1, math.min(lnum, count)), 0 })
  vim.cmd.normal({ 'zz', bang = true })
  bind_backing_quit({ [left] = old, [right] = new })
end

--- @async
--- @param repo     Gitsigns.Repo
--- @param source   Gitsigns.PatchSource
--- @param retained Gitsigns.BufferHandle[]
--- @return integer?
local function retain_backing_buffer(repo, source, retained)
  local ref = DiffBuffers.open(repo, source, { follow_revision = true })
  if ref then
    retained[#retained + 1] = ref
    return ref.buf
  end
end

--- Editable index buffers can reload through BufReadCmd when opened.
--- @param buf integer
--- @return boolean
local function backing_buffer_available(buf)
  return api.nvim_buf_is_loaded(buf)
    or (api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'acwrite')
end

--- @async
--- @param repo   Gitsigns.Repo
--- @param row    Gitsigns.PatchViewRow
--- @param gutter table<string, string | boolean | integer>
function M.open(repo, row, gutter)
  local file = assert(row.file)
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  local lnum = api.nvim_win_get_cursor(win)[1]
  local retained = {} --- @type Gitsigns.BufferHandle[]
  local tab --- @type integer?

  repo:ref()
  local ok, err = pcall(function()
    local old = retain_backing_buffer(repo, file.old, retained)
    local new = old and retain_backing_buffer(repo, file.new, retained)
    if
      old
      and new
      and backing_buffer_available(old)
      and backing_buffer_available(new)
      and api.nvim_get_current_win() == win
      and api.nvim_get_current_buf() == buf
      and api.nvim_win_get_cursor(win)[1] == lnum
    then
      tab = FileTree.open_tab(true)
      show_backing_diff(row, file, old, new, gutter)
    end
  end)
  repo:unref()
  for _, ref in ipairs(retained) do
    ref:release()
  end
  if not ok then
    FileTree.close_failed_tab(tab, win)
    error(err, 0)
  end
end

return M
