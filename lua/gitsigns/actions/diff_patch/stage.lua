local Git = require('gitsigns.git')
local git_diff = require('gitsigns.git.diff')
local Hunks = require('gitsigns.hunks')
local DiffInt = require('gitsigns.diff_int')

local M = {}

--- A mixed hunk stores the stage state of each aligned pair of lines.
--- @alias Gitsigns.PatchStage boolean|boolean[]

--- @alias Gitsigns.PatchSelection true|table<integer, true>

--- Both sections start from the same index version. Each toggle recomputes the
--- index text from that version, so hunk coordinates stay fixed.
--- @class Gitsigns.PatchIndex
--- @field base Gitsigns.PatchSource
--- @field text string[]
--- @field entry Gitsigns.IndexEntry
--- @field comparison_base string
--- @field hunks Gitsigns.PatchHunk[]

--- @param state Gitsigns.PatchStage
--- @param offset integer
--- @return boolean
function M.staged_at(state, offset)
  if type(state) == 'boolean' then
    return state
  end
  local staged = state[offset]
  assert(staged ~= nil, 'Missing stage state for patch line')
  return staged
end

M.stale_patch = 'Change no longer matches the patch. Press R to refresh.'

--- @param edit Gitsigns.Hunk.Edit
--- @return integer
local function edit_start(edit)
  local removed = edit.removed
  return removed.start + (removed.count == 0 and 1 or 0)
end

