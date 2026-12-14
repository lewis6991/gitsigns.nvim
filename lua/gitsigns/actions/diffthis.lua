local async = require('gitsigns.async')
local config = require('gitsigns.config').config
local DiffBuffers = require('gitsigns.diff_buffers')
local Sources = require('gitsigns.diff_sources')
local Status = require('gitsigns.status')
local message = require('gitsigns.message')
local util = require('gitsigns.util')
local Unified = require('gitsigns.unified')
local cache = require('gitsigns.cache').cache
local log = require('gitsigns.debug.log')
local throttle_async = require('gitsigns.debounce').throttle_async
local api = vim.api
local M = {}

--- @class (exact) Gitsigns.IndexBlob
--- @field gitdir string
--- @field path string
--- @field oid string
--- @field lines string[]
--- @field fileencoding string
--- @field fileformat 'unix'|'dos'|'mac'
--- @field bomb boolean
--- @field endofline boolean

--- Decode the Git blob without publishing a revision buffer.
--- @async
--- @param repo Gitsigns.Repo
--- @param oid string
--- @param path string
--- @return Gitsigns.IndexBlob?
function M.read_index_blob(repo, oid, path)
  local text, err = repo:get_file_text(oid, path)
  async.schedule()
  if err then
    message.error('%s', err)
    return
  end

  local scratch = DiffBuffers.hold(api.nvim_create_buf(false, true), true)
  local buf = scratch.buf
  local ok, blob = pcall(function()
    Sources.populate(buf, text)
    local bo = vim.bo[buf]
    return {
      gitdir = repo.gitdir,
      path = path,
      oid = oid,
      lines = api.nvim_buf_get_lines(buf, 0, -1, false),
      fileencoding = bo.fileencoding,
      fileformat = bo.fileformat,
      bomb = bo.bomb,
      endofline = bo.endofline,
    }
  end)
  scratch:release()
  if ok then
    return blob
  end
  message.error('%s', blob --[[@as string]])
end

--- @param buf integer
--- @param blob Gitsigns.IndexBlob
--- @param edits? Gitsigns.RawHunk[] Leave unchanged lines in place when refreshing.
local function write_index_blob(buf, blob, edits)
  local bo = vim.bo[buf]
  bo.modifiable = true
  bo.fileencoding = blob.fileencoding
  bo.fileformat = blob.fileformat
  bo.bomb = blob.bomb
  bo.endofline = blob.endofline
  if edits then
    for i = #edits, 1, -1 do
      local old_start, old_count, new_start, new_count = unpack(edits[i])
      local first = old_count == 0 and old_start or old_start - 1
      local lines = new_count == 0 and {}
        or vim.list_slice(blob.lines, new_start, new_start + new_count - 1)
      api.nvim_buf_set_lines(buf, first, first + old_count, true, lines)
    end
  else
    api.nvim_buf_set_lines(buf, 0, -1, false, blob.lines)
  end
  bo.modifiable = false
  bo.modified = false
end

--- @param blob Gitsigns.IndexBlob
--- @return Gitsigns.BufferHandle?
function M.create_index_preview(blob)
  local buf = api.nvim_create_buf(false, true)
  local bo = vim.bo[buf]
  bo.undolevels = -1
  bo.buftype = 'nowrite'
  bo.bufhidden = 'wipe'
  write_index_blob(buf, blob)
  api.nvim_buf_set_name(buf, ('gitsigns-index://%s//%d:%s'):format(blob.gitdir, buf, blob.path))
  Sources.set_filetype(buf)
  Status.update(buf, { head = blob.oid })
  if api.nvim_buf_is_valid(buf) then
    return DiffBuffers.hold(buf, true)
  end
end

--- @param buf integer
--- @param blob Gitsigns.IndexBlob
function M.update_index_preview(buf, blob)
  local previous = api.nvim_buf_get_lines(buf, 0, -1, false)
  -- Use exact line comparisons even when the user's diff options ignore whitespace.
  --- @diagnostic disable-next-line: deprecated
  local diff = vim.text and vim.text.diff or vim.diff
  local edits = diff(table.concat(previous, '\n') .. '\n', table.concat(blob.lines, '\n') .. '\n', {
    result_type = 'indices',
  }) --[[@as Gitsigns.RawHunk[] ]]
  write_index_blob(buf, blob, edits)
  Status.update(buf, { head = blob.oid })
end

