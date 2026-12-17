local async = require('gitsigns.async')
local config = require('gitsigns.config').config
local log = require('gitsigns.debug.log')
local util = require('gitsigns.util')

local api = vim.api

local M = {
  CacheEntry = {},
}

--- @class (exact) Gitsigns.CacheEntry.Blame
--- @field entries table<integer,Gitsigns.BlameInfo?>
--- @field max_time? integer
--- @field min_time? integer

--- @class (exact) Gitsigns.CacheEntry
--- @field bufnr              integer
--- @field file               string
--- @field compare_text?      string[]
--- @field compare_filter?    string Git filter associated with cached comparison text.
--- @field compare_index?     Gitsigns.IndexEntry Index entry for a filtered comparison.
--- @field hunks?             Gitsigns.Hunk.Hunk[]
--- @field force_next_update? boolean
--- @field head_oid?          string
---
--- An update is required for the buffer next time it comes into view
--- @field update_on_view?    boolean
---
--- @field file_mode?         boolean
---
--- @field compare_text_head? string[]
--- @field compare_filter_head? string Git filter associated with cached HEAD comparison text.
--- @field hunks_staged?      Gitsigns.Hunk.Hunk[]
---
--- @field staged_diffs       Gitsigns.Hunk.Hunk[]
--- @field deregister_watcher? fun()
--- @field git_obj            Gitsigns.GitObj
--- @field blame?             Gitsigns.CacheEntry.Blame
--- @field commits?           table<string,Gitsigns.CommitInfo?>
local CacheEntry = M.CacheEntry

--- @param rev? string
--- @param filename? false|string
--- @return string
function CacheEntry:get_rev_bufname(rev, filename)
  rev = rev or self.git_obj.revision or ':0'
  local gitdir = self.git_obj.repo.gitdir
  if filename == false then
    return ('gitsigns://%s//%s'):format(gitdir, rev)
  end
  return ('gitsigns://%s//%s:%s'):format(gitdir, rev, filename or self.git_obj.relpath)
end

--- Invalidate any state dependent on the buffer content.
--- If 'all' is passed, then invalidate everything.
--- @param all? boolean
function CacheEntry:invalidate(all)
  self.hunks = nil
  self.hunks_staged = nil
  self.blame = nil
  self.commits = nil
  if all then
    -- The below doesn't need to be invalidated
    -- if the buffer changes
    self.compare_text = nil
    self.compare_index = nil
    self.compare_text_head = nil
  end
end

