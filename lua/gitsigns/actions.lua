local async = require('gitsigns.async')
local Hunks = require('gitsigns.hunks')
local manager = require('gitsigns.manager')
local message = require('gitsigns.message')
local util = require('gitsigns.util')

local config = require('gitsigns.config').config
local mk_repeatable = require('gitsigns.repeat').mk_repeatable
local cache = require('gitsigns.cache').cache

local api = vim.api
local current_buf = api.nvim_get_current_buf

local tointeger = util.tointeger
local validate = vim.validate

--- @class gitsigns.actions
local M = {}

--- @class Gitsigns.CmdParams.Smods
--- @field vertical boolean
--- @field split 'aboveleft'|'belowright'|'topleft'|'botright'

--- @class Gitsigns.CmdArgs
--- @field unified? boolean
--- @field vertical? boolean
--- @field split? 'aboveleft'|'belowright'|'topleft'|'botright'
--- @field global? boolean
--- @field trigger? string
--- @field force? boolean
--- @field bufnr? integer
--- @field direction? ('first'|'last'|'next'|'prev')
--- @field revision? string
--- @field open? boolean|('edit'|'split'|'vsplit'|'tabnew')
--- @field target? (0|integer|'attached'|'all'|'unstaged'|'staged')
--- @field nr? (0|integer)
--- @field [integer] any

--- @class Gitsigns.CmdParams : vim.api.keyset.create_user_command.command_args
--- @field smods Gitsigns.CmdParams.Smods

--- @class (exact) Gitsigns.AttachOpts
--- @inlinedoc
--- @field bufnr? integer Buffer number. Defaults to current buffer.
--- @field ctx? Gitsigns.GitContext Git context for git-object buffers.
--- @field trigger? string Attach source used for logging and manual-attach checks.
--- @field force? boolean Bypass auto-attach filters for this attach attempt.

--- @class (exact) Gitsigns.HunkOpts
--- Operate on/select all contiguous hunks. Only useful if 'diff_opts'
--- contains `linematch`. Defaults to `true`.
--- @field greedy? boolean

--- @class (exact) Gitsigns.SetqflistOpts
--- @field use_location_list? boolean Populate the location list instead of the quickfix list.
--- @field nr? integer Window number or ID when using location list. Defaults to `0`.
--- @field open? boolean Open the quickfix/location list viewer. Defaults to `true`.

--- @alias Gitsigns.DiffMode 'none'|'split'|'unified'

--- @class (exact) Gitsigns.DiffPanelOpts
--- @inlinedoc
--- @field diff? Gitsigns.DiffMode Layout. Default: `'split'`, or `'unified'` with `patch`.
--- @field unified? boolean Alias for `diff = 'unified'` when `diff` is omitted.
--- @field commit? boolean Compare a commit (default: `HEAD`) with its first parent.
--- @field patch? boolean Open the continuous patch view.

--- @class (exact) Gitsigns.ShowOpts
--- @inlinedoc
--- @field open? 'edit'|'split'|'vsplit'|'tabnew' How to open the buffer. Defaults to `'edit'`.

--- Variations of functions from M which are used for the Gitsigns command
--- @type table<string,fun(args: Gitsigns.CmdArgs, params: Gitsigns.CmdParams)>
local C = {}

--- @class Gitsigns.CmdMeta
--- @field generated_completion? boolean
--- @field raw_args? boolean
--- @field complete? fun(arglead: string, line: string): string[]

local C_meta = {} --- @type table<string, Gitsigns.CmdMeta>

--- @generic T, R
--- @param callback? fun(err?: string)
--- @param func async fun(...:T...): R... # The async function to wrap
--- @return Gitsigns.async.Task<R>
local function async_run(callback, func, ...)
  assert(type(func) == 'function')

  local task = async.run(func, ...)

  if callback and type(callback) == 'function' then
    task:await(callback)
  else
    task:raise_on_error()
  end

  return task
end

--- Detach Gitsigns from all buffers it is attached to.
function M.detach_all()
  require('gitsigns.attach').detach_all()
end

--- Detach Gitsigns from the buffer {bufnr}. If {bufnr} is not
--- provided then the current buffer is used.
---
--- @param bufnr integer Buffer number
function M.detach(bufnr)
  require('gitsigns.attach').detach(bufnr)
end

--- @param opts_or_bufnr? Gitsigns.AttachOpts|integer
--- @param callback_or_ctx? fun(err?: string)|Gitsigns.GitContext
--- @param legacy_trigger? string?
--- @param legacy_callback? fun(err?: string)
--- @return Gitsigns.AttachOpts?
--- @return fun(err?: string)?
local function normalize_attach_call_args(
  opts_or_bufnr,
  callback_or_ctx,
  legacy_trigger,
  legacy_callback
)
  if
    type(opts_or_bufnr) == 'table'
    or type(callback_or_ctx) == 'function'
    or (opts_or_bufnr == nil and callback_or_ctx == nil)
  then
    validate('opts', opts_or_bufnr, 'table', true)
    validate('callback', callback_or_ctx, 'function', true)

    --- @cast opts_or_bufnr Gitsigns.AttachOpts?
    --- @cast callback_or_ctx fun(err?: string)?
    return opts_or_bufnr, callback_or_ctx
  else
    validate('bufnr', opts_or_bufnr, 'number', true)
    validate('ctx', callback_or_ctx, 'table', true)
    validate('trigger', legacy_trigger, 'string', true)
    validate('callback', legacy_callback, 'function', true)

    --- @type Gitsigns.AttachOpts
    local attach_opts = {
      bufnr = opts_or_bufnr,
      ctx = type(callback_or_ctx) == 'table' and callback_or_ctx or nil,
      trigger = legacy_trigger,
    }

    return attach_opts, legacy_callback
  end