--- Rebuild a hunk from the side selected for each aligned line.
--- @param hunk Gitsigns.PatchHunk
--- @param staged Gitsigns.PatchStage
--- @return Gitsigns.Hunk.Edit
local function index_edit(hunk, staged)
  local diff = hunk.diff
  local before = hunk.file.staged and diff.added or diff.removed
  local after = hunk.file.staged and diff.removed or diff.added
  if type(staged) == 'boolean' then
    return { removed = before, added = after }
  end

  local lines = {} --- @type string[]
  local no_nl_at_eof --- @type true?
  for offset, line_staged in ipairs(staged) do
    local source = line_staged and diff.added or diff.removed
    local line = source.lines[offset]
    if line then
      lines[#lines + 1] = line
      no_nl_at_eof = offset == source.count and source.no_nl_at_eof or nil
    end
  end
  return {
    removed = before,
    added = { start = after.start, count = #lines, lines = lines, no_nl_at_eof = no_nl_at_eof },
  }
end

--- @param index Gitsigns.PatchIndex
--- @param updates table<Gitsigns.PatchHunk, Gitsigns.PatchStage>
--- @return string[] text, string mode, string? encoding
local function index_text(index, updates)
  local changes = {}
  local mode, encoding = index.base.mode, index.base.encoding
  local remove_if_empty = false
  for order, hunk in ipairs(index.hunks) do
    local staged = updates[hunk]
    if staged == nil then
      staged = hunk.staged
    end
    if staged ~= hunk.file.staged then
      local edit = index_edit(hunk, staged)
      changes[#changes + 1] =
        { edit = edit, start = edit_start(edit), file = hunk.file, order = order }
      local other = hunk.file.staged and hunk.file.old or hunk.file.new
      if other.kind == 'missing' then
        remove_if_empty = true
      elseif index.base.kind == 'missing' then
        mode, encoding = other.mode, other.encoding
      end
    end
  end

  table.sort(changes, function(a, b)
    if a.start == b.start then
      return a.order < b.order
    end
    return a.start < b.start
  end)
  local edits = {} --- @type Gitsigns.Hunk.Edit[]
  local next_line = 1
  for i, change in ipairs(changes) do
    local prev = changes[i - 1]
    -- Line matching can put an insertion just before a replacement at the
    -- same index line. Preserve their order within that file section.
    local follows_insertion = prev
      and prev.file == change.file
      and prev.start == change.start
      and prev.edit.removed.count == 0
    if change.start < next_line and not follows_insertion then
      error('Patch hunks overlap in the index. Press R to refresh.', 0)
    end
    local edit = change.edit
    next_line = change.start + math.max(edit.removed.count, 1)
    edits[#edits + 1] = edit
  end

  local text = Hunks.apply_to_text(index.text, edits)
  if remove_if_empty and #text == 1 and text[1] == '' then
    mode = Git.FileMode.missing
  end
  return text, mode, encoding
end

--- @param index Gitsigns.PatchIndex
--- @param mode string
--- @param object? string
--- @return Gitsigns.IndexEntry
local function replacement_entry(index, mode, object)
  return object and { kind = 'blob', oid = object, mode = mode }
    or index.base.intent_to_add
    or { kind = 'absent' }
end

--- Find a set of displayed hunk states that reproduces the new index. An
--- external edit can include changes the patch cannot represent.
--- @async
--- @param repo Gitsigns.Repo
--- @param index Gitsigns.PatchIndex
--- @param entry Gitsigns.IndexEntry
--- @param lines string[]
--- @return table<Gitsigns.PatchHunk, Gitsigns.PatchStage>?
function M.reconcile(repo, index, entry, lines)
  local current = table.concat(lines, '\n')
  local updates = {} --- @type table<Gitsigns.PatchHunk, Gitsigns.PatchStage>

  --- @async
  local function matches()
    local ok, text, mode, encoding = pcall(index_text, index, updates)
    if not ok or table.concat(text, '\n') ~= current then
      return false
    end
    local oid
    if mode ~= Git.FileMode.missing then
      if mode ~= entry.mode then
        return false
      end
      oid = repo:hash_object(index.base.path, text, encoding, false)
      if not oid then
        return false
      end
    end
    return vim.deep_equal(replacement_entry(index, mode, oid), entry)
  end

  -- Try the two whole-file operations first. Git can group adjacent rendered
  -- hunks into a single edit, even when every line has been staged or reset.
  for _, staged in ipairs({ true, false }) do
    for _, hunk in ipairs(index.hunks) do
      updates[hunk] = staged
    end
    if matches() then
      return updates
    end
  end

  local edits = {} --- @type table<integer, Gitsigns.RawHunk>
  local opts = { algorithm = 'myers', indent_heuristic = false, internal = true, vertical = false }
  for _, edit in ipairs(DiffInt.run_diff_indices(table.concat(index.text, '\n'), current, opts)) do
    edits[edit[1] + (edit[2] == 0 and 1 or 0)] = edit
  end
  for _, hunk in ipairs(index.hunks) do
    local staged = hunk.file.staged --- @type Gitsigns.PatchStage
    for _, state in ipairs({ hunk.staged, not hunk.file.staged }) do
      local change = index_edit(hunk, state)
      local edit = edits[edit_start(change)]
      local added = change.added
      if
        state ~= hunk.file.staged
        and edit
        and change.removed.count == edit[2]
        and added.count == edit[4]
        and (
          added.count == 0
          or vim.deep_equal(added.lines, vim.list_slice(lines, edit[3], edit[3] + edit[4] - 1))
        )
      then
        staged = state
        break
      end
    end
    updates[hunk] = staged
  end
  if matches() then
    return updates
  end
end

--- @async
--- @param repo Gitsigns.Repo
--- @param source Gitsigns.PatchSource
--- @param path string
--- @param check_mode boolean Compare the mode when staging a previously untracked file.
--- @return boolean
local function worktree_matches(repo, source, path, check_mode)
  local trust_file_mode = check_mode and repo:trust_file_mode()
  local stat = vim.uv.fs_lstat(path)
  if source.kind == 'missing' then
    return stat == nil
  end
  return stat ~= nil
    and stat.type == 'file'
    and (not check_mode or Git.regular_file_mode(stat.mode, trust_file_mode) == source.mode)
    and vim.deep_equal(vim.fn.readfile(path, 'b'), source.contents)
end

--- @param index Gitsigns.PatchIndex
--- @param selection table<Gitsigns.PatchHunk, Gitsigns.PatchSelection>
--- @param stage boolean
--- @return table<Gitsigns.PatchHunk, Gitsigns.PatchStage>, Gitsigns.PatchSource?
local function prepare_stage(index, selection, stage)
  local updates = {}
  local worktree --- @type Gitsigns.PatchSource?
  for hunk, offsets in pairs(selection) do
    local file = hunk.file
    assert(file.index == index, 'Selected hunks must share an index snapshot')
    for _, source in ipairs({ file.old, file.new }) do
      if source.kind ~= 'missing' and not vim.startswith(source.mode, '100') then
        error('Hunk staging requires a regular file', 0)
      end
    end
    if not file.staged then
      if file.old.path ~= file.new.path then
        error('Stage the rename in the file panel first', 0)
      end
      worktree = stage and file.new or nil
    end

    if offsets == true then
      updates[hunk] = stage
    else
      local lines, staged = {}, 0
      local count = math.max(hunk.diff.added.count, hunk.diff.removed.count)
      for offset = 1, count do
        local line = M.staged_at(hunk.staged, offset)
        if offsets[offset] then
          line = stage
        end
        lines[offset] = line
        staged = staged + (line and 1 or 0)
      end
      if staged == 0 or staged == count then
        updates[hunk] = staged == count
      else
        updates[hunk] = lines
      end
    end
  end
  return updates, worktree
end

--- Write the staged selection and return the hunk states to publish.
--- @async
--- @param repo Gitsigns.Repo
--- @param index Gitsigns.PatchIndex
--- @param selection table<Gitsigns.PatchHunk, Gitsigns.PatchSelection>
--- @param stage boolean
--- @param is_active fun(): boolean
--- @return table<Gitsigns.PatchHunk, Gitsigns.PatchStage>
function M.apply(repo, index, selection, stage, is_active)
  local updates, worktree = prepare_stage(index, selection, stage)
  local path = index.base.path
  local text, mode, encoding = index_text(index, updates)

  repo:lock(function()
    -- Cleaning the saved comparison must reproduce its original index blob.
    if index.base.kind ~= 'missing' then
      local original, err = repo:hash_object(path, index.text, index.base.encoding)
      assert(original, err)
      if original ~= index.base.oid then
        error('Checkout text does not match the index after Git conversion', 0)
      end
    end
    local object
    if mode ~= Git.FileMode.missing then
      local err
      object, err = repo:hash_object(path, text, encoding)
      assert(object, err)
    end
    local replacement = replacement_entry(index, mode, object)
    local updated, err = repo:replace_index_entry(path, index.entry, replacement, function()
      local untracked = index.base.kind == 'missing' and not index.base.intent_to_add
      if
        git_diff.worktree_base(repo) ~= index.comparison_base
        or (worktree and not worktree_matches(
          repo,
          worktree,
          vim.fs.joinpath(repo.toplevel, path),
          untracked
        ))
        or not is_active()
      then
        return M.stale_patch
      end
    end)
    if not updated then
      error(err or M.stale_patch, 0)
    end
    index.entry = replacement
  end)
  return updates
end

return M