--- Get buffer text in the same form as the comparison text.
--- @param staged? boolean Compare against HEAD instead of the main base.
--- @return string[]
--- @return string fileformat Line endings in the returned text.
function CacheEntry:buffer_lines(staged)
  local fileformat = vim.bo[self.bufnr].fileformat
  local untracked = self.git_obj.object_name == nil
  local filter = self.compare_filter
  if staged then
    filter = self.compare_filter_head
  end

  -- Restore the line endings removed for display in a revision view.
  local format = vim.b[self.bufnr].gitsigns_revision_format --[[@as Gitsigns.RevisionFormat?]]
  if format and format.buffer == fileformat then
    if not format.filter then
      return util.buf_lines(self.bufnr, false, format.text, untracked), format.text
    end
    fileformat = format.text
  end

  local mode = self.git_obj.normalize_crlf
  local line_format = fileformat == 'dos' and 'dos' or 'unix'

  -- Keep checkout line endings for the clean filter. Fugitive's Unix buffers
  -- also expose stored CR bytes as content.
  if
    self.file_mode
    or filter
    or not mode
    or (fileformat ~= 'dos' and vim.startswith(api.nvim_buf_get_name(self.bufnr), 'fugitive://'))
  then
    local lines = util.buf_lines(self.bufnr, false, line_format, untracked)
    return lines, fileformat
  end

  local encoded, lines = util.buf_lines(self.bufnr, true, line_format, untracked)
  local encoding = vim.bo[self.bufnr].fileencoding
  if require('gitsigns.git').should_normalize_crlf(encoded, lines, encoding, mode) then
    -- A CR on the last line is content when the file has no final newline.
    return util.strip_cr(lines, lines[#lines] ~= ''), 'unix'
  end

  return lines, fileformat
end

--- Get the comparison text's format for insertion into this buffer.
--- @param text? string[] Defaults to the cached comparison text.
--- @return 'unix'|'dos'
function CacheEntry:compare_fileformat(text)
  local format = vim.b[self.bufnr].gitsigns_revision_format --[[@as Gitsigns.RevisionFormat?]]
  if format and format.buffer == vim.bo[self.bufnr].fileformat then
    return format.text
  end

  -- In a Unix buffer, CR bytes are always part of the displayed text.
  if vim.bo[self.bufnr].fileformat ~= 'dos' then
    return 'unix'
  end

  text = text or assert(self.compare_text)

  -- Forced text conversion leaves CR in the comparison text as content, even
  -- when every line ends in CR. Multibyte endings are not converted by Git.
  if
    not self.file_mode
    and not self.compare_filter
    and self.git_obj.normalize_crlf == 'text'
    and util.iconv('\r\n', 'utf-8', self.git_obj.encoding) == '\r\n'
  then
    return 'unix'
  end

  -- Mixed text can contain both LF and CRLF terminators. Binary content can
  -- instead contain literal CR bytes, so only strip it when all endings are DOS.
  local dos = util.is_dos(text) or not require('gitsigns.git').is_binary(text, text)
  return dos and 'dos' or 'unix'
end

--- Keep line-indexed cache state aligned with buffer edits.
--- @param first integer
--- @param last_orig integer
--- @param last_new integer
function CacheEntry:on_lines(first, last_orig, last_new)
  local blame = self.blame and self.blame.entries
  if not blame then
    return
  end

  if last_new < last_orig then
    util.list_remove(blame, last_new + 1, last_orig)
  elseif last_new > last_orig then
    util.list_insert(blame, last_orig + 1, last_new)
  end

  for i = first + 1, last_new do
    blame[i] = nil
  end
end

--- @param bufnr integer
--- @param file string
--- @param git_obj Gitsigns.GitObj
--- @return Gitsigns.CacheEntry
function M.new(bufnr, file, git_obj)
  return setmetatable({
    bufnr = bufnr,
    file = file,
    git_obj = git_obj,
    staged_diffs = {},
    -- Snapshot HEAD OID so per-buffer invalidation can detect repo HEAD moves.
    -- `git_obj.repo.head_oid` is shared and may change between updates.
    head_oid = git_obj.repo.head_oid,
  }, { __index = CacheEntry })
end

--- @param duration integer
--- @param cb fun()
local sleep = async.wrap(2, function(duration, cb)
  vim.defer_fn(cb, duration)
end)

--- @async
--- @param staged? boolean
--- @return boolean ready, string? err
function CacheEntry:wait_for_hunks(staged)
  if staged and not config.signs_staged_enable then
    return false, 'Staged signs are disabled'
  end

  local hunks_key = staged and 'hunks_staged' or 'hunks'

  -- Check once without waiting, then retry up to ten times.
  for attempt = 0, 10 do
    if attempt > 0 then
      sleep(100)
    end

    -- The buffer can be detached or attached again while we wait.
    if M.cache[self.bufnr] ~= self or not api.nvim_buf_is_valid(self.bufnr) then
      return false, 'Buffer is no longer attached'
    end

    if self[hunks_key] ~= nil then
      return true
    end
  end

  return false, 'Timed out waiting for hunks'
end

--- @async
--- @param hunks Gitsigns.Hunk.Hunk[]
--- @return string? err
function CacheEntry:stage_filtered_hunks(hunks)
  local git_obj = self.git_obj
  local text = self.compare_text
  if
    self.file_mode
    or git_obj.revision
    or git_obj.has_conflicts
    or not git_obj.object_name
    or not text
  then
    return 'Filtered hunk staging requires an existing index comparison'
  end

  local repo = git_obj.repo
  local relpath = assert(git_obj.relpath)
  local expected = self.compare_index
  if not expected then
    return 'Index changed; refresh before staging'
  end
  local encoding = git_obj.encoding
  local base_object, base_err = repo:hash_object(relpath, text, encoding)
  if not base_object then
    return base_err
  end
  if expected.oid ~= base_object then
    return 'Index changed; refresh before staging'
  end

  local candidate = require('gitsigns.hunks').apply_to_text(text, hunks)
  local staged_object, stage_err = repo:hash_object(relpath, candidate, encoding)
  if not staged_object then
    return stage_err
  end

  local updated, err = repo:replace_index_entry(
    relpath,
    expected,
    { kind = 'blob', oid = staged_object, mode = expected.mode },
    function()
      if M.cache[self.bufnr] ~= self or not api.nvim_buf_is_valid(self.bufnr) then
        return 'Buffer is no longer attached'
      end
    end
  )
  if not updated then
    return err or 'Index changed; refresh before staging'
  end

  require('gitsigns.git').notify_changed(git_obj.file)
end

-- If a file contains has up to this amount of lines, then
-- always blame the whole file, otherwise only blame one line
-- at a time.
local BLAME_THRESHOLD_LEN = 10000

--- @async
--- @private
--- @param lnum? integer|[integer, integer]
--- @param opts? Gitsigns.BlameOpts
--- @return table<integer,Gitsigns.BlameInfo?>
--- @return table<string,Gitsigns.CommitInfo?>
--- @return boolean? full
function CacheEntry:run_blame(lnum, opts)
  local bufnr = self.bufnr

  -- Send the displayed contents for working files and index buffers.
  -- Historical buffers use their revision; Git < 2.41 rejects combining a
  -- commit with --contents.
  local send_contents = vim.bo[bufnr].buftype == '' or not self.git_obj:from_tree()

  while true do
    -- The buffer may have been detached (and the git object closed) while an
    -- earlier blame was in flight, leaving git_obj.repo nil. Bail out instead
    -- of running blame against a closed object.
    if self.git_obj:closed() then
      return {}, {}
    end
    local contents = send_contents and util.buf_lines(bufnr, true) or nil
    local tick = vim.b[bufnr].changedtick
    local lnum0 = api.nvim_buf_line_count(bufnr) > BLAME_THRESHOLD_LEN and lnum or nil
    -- TODO(lewis6991): Cancel blame on changedtick
    local blame, commits = self.git_obj:run_blame(contents, lnum0, self.git_obj.revision, opts)
    async.schedule()
    if not api.nvim_buf_is_valid(bufnr) then
      return {}, {}
    end
    if vim.b[bufnr].changedtick == tick then
      return blame, commits, lnum0 == nil
    end
  end
  error('unreachable')
end

--- @private
--- @param lnum? integer
--- @return boolean
function CacheEntry:blame_valid(lnum)
  local blame = self.blame
  if not blame then
    return false
  end

  if lnum then
    return blame.entries[lnum] ~= nil
  end

  -- Need to check we have blame info for all lines
  for i = 1, api.nvim_buf_line_count(self.bufnr) do
    if not blame.entries[i] then
      return false
    end
  end

  return true
end

--- If lnum is nil then run blame for the entire buffer.
--- @async
--- @param lnum? integer|[integer, integer]
--- @param opts? Gitsigns.BlameOpts
--- @return Gitsigns.BlameInfo? info, string? err
function CacheEntry:get_blame(lnum, opts)
  -- Comparison loading resolves filter state. This is cheap once hunks exist,
  -- and avoids querying Git attributes on every current-line blame request.
  if not self.compare_filter and not self.compare_filter_head then
    local ready, err = self:wait_for_hunks()
    if not ready then
      return nil, err
    end
  end

  -- Check before returning cached blame or synthesizing uncommitted entries.
  if self.compare_filter or self.compare_filter_head then
    self.blame = nil
    self.commits = nil
    return nil, 'Blame is not supported for files with Git filters'
  end

  local blame = self.blame

  local blame_valid = true
  if type(lnum) == 'table' then
    local curr_lnum = lnum[1]
    while blame_valid and curr_lnum <= lnum[2] do
      blame_valid = self:blame_valid(curr_lnum)
      curr_lnum = curr_lnum + 1
    end
  else
    blame_valid = self:blame_valid(lnum)
  end

  if not blame or not blame_valid then
    blame = blame or { entries = {} }
    local Hunks = require('gitsigns.hunks')
    local has_blameable_line = true
    if lnum then
      local start_lnum = type(lnum) == 'table' and lnum[1] or lnum
      local end_lnum = type(lnum) == 'table' and lnum[2] or lnum
      for curr_lnum = start_lnum, end_lnum do
        has_blameable_line = not Hunks.find_hunk(curr_lnum, self.hunks)
        if has_blameable_line then
          break
        end
      end
    end

    if lnum and not has_blameable_line then
      --- Bypass running blame (which can be expensive) if we know lnum is in a hunk
      local Blame = require('gitsigns.git.blame')
      local relpath = assert(self.git_obj.relpath)
      local start_lnum = type(lnum) == 'table' and lnum[1] or lnum
      local end_lnum = type(lnum) == 'table' and lnum[2] or lnum
      for curr_lnum = start_lnum, end_lnum do
        local info = Blame.get_blame_nc(relpath, curr_lnum)
        blame.entries[curr_lnum] = info
        blame.max_time = info.commit.author_time
      end
    else
      -- Refresh/update cache
      local b, commits, full = self:run_blame(lnum, opts)
      self.commits = vim.tbl_extend('force', self.commits or {}, commits)
      if lnum and not full then
        local start_lnum = type(lnum) == 'table' and lnum[1] or lnum
        local end_lnum = type(lnum) == 'table' and lnum[2] or lnum
        for curr_lnum = start_lnum, end_lnum do
          blame.entries[curr_lnum] = b[curr_lnum]
        end
      else
        blame.entries = b
      end
    end
    self.blame = blame
  end

  return blame.entries[lnum]
end

--- @async
--- @nodiscard
--- @param check_compare_text? boolean
--- @return boolean
function CacheEntry:schedule(check_compare_text)
  async.schedule()
  local bufnr = self.bufnr
  if not api.nvim_buf_is_valid(bufnr) then
    log.dprint('Buffer not valid, aborting')
    return false
  end

  if not M.cache[bufnr] then
    log.dprint('Has detached, aborting')
    return false
  end

  if check_compare_text and not M.cache[bufnr].compare_text then
    log.dprint('compare_text was invalid, aborting')
    return false
  end

  return true
end

--- @async
--- @param greedy? boolean
--- @param staged? boolean
--- @param full? boolean Include all hunks when mapping a staged range.
--- @return Gitsigns.Hunk.Hunk[]?
function CacheEntry:get_hunks(greedy, staged, full)
  if full or (greedy and config.diff_opts.linematch) then
    local buftext = self:buffer_lines(staged)
    local text --- @type string[]?
    if staged then
      text = self.compare_text_head
    else
      text = self.compare_text
    end
    if not text then
      return
    end
    local run_diff = require('gitsigns.diff')
    local hunks = run_diff(text, buftext, not greedy)
    if not self:schedule() then
      return
    end
    return hunks
  end

  if staged then
    return self.hunks_staged and vim.deepcopy(self.hunks_staged) or nil
  end

  return self.hunks and vim.deepcopy(self.hunks) or nil
end

--- @param hunks? Gitsigns.Hunk.Hunk[]?
--- @return Gitsigns.Hunk.Hunk? hunk
--- @return integer? index
function CacheEntry:get_cursor_hunk(hunks)
  if not hunks then
    hunks = {}
    vim.list_extend(hunks, self.hunks or {})
    vim.list_extend(hunks, self.hunks_staged or {})
  end

  local lnum = api.nvim_win_get_cursor(0)[1]
  local Hunks = require('gitsigns.hunks')
  return Hunks.find_hunk(lnum, hunks, api.nvim_buf_line_count(self.bufnr))
end

--- @param node Gitsigns.Hunk.Node
--- @param text string[]
--- @param first integer
--- @param last integer
local function set_hunk_lines(node, text, first, last)
  node.lines = vim.list_slice(text, first, last)
  if node.count > 0 and last >= #text and text[#text] ~= '' then
    node.no_nl_at_eof = true
  end
end

--- @async
--- @param range? [integer,integer]
--- @param greedy? boolean
--- @param staged? boolean
--- @return Gitsigns.Hunk.Hunk? hunk
--- @return string? err
function CacheEntry:get_hunk(range, greedy, staged)
  local Hunks = require('gitsigns.hunks')

  if not self:wait_for_hunks(staged) then
    return
  end

  local compare_text = self.compare_text
  local compare_text_head = self.compare_text_head
  local hunks = self:get_hunks(greedy, staged, staged and range ~= nil)

  -- A fresh comparison can arrive while the greedy diff runs.
  if
    self.compare_text ~= compare_text or (staged and self.compare_text_head ~= compare_text_head)
  then
    return nil, 'Comparison changed while preparing hunks'
  end

  if not range then
    return (self:get_cursor_hunk(hunks))
  end

  local buftext = self:buffer_lines()
  if #buftext == 1 and buftext[1] == '' then
    -- The sole visible row is a placeholder for the deletion.
    return hunks and hunks[1]
  end

  table.sort(range)
  local top, bot = range[1], range[2]
  local hunk = Hunks.create_partial_hunk(hunks or {}, top, bot)
  if not hunk then
    return
  end

  local before = assert(compare_text)
  local after = buftext
  local added_top, added_bot = top, bot
  if staged then
    after = before
    before = assert(compare_text_head)
    for _, h in ipairs(assert(self.hunks)) do
      if top > h.vend then
        added_top = added_top - (h.added.count - h.removed.count)
      end
      if bot > h.vend then
        added_bot = added_bot - (h.added.count - h.removed.count)
      end
    end
  end

  set_hunk_lines(hunk.added, after, added_top, added_bot)
  local removed = hunk.removed
  set_hunk_lines(removed, before, removed.start, removed.start + removed.count - 1)
  return hunk
end

function CacheEntry:get_blame_times()
  local blame = assert(self.blame)

  if blame.max_time and blame.min_time then
    return blame.min_time, blame.max_time
  end

  local min_time = math.huge --[[@as integer]]
  for _, c in pairs(assert(self.commits)) do
    min_time = math.min(min_time, c.author_time)
  end

  blame.min_time = min_time

  -- If the buffer can be edited, then always set the max time to now.
  -- For read-only buffers, set the max time to the latest commit time.
  if vim.bo[self.bufnr].modifiable then
    blame.max_time = os.time()
  else
    local max_time = 0 --[[@as integer]]
    for _, c in pairs(assert(self.commits)) do
      max_time = math.max(max_time, c.author_time)
    end
    blame.max_time = max_time
  end

  return blame.min_time, blame.max_time
end

function CacheEntry:destroy()
  if self.deregister_watcher then
    self.deregister_watcher()
    self.deregister_watcher = nil
  end

  self.git_obj:close()
end

---@type table<integer,Gitsigns.CacheEntry?>
M.cache = {}

--- @param bufnr integer
function M.destroy(bufnr)
  assert(M.cache[bufnr]):destroy()
  M.cache[bufnr] = nil
end

return M