end

--- Attach Gitsigns to the buffer.
---
--- Attributes:
--- - {async}
---
--- @param opts Gitsigns.AttachOpts? Attach options.
--- @param callback? fun(err?: string)
function M.attach(opts, callback, ...)
  local attach_opts, actual_callback = normalize_attach_call_args(opts, callback, ...)
  async_run(actual_callback, require('gitsigns.attach').attach, attach_opts)
end

function C.attach(args)
  M.attach({
    trigger = args.trigger or 'command',
    force = args.force,
    bufnr = tointeger(args[1]) or args.bufnr,
  })
end

--- Toggle [[gitsigns-config-signbooleancolumn]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
--- @return boolean : Current value of [[gitsigns-config-signcolumn]]
function M.toggle_signs(value)
  if value ~= nil then
    config.signcolumn = value
  else
    config.signcolumn = not config.signcolumn
  end
  return config.signcolumn
end

--- Toggle [[gitsigns-config-numhl]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
---
--- @return boolean : Current value of [[gitsigns-config-numhl]]
function M.toggle_numhl(value)
  if value ~= nil then
    config.numhl = value
  else
    config.numhl = not config.numhl
  end
  return config.numhl
end

--- Toggle [[gitsigns-config-linehl]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
--- @return boolean : Current value of [[gitsigns-config-linehl]]
M.toggle_linehl = function(value)
  if value ~= nil then
    config.linehl = value
  else
    config.linehl = not config.linehl
  end
  return config.linehl
end

--- Toggle [[gitsigns-config-word_diff]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
--- @return boolean : Current value of [[gitsigns-config-word_diff]]
function M.toggle_word_diff(value)
  if value ~= nil then
    config.word_diff = value
  else
    config.word_diff = not config.word_diff
  end
  -- Don't use refresh() to avoid flicker
  api.nvim__redraw({ buf = 0, range = { vim.fn.line('w0') - 1, vim.fn.line('w$') } })
  return config.word_diff
end

--- Toggle [[gitsigns-config-current_line_blame]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
--- @return boolean : Current value of [[gitsigns-config-current_line_blame]]
function M.toggle_current_line_blame(value)
  if value ~= nil then
    config.current_line_blame = value
  else
    config.current_line_blame = not config.current_line_blame
  end
  return config.current_line_blame
end

--- @deprecated Use [[gitsigns.preview_hunk_inline()]]
--- Toggle [[gitsigns-config-show_deleted]]
---
--- @param value boolean|nil Value to set toggle. If `nil`
---     the toggle value is inverted.
--- @return boolean : Current value of [[gitsigns-config-show_deleted]]
function M.toggle_deleted(value)
  if value ~= nil then
    config.show_deleted = value
  else
    config.show_deleted = not config.show_deleted
  end
  return config.show_deleted
end

--- @async
--- @param bufnr integer
local function update_diff(bufnr)
  local bcache = cache[bufnr]
  if not bcache or not bcache:schedule() then
    return
  end
  if vim.wo.diff or require('gitsigns.unified').is_active(bufnr) then
    require('gitsigns.actions.diffthis').update(bufnr)
  end
end

--- @async
--- @param bufnr integer
local function update(bufnr)
  if not cache[bufnr] then
    return
  end
  manager.update(bufnr)
  update_diff(bufnr)
end

--- @param params Gitsigns.CmdParams
--- @return [integer, integer]? range Range of lines to operate on.
local function get_range(params)
  local range --- @type [integer, integer]?
  if params.range > 0 then
    range = { params.line1, params.line2 }
  end
  return range
end

--- Stage the hunk under the cursor, or unstage it if it is already staged.
--- Pass {range} to operate on selected lines, including part of a hunk.
---
--- In a working-tree patch (see [[gitsigns.diff()]]), keep the range within one
--- file's Staged or Unstaged section. When a hunk replaces lines, selecting
--- either side of a replacement selects the matching pair.
--- At the cursor, greedy staging groups contiguous changes split by `linematch`.
---
--- Attributes:
--- - {async}
---
--- @param range [integer, integer]? List-like table of two integers making
---   up the line range from which you want to stage the hunks.
---   If running via command line, then this is taken from the
---   command modifiers.
--- @param opts Gitsigns.HunkOpts? Additional options.
--- @param callback? fun(err?: string)
function M.stage_hunk(range, opts, callback)
  --- @cast range [integer, integer]?

  opts = opts or {}
  local bufnr = current_buf()
  local bcache = cache[bufnr]
  if not bcache then
    if vim.bo[bufnr].filetype == 'gitsigns-patch' then
      local patch = require('gitsigns.actions.diff_patch')
      async_run(
        callback,
        patch.stage_hunk,
        bufnr,
        api.nvim_win_get_cursor(0)[1],
        range,
        opts.greedy ~= false
      )
    end
    return
  end

  async_run(callback, function()
    local tick = api.nvim_buf_get_changedtick(bufnr)
    local hunk, prepare_err = bcache:get_hunk(range, opts.greedy ~= false, false)
    local invert = hunk == nil
    if invert and not prepare_err then
      hunk, prepare_err = bcache:get_hunk(range, opts.greedy ~= false, true)
    end
    if prepare_err then
      message.error('%s. Retry staging.', prepare_err)
      return
    end

    if not hunk then
      api.nvim_echo({ { 'No hunk to stage', 'WarningMsg' } }, false, {})
      return
    end

    -- Hunk preparation can yield and then read buffer lines again.
    if not api.nvim_buf_is_valid(bufnr) or api.nvim_buf_get_changedtick(bufnr) ~= tick then
      message.error('Buffer changed while preparing hunks; retry staging')
      return
    end

    local err = manager.stage_hunks(bcache, { hunk }, invert)
    if err then
      message.error('%s', err)
      return
    end
    update_diff(bufnr)
  end)
end

M.stage_hunk = mk_repeatable(M.stage_hunk)

C.stage_hunk = function(_, params)
  M.stage_hunk(get_range(params))
end
C_meta.stage_hunk = { generated_completion = false }

--- @param bufnr integer
--- @param hunk Gitsigns.Hunk.Hunk
--- @param fileformat 'unix'|'dos' Line endings in the comparison text.
local function reset_hunk(bufnr, hunk, fileformat)
  local lstart, lend --- @type integer, integer
  if hunk.type == 'delete' then
    lstart = hunk.added.start
    lend = hunk.added.start
  else
    lstart = hunk.added.start - 1
    lend = hunk.added.start - 1 + hunk.added.count
  end

  if hunk.removed.no_nl_at_eof ~= hunk.added.no_nl_at_eof then
    local no_eol = hunk.added.no_nl_at_eof or false
    vim.bo[bufnr].endofline = no_eol
    vim.bo[bufnr].fixendofline = no_eol
  end

  local lines = hunk.removed.lines
  if fileformat == 'dos' then
    lines = util.strip_cr(lines, hunk.removed.no_nl_at_eof)
  end
  api.nvim_buf_set_lines(bufnr, lstart, lend, false, lines)
end

--- Reset the lines of the hunk at the cursor position, or all
--- lines in the given range. If {range} is provided, all lines in
--- the given range are reset. This supports partial-hunks,
--- meaning if a range only includes a portion of a particular
--- hunk, only the lines within the range will be reset.
---
--- @param range [integer, integer]? List-like table of two integers making
---   up the line range from which you want to reset the hunks.
---   If running via command line, then this is taken from the
---   command modifiers.
--- @param opts Gitsigns.HunkOpts? Additional options.
--- @param callback? fun(err?: string)
function M.reset_hunk(range, opts, callback)
  --- @cast range [integer, integer]?

  async_run(callback, function()
    opts = opts or {}
    local bufnr = current_buf()
    local bcache = cache[bufnr]
    if not bcache then
      return
    end

    local hunk = bcache:get_hunk(range, opts.greedy ~= false, false)

    if not hunk then
      api.nvim_echo({ { 'No hunk to reset', 'WarningMsg' } }, false, {})
      return
    end

    reset_hunk(bufnr, hunk, bcache:compare_fileformat())
  end)
end

M.reset_hunk = mk_repeatable(M.reset_hunk)

function C.reset_hunk(_, params)
  M.reset_hunk(get_range(params))
end
C_meta.reset_hunk = { generated_completion = false }

--- Reset the lines of all hunks in the buffer.
function M.reset_buffer()
  local bufnr = current_buf()
  local bcache = cache[bufnr]
  if not bcache then
    return
  end

  local hunks = bcache.hunks
  if not hunks or #hunks == 0 then
    api.nvim_echo({ { 'No unstaged changes in the buffer to reset', 'WarningMsg' } }, false, {})
    return
  end

  -- Restoring a hunk can change buffer text detection; the stored text stays the same.
  local fileformat = bcache:compare_fileformat()
  for i = #hunks, 1, -1 do
    reset_hunk(bufnr, hunks[i] --[[@as Gitsigns.Hunk.Hunk]], fileformat)
  end
end

--- @deprecated use [[gitsigns.stage_hunk()]] on staged signs
--- Undo the last call of stage_hunk().
---
--- Note: only the calls to stage_hunk() performed in the current
--- session can be undone.
---
--- Attributes:
--- - {async}
---
--- @param callback? fun(err?: string)
function M.undo_stage_hunk(callback)
  async_run(callback, function()
    local bufnr = current_buf()
    local bcache = cache[bufnr]
    if not bcache then
      return
    end

    bcache.git_obj:lock(function()
      local hunk = bcache.staged_diffs[#bcache.staged_diffs]
      if not hunk then
        print('No hunks to undo')
        return
      end

      if bcache.compare_filter or bcache.compare_filter_head then
        message.error('Unstaging hunks is not supported for files with Git filters')
        return
      end

      local err = bcache.git_obj:stage_hunks({ hunk }, true)
      if err then
        message.error('%s', err)
        return
      end
      table.remove(bcache.staged_diffs)
    end)

    bcache:invalidate(true)
    update(bufnr)
  end)
end

--- Stage all unstaged hunks for the current file. In a working-tree patch,
--- this is the file under the cursor in either section. See [[gitsigns.diff()]].
---
--- Attributes:
--- - {async}
---
--- @param callback? fun(err?: string)
function M.stage_buffer(callback)
  async_run(callback, function()
    local bufnr = current_buf()
    local bcache = cache[bufnr]
    if not bcache then
      if vim.bo[bufnr].filetype == 'gitsigns-patch' then
        require('gitsigns.actions.diff_patch').stage_buffer(bufnr, api.nvim_win_get_cursor(0)[1])
      end
      return
    end

    local ready, err = bcache:wait_for_hunks()
    if not ready then
      message.error('%s', assert(err))
      return
    end

    local hunks = bcache.hunks
    if not hunks or #hunks == 0 then
      print('No unstaged changes in file to stage')
      return
    end

    err = manager.stage_hunks(bcache, hunks)

    if err then
      message.error('%s', err)
      return
    end
    update_diff(bufnr)
  end)
end

--- Unstage all hunks for current buffer in the index. Note:
--- Unlike [[gitsigns.undo_stage_hunk()]] this doesn't simply undo
--- stages, this runs an `git reset` on current buffers file.
---
--- Attributes:
--- - {async}
---
--- @param callback? fun(err?: string)
function M.reset_buffer_index(callback)
  async_run(callback, function()
    local bufnr = current_buf()
    local bcache = cache[bufnr]
    if not bcache then
      return
    end

    bcache.git_obj:lock(function()
      -- `bcache.staged_diffs` won't contain staged changes outside of current
      -- neovim session so signs added from this unstage won't be complete They will
      -- however be fixed by gitdir watcher and properly updated We should implement
      -- some sort of initial population from git diff, after that this function can
      -- be improved to check if any staged hunks exists and it can undo changes
      -- using git apply line by line instead of resetting whole file
      bcache.staged_diffs = {}

      bcache.git_obj:unstage_file()
    end)

    bcache:invalidate(true)
    update(bufnr)
  end)
end

--- Jump to hunk in the current buffer. If a hunk preview
--- (popup or inline) was previously opened, it will be re-opened
--- at the next hunk.
---
--- Attributes:
--- - {async}
---
--- @param direction ('first'|'last'|'next'|'prev')
--- @param opts Partial<Gitsigns.NavOpts>? Configuration options.
--- @param callback? fun(err?: string)
function M.nav_hunk(direction, opts, callback)
  async_run(callback, function()
    require('gitsigns.actions.nav').nav_hunk(direction, opts)
  end)
end

function C.nav_hunk(args, _)
  --- @diagnostic disable-next-line: param-type-mismatch
  M.nav_hunk(args[1] or args.direction, args)
end

--- @deprecated use [[gitsigns.nav_hunk()]]
--- Jump to the next hunk in the current buffer. If a hunk preview
--- (popup or inline) was previously opened, it will be re-opened
--- at the next hunk.
---
--- See [[gitsigns.nav_hunk()]].
---
--- Attributes:
--- - {async}
--- @param opts Partial<Gitsigns.NavOpts>? Configuration options.
--- @param callback? fun(err?: string)
function M.next_hunk(opts, callback)
  async_run(callback, function()
    require('gitsigns.actions.nav').nav_hunk('next', opts)
  end)
end

function C.next_hunk(args, _)
  --- @diagnostic disable-next-line: param-type-mismatch
  M.nav_hunk('next', args)
end

--- @deprecated use [[gitsigns.nav_hunk()]]
--- Jump to the previous hunk in the current buffer. If a hunk preview
--- (popup or inline) was previously opened, it will be re-opened
--- at the previous hunk.
---
--- See [[gitsigns.nav_hunk()]].
---
--- Attributes:
--- - {async}
--- @param opts Partial<Gitsigns.NavOpts>? Configuration options.
--- @param callback? fun(err?: string)
function M.prev_hunk(opts, callback)
  async_run(callback, function()
    require('gitsigns.actions.nav').nav_hunk('prev', opts)
  end)
end

function C.prev_hunk(args, _)
  --- @diagnostic disable-next-line: param-type-mismatch
  M.nav_hunk('prev', args)
end

--- Preview the hunk at the cursor position in a floating
--- window. If the preview is already open, calling this
--- will cause the window to get focus.
function M.preview_hunk()
  require('gitsigns.actions.preview').preview_hunk()
end

--- Preview the hunk at the cursor position inline in the buffer.
--- @param callback? fun(err?: string)
function M.preview_hunk_inline(callback)
  async_run(callback, function()
    require('gitsigns.actions.preview').preview_hunk_inline()
  end)
end

--- Select the hunk under the cursor.
---
--- @param opts Gitsigns.HunkOpts? Additional options.
function M.select_hunk(opts)
  local bufnr = current_buf()
  local bcache = cache[bufnr]
  if not bcache then
    return
  end

  opts = opts or {}

  local hunk --- @type Gitsigns.Hunk.Hunk?
  async
    .run(function()
      hunk = bcache:get_hunk(nil, opts.greedy ~= false)
    end)
    :wait()

  if not hunk then
    return
  end

  if vim.fn.mode():find('v') ~= nil then
    vim.cmd('normal! ' .. hunk.added.start .. 'GoV' .. hunk.vend .. 'G')
  else
    vim.cmd('normal! ' .. hunk.added.start .. 'GV' .. hunk.vend .. 'G')
  end
end

--- Get hunk array for specified buffer.
---
--- @param bufnr integer Buffer number, if not provided (or 0)
---             will use current buffer.
--- @return table? : Array of hunk objects.
---   Each hunk object has keys:
---   - `"type"`: String with possible values: "add", "change",
---     "delete"
---   - `"head"`: Header that appears in the unified diff
---     output.
---   - `"lines"`: Line contents of the hunks prefixed with
---     either `"-"` or `"+"`.
---   - `"removed"`: Sub-table with fields:
---     - `"start"`: Line number (1-based)
---     - `"count"`: Line count
---   - `"added"`: Sub-table with fields:
---     - `"start"`: Line number (1-based)
---     - `"count"`: Line count
M.get_hunks = function(bufnr)
  if (bufnr or 0) == 0 then
    bufnr = current_buf()
  end
  local bcache = cache[bufnr]
  if not bcache then
    return
  end
  local ret = {} --- @type Gitsigns.Hunk.Hunk_Public[]
  if not bcache.hunks or #bcache.hunks == 0 then
    return ret
  end

  local removed_fileformat = bcache:compare_fileformat()
  local _, added_fileformat = bcache:buffer_lines()

  -- TODO(lewis6991): allow this to accept a greedy option
  for _, h in ipairs(bcache.hunks) do
    ret[#ret + 1] = {
      head = h.head,
      lines = Hunks.patch_lines(h, removed_fileformat, added_fileformat),
      type = h.type,
      added = h.added,
      removed = h.removed,
    }
  end
  return ret
end

--- Run git blame on the current line and show the results in a
--- floating window. If already open, calling this will cause the
--- window to get focus.
---
--- Attributes:
--- - {async}
---
--- @param opts Gitsigns.LineBlameOpts? Additional options.
--- @param callback? fun(err?: string)
function M.blame_line(opts, callback)
  --- @cast opts Gitsigns.LineBlameOpts?
  async_run(callback, require('gitsigns.actions.blame_line'), opts)
end

C.blame_line = function(args, _)
  --- @diagnostic disable-next-line: param-type-mismatch
  M.blame_line(args)
end

--- Run git-blame on the current file and open the results
--- in a scroll-bound vertical split.
---
--- Mappings:
---   <CR> is mapped to open a menu with the other mappings
---        Note: <Alt> must be held to activate the mappings whilst the menu is
---        open.
---   s   [Show commit] in a vertical split.
---   S   [Show commit] in a new tab.
---   r   [Reblame at commit]
---   D   [Diff commit] in a file panel.
---
--- Attributes:
--- - {async}
---
--- @param opts Gitsigns.BlameOpts? Additional options.
--- @param callback? fun(err?: string)
function M.blame(opts, callback)
  async_run(callback, require('gitsigns.actions.blame').blame, opts)
end

C.blame = function(args, _)
  --- @diagnostic disable-next-line: param-type-mismatch
  M.blame(args)
end

--- @async
--- @param bcache Gitsigns.CacheEntry
--- @param base string?
--- @return string? err
local function update_buf_base(bcache, base)
  local file_mode = base == 'FILE'
  if not file_mode then
    local err = bcache.git_obj:change_revision(base)
    if err then
      return err
    end
  end
  bcache.file_mode = file_mode
  bcache:invalidate(true)
  update(bcache.bufnr)
end

--- Change the base revision to diff against. If {base} is not
--- given, then the original base is used. If {global} is given
--- and true, then change the base revision of all buffers,
--- including any new buffers.
---
--- Attributes:
--- - {async}
---
--- Examples:
--- ```lua
---   -- Change base to 1 commit behind head
---   require('gitsigns').change_base('HEAD~1')
---   -- :Gitsigns change_base HEAD~1
---
---   -- Also works using the Gitsigns command
---   :Gitsigns change_base HEAD~1
---
---   -- Other variations
---   require('gitsigns').change_base('~1')
---   -- :Gitsigns change_base ~1
---   require('gitsigns').change_base('~')
---   -- :Gitsigns change_base ~
---   require('gitsigns').change_base('^')
---   -- :Gitsigns change_base ^
---
---   -- Commits work too
---   require('gitsigns').change_base('92eb3dd')
---   -- :Gitsigns change_base 92eb3dd
---
---   -- Revert to original base
---   require('gitsigns').change_base()
---   -- :Gitsigns change_base
--- ```
---
--- For a more complete list of ways to specify bases, see
--- [[gitsigns-revision]].
---
--- @param base (string|'FILE')? The object/revision to diff against.
--- @param global boolean? Change the base of all buffers.
--- @param callback? fun(err?: string)
function M.change_base(base, global, callback)
  async_run(callback, function()
    base = util.norm_base(base)

    if global then
      for _, bcache in pairs(cache) do
        local err = update_buf_base(bcache, base)
        if err then
          error(err)
        end
      end
      config.base = base
    else
      local bufnr = current_buf()
      local bcache = cache[bufnr]
      if not bcache then
        return
      end

      local err = update_buf_base(bcache, base)
      if err then
        error(err)
      end
    end
  end)
end

C.change_base = function(args, _)
  M.change_base(args[1], (args[2] or args.global))
end

--- Reset the base revision to diff against back to the
--- index.
---
--- Alias for `change_base(nil, {global})` .
--- @param global boolean? Change the base of all buffers.
M.reset_base = function(global)
  M.change_base(nil, global)
end

C.reset_base = function(args, _)
  M.change_base(nil, (args[1] or args.global))
end

--- Perform a [[vimdiff]] on the given file with {base} if it is
--- given, or with the currently set base (index by default).
---
--- If {base} is the index, then the opened buffer is editable and
--- any written changes will update the index accordingly.
---
--- With `unified = true`, show deleted lines inline in the current window.
--- Repeat the command to close the view. Use [[gitsigns.nav_hunk()]] to navigate
--- its changes. Staging and reset actions retain their normal comparison base.
--- Unmerged files continue to use the three-way split view unless a base is given.
---
--- Examples:
--- ```lua
---   -- Diff against the index
---   require('gitsigns').diffthis()
---   -- :Gitsigns diffthis
---
---   -- Diff against the last commit
---   require('gitsigns').diffthis('~1')
---   -- :Gitsigns diffthis ~1
---
---   -- Show deleted lines inline in the current window. Repeat to close.
---   require('gitsigns').diffthis(nil, { unified = true })
---   -- :Gitsigns diffthis unified=true
--- ```
---
--- For a more complete list of ways to specify bases, see
--- [[gitsigns-revision]].
---
--- Attributes:
--- - {async}
---
--- @param base (string|'FILE')? Revision to diff against. Defaults to index.
--- @param opts Gitsigns.DiffthisOpts? Additional options.
--- @param callback? fun(err?: string)
function M.diffthis(base, opts, callback)
  --- @cast opts Gitsigns.DiffthisOpts
  -- TODO(lewis6991): can't pass numbers as strings from the command line
  if base ~= nil then
    base = tostring(base)
  end
  opts = opts or {}
  if opts.vertical == nil then
    opts.vertical = config.diff_opts.vertical
  end
  if opts.unified == nil then
    opts.unified = config.diffthis.unified
  end
  async_run(callback, require('gitsigns.actions.diffthis').diffthis, base, opts)
end

function C.diffthis(args, params)
  -- TODO(lewis6991): validate these
  local opts = {
    vertical = config.diff_opts.vertical,
    split = args.split,
    unified = args.unified,
  }

  if args.vertical ~= nil then
    opts.vertical = args.vertical
  end

  if params.smods then
    if params.smods.split ~= '' and opts.split == nil then
      opts.split = params.smods.split
    end
    if opts.vertical == nil then
      opts.vertical = params.smods.vertical
    end
  end

  M.diffthis(args[1], opts)
end

-- C.test = function(pos_args: {any}, named_args: {string:any}, params: api.UserCmdParams)
--    print('POS ARGS:', vim.inspect(pos_args))
--    print('NAMED ARGS:', vim.inspect(named_args))
--    print('PARAMS:', vim.inspect(params))
-- end

--- Show a commit, including its message and patch, in a buffer.
--- Use `<revision>:<path>` to show a file at that revision. Paths are relative
--- to the repository root; `%` means the current buffer's file.
--- Use `:%` for the editable index version of the current file.
---
--- ```text
---   :Gitsigns show HEAD
---   :Gitsigns show HEAD --open=tabnew
---   :Gitsigns show HEAD~1:%
---   :Gitsigns show :%
--- ```
---
--- Use [[gitsigns.diff()]] with `--commit` to review a commit in the diff panel.
---
--- @param revision string? (default: 'HEAD')
--- @param opts Gitsigns.ShowOpts? Display options.
--- @param callback? fun(err?: string)
function M.show(revision, opts, callback)
  revision = revision or 'HEAD'
  local base, path = revision:match('^(:[0-3]):(.+)$')
  if not base then
    base, path = revision:match('^([^:]*):(.+)$')
  end
  if path and not (base == '' and vim.startswith(path, '/')) then
    async_run(
      callback,
      require('gitsigns.actions.diffthis').show,
      base == '' and ':0' or base,
      { path = path ~= '%' and path or nil, open = opts and opts.open }
    )
  else
    async_run(
      callback,
      require('gitsigns.actions.show_commit').show_commit,
      revision,
      opts and opts.open or 'edit'
    )
  end
end

--- @param args string[]
function C.show(args)
  local opts = {} --- @type Gitsigns.ShowOpts
  local i = 1
  while args[i] do
    local open = args[i]:match('^%-%-open=(.*)$')
    if open then
      --- @cast open 'edit'|'split'|'vsplit'|'tabnew'
      opts.open = open
      table.remove(args, i)
    else
      i = i + 1
    end
  end
  M.show(args[1], opts)
end

C_meta.show = { raw_args = true }

--- Review changes in a file tree with a preview beside it. The panel
--- reuses an empty startup window or opens in a new tab.
---
--- Comparisons ~
---
--- ```text
---   :Gitsigns diff          Review staged and unstaged changes.
---   :Gitsigns diff REV      Compare REV with the working tree.
---   :Gitsigns diff A..B     Compare A with B.
---   :Gitsigns diff A...B    Compare the merge base of A and B with B.
--- ```
---
--- `--commit [REV]` compares a commit with its first parent, or the empty
--- tree for a root commit. It defaults to `HEAD`. Press `<CR>` on the SHA or
--- summary in the per-file panel to open the message and `q` to close it. Use
--- [[gitsigns.show()]] for the full commit and patch.
---
--- File filters ~
---
--- ```text
---   :Gitsigns diff -- lua/ doc/
---   :Gitsigns diff HEAD lua/gitsigns.lua
---   :Gitsigns diff main..HEAD *.lua
--- ```
---
--- Pass Git pathspecs after the revision. Use `--` to omit the revision or
--- end option parsing before paths. Paths are relative to the current
--- directory when inside the repository, or to the repository root otherwise.
--- Escape spaces with backslashes (see [[<f-args>]]).
---
--- Layouts ~
---
--- ```text
---   --diff=split      Show both sides in splits (default).
---   --diff=unified    Show deleted lines inline.
---   --diff=none       Show the file with its usual Gitsigns signs and base.
--- ```
---
--- Layout options can go before or after the revision. In Lua, set the
--- `diff` option to the layout name. `--unified` and `{ unified = true }`
--- also select the unified layout.
---
--- Patch view ~
---
--- Use `--patch` to append all file diffs into a single buffer, similar to the
--- output of `git diff` or tools such as `delta`. By default, the patch shows
--- unstaged changes first. Partially staged files appear in both sections.
---
--- In a working-tree patch, use [[gitsigns.stage_hunk()]] and
--- [[gitsigns.stage_buffer()]] to stage changes and update their signs in
--- place. With [[gitsigns-config-watch_gitdir]] enabled, Gitsigns watches
--- external Git index changes and updates the signs for matching hunks.
--- The patch buffer is a snapshot. Refresh it manually with `R` to update
--- its contents and file sections from the latest saved files and index.
---
--- - `--diff=unified` / `--diff=split`: layout (default: unified).
--- - `]f` / `[f`: next / previous file.
--- - `]c` / `[c`: next / previous hunk, including staged changes.
--- - `za` on a file header: toggle its fold.
--- - `<CR>` in the sidebar: jump to the file; `<S-CR>` keeps sidebar focus.
--- - `<CR>` on a header or code line: open the full file diff in a new tab.
--- - Press `R` in the patch or sidebar to start or restart a refresh from Git.
--- - `q`: return to the review or close it.
---
--- Panel keys ~
---
--- ```text
---   <CR> or click    Open a file or toggle a directory fold.
---   <S-CR>           Open a file and keep focus in the panel.
---   ]f / [f          Open the next / previous file. Accepts a count.
---   s / u            Stage / unstage a file or directory.
---   <Space>          Toggle staging.
---   gu               Toggle split and unified layouts.
---   g?               Show available keys.
---   q                Close the panel.
--- ```
---
--- `]f` and `[f` also work from a file window, keep focus there, and stop at
--- either end of the tree. Use `]c` and `[c` to move between changes in a
--- diff window. See [[diff-mode]].
---
--- Directories sort before files at each level. Closed folds show the file
--- count and total diffstat for all listed descendants.
---
--- File status ~
---
--- - Unstaged compares the index with the working tree. `?` means untracked.
--- - Staged lists index changes relative to `HEAD`. Its preview shows `HEAD`
---   beside the working file, with its usual staged signs.
---
--- A partially staged file appears in both sections. With an explicit
--- working-tree base, each file appears once. The first status column shows
--- index changes relative to `HEAD`. The second shows working-tree changes
--- relative to the index. `M ` is staged, ` M` is unstaged, and `MM` is both.
--- A blank means unchanged. Fully staged filenames use [[hl-GitSignsDiffStaged]].
---
--- Staging ~
---
--- Staging keys are available for working-tree comparisons.
---
--- - Stage from Unstaged and unstage from Staged. With an explicit
---   working-tree base, `<Space>` stages remaining changes first, or
---   unstages a fully staged file.
--- - Directory actions apply to all listed descendants. Panel staging uses
---   saved files and leaves unsaved edits intact. Staging and reset commands
---   in a file buffer use its normal Gitsigns comparison base.
--- - Staging the last hunk in the displayed file leaves a dimmed `✓` row
---   in Unstaged until you open another entry. Directory counts and actions
---   skip it. Use `u` or `<Space>` on it to unstage. If `]f` or `[f` takes
---   you to another unstaged file, the cursor goes to its first change.
---
--- Buffers and refresh ~
---
--- - Regular working-tree files are editable. Index and revision buffers
---   are read-only.
--- - Newly loaded files open at the first change. Loaded files keep their
---   cursor position. Closing the panel preserves buffers that were already
---   loaded, are modified, or are open in another window.
--- - The file tree and diffstats reflect saved files. Writes refresh them.
---   Staging and unstaging also refresh the tree and keep the current file
---   open while it has changes. External index changes refresh the tree
---   when [[gitsigns-config-watch_gitdir]] is enabled.
---
--- @param revision string? Defaults to staged and unstaged changes.
--- @param paths string[]? Git pathspecs.
--- @param opts Gitsigns.DiffPanelOpts? Additional options.
--- @param callback? fun(err?: string)
--- @overload fun(revision?: string, callback?: fun(err?: string))
--- @overload fun(revision?: string, paths?: string[], callback?: fun(err?: string))
function M.diff(revision, paths, opts, callback)
  if type(paths) == 'function' then
    callback, paths = paths, nil
  elseif type(opts) == 'function' then
    callback, opts = opts, nil
  end
  async_run(callback, require('gitsigns.actions.diff'), revision, paths, opts and opts.commit, opts)
end

--- Remove diff options before `--`. Other arguments after the revision are paths.
--- Keep parsing after an unknown option so completion can use the remaining arguments.
--- @param args string[]
--- @return Gitsigns.DiffPanelOpts opts
--- @return string? err
local function parse_diff_options(args)
  local opts = {} --- @type Gitsigns.DiffPanelOpts
  local err --- @type string?
  local i = 1
  while args[i] and args[i] ~= '--' do
    local arg = args[i]
    if arg == '--commit' then
      opts.commit = true
      table.remove(args, i)
    elseif arg == '--patch' then
      opts.patch = true
      table.remove(args, i)
    elseif arg == '--unified' then
      opts.diff = 'unified'
      table.remove(args, i)
    else
      local mode = arg:match('^%-%-diff=(.*)$')
      if mode then
        --- @cast mode Gitsigns.DiffMode
        opts.diff = mode
        table.remove(args, i)
      elseif i == 1 and vim.startswith(arg, '--') then
        err = err or ('Unknown diff option: %s'):format(arg)
        table.remove(args, i)
      else
        i = i + 1
      end
    end
  end
  return opts, err
end

--- Separate the optional revision from Git pathspecs.
--- @param args string[]
function C.diff(args)
  local opts, err = parse_diff_options(args)
  if err then
    message.error('%s', err)
    return
  end

  local revision = args[1]
  local first_path = 2
  if revision == '--' then
    revision = nil
  elseif args[2] == '--' then
    first_path = 3
  end
  M.diff(revision, vim.list_slice(args, first_path), opts)
end

C_meta.diff = {
  raw_args = true,
  generated_completion = false,
  --- Complete a revision first, then file names; -- skips the revision.
  --- @param arglead string
  --- @param line string
  --- @return string[]
  complete = function(arglead, line)
    local args = require('gitsigns.cli.context').parse(line).raw_args
    local opts = parse_diff_options(args)
    local matches
    if #args == 0 then
      matches = require('gitsigns.cli.completion').heads(arglead)
    else
      matches = vim.tbl_map(function(path)
        -- <f-args> only unescapes whitespace and backslashes.
        return vim.fn.escape(path, ' \t\\')
      end, vim.fn.getcompletion(arglead, 'file'))
    end
    if
      (#args == 0 or (#args == 1 and args[1] ~= '--'))
      and vim.startswith('--', arglead)
      and not vim.tbl_contains(matches, '--')
    then
      matches[#matches + 1] = '--'
    end
    if not vim.tbl_contains(args, '--') then
      local options = opts.commit and {} or { '--commit' }
      if not opts.diff then
        if arglead:find('=', 1, true) then
          if not opts.patch then
            options[#options + 1] = '--diff=none'
          end
          vim.list_extend(options, { '--diff=split', '--diff=unified' })
        else
          options[#options + 1] = '--diff='
        end
      end
      if not opts.patch and opts.diff ~= 'none' then
        options[#options + 1] = '--patch'
      end
      if not opts.diff then
        options[#options + 1] = '--unified'
      end
      for _, option in ipairs(options) do
        if vim.startswith(option, arglead) then
          matches[#matches + 1] = option
        end
      end
    end
    return matches
  end,
}

--- Populate the quickfix list with hunks. Automatically opens the
--- quickfix window.
---
--- Attributes:
--- - {async}
---
--- @param target (0|integer|'attached'|'all')? #
--- Specifies which files hunks are collected from.
---   Possible values.
---   - [integer]: The buffer with the matching buffer
---     number. `0` for current buffer (default).
---   - `"attached"`: All attached buffers.
---   - `"all"`: All modified files for each git
---     directory of all attached buffers in addition
---     to the current working directory. When
---     `attach_to_untracked` is enabled, untracked
---     files are also included.
--- @param opts Gitsigns.SetqflistOpts? Additional options.
--- @param callback? fun(err?: string)
function M.setqflist(target, opts, callback)
  async_run(callback, require('gitsigns.actions.qflist').setqflist, target, opts)
end

function C.setqflist(args)
  local target = tointeger(args[1]) or args[1]
  --- @diagnostic disable-next-line: param-type-mismatch
  M.setqflist(target, args)
end

--- Populate the location list with hunks. Automatically opens the
--- location list window.
---
--- Alias for: `setqflist({target}, { use_location_list = true, nr = {nr} }`
---
--- Attributes:
--- - {async}
---
--- @param nr (0|integer)? Window number or the [[window-ID]].
---     `0` for the current window (default).
--- @param target (integer|'attached'|'all')? See [[gitsigns.setqflist()]].
function M.setloclist(nr, target)
  M.setqflist(target, {
    nr = nr,
    use_location_list = true,
  })
end

function C.setloclist(args)
  local target = tointeger(args[2]) or args[2]
  M.setloclist(tointeger(args[1]), target)
end

--- Get all the available line specific actions for the current
--- buffer at the cursor position.
---
--- @return table|nil : Dictionary of action name to function which when called
---     performs action.
M.get_actions = function()
  local bufnr = current_buf()
  local bcache = cache[bufnr]
  if not bcache then
    return
  end
  local hunk = bcache:get_cursor_hunk()

  --- @type string[]
  local actions_l = {}

  if hunk then
    vim.list_extend(actions_l, {
      'stage_hunk',
      'reset_hunk',
      'preview_hunk',
      'select_hunk',
    })
  else
    actions_l[#actions_l + 1] = 'blame_line'
  end

  if not vim.tbl_isempty(bcache.staged_diffs) then
    actions_l[#actions_l + 1] = 'undo_stage_hunk'
  end

  local actions = {} --- @type table<string,function>
  for _, a in ipairs(actions_l) do
    actions[a] = M[a] --[[@as function]]
  end

  return actions
end

for name, f in
  pairs(M --[[@as table<string,function>]])
do
  if vim.startswith(name, 'toggle') then
    C[name] = function(args)
      f(args[1])
    end
  end
end

--- Refresh all buffers.
---
--- Attributes:
--- - {async}
---
--- @param callback? fun(err?: string)
function M.refresh(callback)
  require('gitsigns.sign_renderer').reset()
  require('gitsigns.highlight').setup_highlights()
  require('gitsigns.current_line_blame').refresh()
  async_run(callback, function()
    for k, v in pairs(cache) do
      v.git_obj:refresh()
      v:invalidate(true)
      manager.update(k)
    end
  end)
end

--- @param name string
--- @return (fun(args: table, params: Gitsigns.CmdParams))?
--- @return boolean raw_args
function M._get_cmd_func(name)
  return C[name], C_meta[name] and C_meta[name].raw_args or false
end

--- @param name string
--- @return (fun(arglead: string, line: string): string[])?
function M._get_cmp_func(name)
  local meta = C_meta[name]
  if meta and meta.complete then
    return meta.complete
  end
  if not M._supports_generated_cmp(name) then
    return
  end

  return require('gitsigns.cli.completion').for_action(name)
end

--- @param name string
--- @return boolean
function M._supports_generated_cmp(name)
  local cmd = C[name]
  local meta = C_meta[name]
  return cmd ~= nil and (meta == nil or meta.generated_completion ~= false)
end

return M