--- @async
--- @param base string?
--- @param opts? Gitsigns.DiffthisOpts
local function diffthis_rev(base, opts)
  local bufnr = api.nvim_get_current_buf()
  local git_obj = assert(cache[bufnr]).git_obj

  local ref = DiffBuffers.revision(git_obj.repo, base, assert(git_obj.relpath), bufnr)
  if not ref then
    return
  end

  local dbuf = ref.buf
  opts = opts or {}

  local cwin = api.nvim_get_current_win()

  local ok, err = pcall(function()
    if opts.unified then
      Unified.show(cwin, dbuf)
    else
      util.open_buf(dbuf, 'diffsplit', {
        vertical = opts.vertical,
        split = opts.split or config.diffthis.split,
      })
    end
  end)
  ref:release()
  if not ok then
    error(err, 0)
  end
  if opts.unified then
    return
  end
  api.nvim_set_current_win(cwin)

  -- Reset 'diff' option for the current window if the diff buffer is hidden
  api.nvim_create_autocmd('BufHidden', {
    buffer = dbuf,
    callback = function()
      if not api.nvim_win_is_valid(cwin) then
        return
      end
      local tabpage = api.nvim_win_get_tabpage(cwin)

      local disable_cwin_diff = true
      for _, w in ipairs(api.nvim_tabpage_list_wins(tabpage)) do
        if w ~= cwin and vim.wo[w].diff then
          -- If there is another diff window open, don't disable diff
          disable_cwin_diff = false
          break
        end
      end

      if disable_cwin_diff then
        vim.wo[cwin].diff = false
      end
    end,
  })
end

--- @async
--- @param base string?
--- @param opts Gitsigns.DiffthisOpts
function M.diffthis(base, opts)
  if Unified.get_view() then
    Unified.close(api.nvim_get_current_win())
    if opts.unified then
      return
    end
  end
  if vim.wo.diff then
    log.dprint('diff is disabled')
    return
  end

  local bufnr = api.nvim_get_current_buf()
  local bcache = cache[bufnr]
  if not bcache then
    log.dprintf('buffer %d is not attached', bufnr)
    return
  end

  if not base and bcache.git_obj.has_conflicts then
    -- A unified view has two sides; preserve the three-way conflict view.
    opts.unified = false
    diffthis_rev(':2', opts)
    opts.split = 'belowright'
    diffthis_rev(':3', opts)
  else
    diffthis_rev(base, opts)
  end
end

--- @class (exact) Gitsigns.ShowFileOpts : Gitsigns.ShowOpts
--- @field bufnr? integer Source buffer. Defaults to the current buffer.
--- @field path? string File path relative to the repository root.

--- @async
--- @param ref string?
--- @param opts? Gitsigns.ShowFileOpts
--- @return boolean did_attach
function M.show(ref, opts)
  opts = opts or {}
  local bufnr = opts.bufnr or api.nvim_get_current_buf()

  if not cache[bufnr] then
    print('Error: Buffer is not attached.')
    return false
  end

  local git_obj = cache[bufnr].git_obj
  local handle =
    DiffBuffers.revision(git_obj.repo, ref, opts.path or assert(git_obj.relpath), bufnr)
  if not handle then
    log.dprint('No bufname for revision ' .. tostring(ref))
    return false
  end

  local bufname = api.nvim_buf_get_name(handle.buf)
  log.dprint('bufname ' .. bufname)
  local ok, err = pcall(util.open_buf, handle.buf, opts.open or 'edit')
  handle:release()
  if not ok then
    error(err, 0)
  end

  -- Wait for the buffer to attach in case the user passes a callback that
  -- requires the buffer to be attached.
  local sbufnr = api.nvim_get_current_buf()

  local attached = vim.wait(2000, function()
    return cache[sbufnr] ~= nil
  end)

  if not attached then
    log.eprintf("Show buffer '%s' did not attach", bufname)
    return false
  end
  return true
end

--- @async
--- @param bufnr integer
--- @return boolean
local function should_reload(bufnr)
  if not vim.bo[bufnr].modified then
    return true
  end
  local response --- @type string?
  while not vim.tbl_contains({ 'O', 'L' }, response) do
    response = async.await(2, vim.ui.input, {
      prompt = 'Warning: The git index has changed and the buffer was changed as well. [O]K, (L)oad File:',
    })
  end
  return response == 'L'
end

--- @param name string
--- @return boolean
local function is_fugitive_diff_window(name)
  return vim.startswith(name, 'fugitive://')
    and vim.fn.exists('*FugitiveParse') == 1
    and vim.fn.FugitiveParse(name)[1] ~= ':'
end

--- This function needs to be throttled as there is a call to vim.ui.input
--- @param bufnr integer
M.update = throttle_async({ hash = 1, schedule = true }, function(bufnr)
  if not vim.wo.diff and not Unified.is_active(bufnr) then
    return
  end
  -- Note this will be the bufname for the currently set base
  -- which are the only ones we want to update
  local bufname = assert(cache[bufnr]):get_rev_bufname()

  -- Unified views retain their comparison buffer without displaying it.
  for _, b in ipairs(api.nvim_list_bufs()) do
    if
      api.nvim_buf_is_loaded(b) and (#vim.fn.win_findbuf(b) > 0 or Unified.is_active(bufnr, b))
    then
      local bname = api.nvim_buf_get_name(b)
      if bname == bufname or is_fugitive_diff_window(bname) then
        if should_reload(b) then
          api.nvim_buf_call(b, function()
            vim.cmd.doautocmd('BufReadCmd')
            if vim.wo.diff then
              vim.cmd.diffupdate()
            end
          end)
        end
      end
    end
  end
end)

return M
