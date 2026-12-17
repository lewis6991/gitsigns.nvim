local log = require('gitsigns.debug.log')
local async = require('gitsigns.async')
local util = require('gitsigns.util')
local Repo = require('gitsigns.git.repo')
local errors = require('gitsigns.git.errors')

local M = {}

M.Repo = Repo

--- @enum Gitsigns.GitFileMode
M.FileMode = {
  missing = '000000',
  regular = '100644',
  executable = '100755',
  symlink = '120000',
  gitlink = '160000',
}

--- @param mode integer Filesystem mode.
--- @param trust_file_mode boolean
--- @param index_mode? string
--- @return Gitsigns.GitFileMode
function M.regular_file_mode(mode, trust_file_mode, index_mode)
  if trust_file_mode then
    return bit.band(mode, 64) ~= 0 and M.FileMode.executable or M.FileMode.regular
  end
  return index_mode == M.FileMode.executable and M.FileMode.executable or M.FileMode.regular
end

--- @class Gitsigns.GitObj
--- @field file string
--- @field encoding string
--- @field normalize_crlf? 'text'|'auto' Git's line-ending conversion for this file
--- @field mode_bits string
---
--- Revision the object is tracking against. Nil for index
--- @field revision? string
---
--- The base object name, or the index object when the selected base is missing.
--- Nil for untracked.
--- @field object_name? string
--- @field object_missing? true File is missing from the selected revision
---
--- The path of the file relative to toplevel. Used to
--- perform git operations. Nil if file does not exist
--- @field relpath? string
---
--- Used for tracking moved files
--- @field orig_relpath? string
---
--- @field repo Gitsigns.Repo
--- @field has_conflicts? boolean
---
--- @field private _closed boolean
--- @field private _gc userdata
local Obj = {}
Obj.__index = Obj

M.Obj = Obj

--- Check the buffer bytes using Git's automatic text-detection rules.
--- @param encoded string[]
--- @param buffer string[]
--- @return boolean
function M.is_binary(encoded, buffer)
  for _, line in ipairs(buffer) do
    -- Neovim represents a NUL in a buffer line as a newline.
    if line:find('\n', 1, true) then
      return true
    end
  end

  local text = table.concat(encoded, '\n')
  if text:find('\0', 1, true) or text:find('\r[^\n]') or text:sub(-1) == '\r' then
    return true
  end

  -- Git permits BS, HT, ESC, and FF. Other control bytes count as
  -- nonprintable, except for a final DOS EOF character.
  local _, nonprintable = text:gsub('[\1-\7\11\14-\26\28-\31\127]', '')
  local eof = text:sub(-1) == '\26' and 1 or 0
  nonprintable = nonprintable - eof
  if nonprintable == 0 then
    return false
  end

  local _, line_endings = text:gsub('[\r\n]', '')
  local printable = #text - line_endings - nonprintable - eof
  return nonprintable > math.floor(printable / 128)
end

--- Check whether Git's CRLF conversion applies to this text.
--- @param encoded string[] File-encoded bytes before normalization.
--- @param lines string[] UTF-8 buffer text.
--- @param encoding string
--- @param mode 'text'|'auto'
--- @return boolean
function M.should_normalize_crlf(encoded, lines, encoding, mode)
  if encoding == '' then
    encoding = 'utf-8'
  end

  -- Git converts bytes. UTF-16 and UTF-32 encode the line endings differently.
  if util.iconv('\r\n', 'utf-8', encoding) ~= '\r\n' then
    return false
  end

  return mode == 'text' or not M.is_binary(encoded, lines)
end

--- @async
--- @param self Gitsigns.GitObj
--- @param revision string?
--- @return string? err
local function refresh(self, revision)
  local info, err = self.repo:file_info(self.file, revision)

  if err or not info then
    return err
  end

  self.revision = revision
  self.relpath = info.relpath
  self.object_name = info.object_name
  self.object_missing = info.object_missing
  self.mode_bits = info.mode_bits
  self.has_conflicts = info.has_conflicts
  self.normalize_crlf = info.normalize_crlf
end

--- @async
--- @param revision? string
--- @return string? err
function Obj:change_revision(revision)
  return refresh(self, util.norm_base(revision))
end

--- @async
--- @param fn async fun()
function Obj:lock(fn)
  return self.repo:lock(fn)
end

--- @async
--- @return string? err
function Obj:refresh()
  return refresh(self, self.revision)
end

function Obj:close()
  if self._closed then
    return
  end

  self._closed = true
  self.repo:unref()
  self.repo = nil
end

--- @return boolean
function Obj:closed()
  return self._closed
end

function Obj:from_tree()
  return Repo.from_tree(self.revision)
end

--- Read text for a comparison. A missing base is treated as an empty file.
--- @async
--- @param revision? string
--- @param relpath? string
--- @return string[] stdout, string? stderr, string? filter
function Obj:get_compare_text(revision, relpath)
  relpath = relpath or self.relpath
  if revision and not relpath then
    log.dprint('no relpath')
    return {}
  end

  if not revision and (self.object_missing or not self.object_name) then
    log.dprint('no base object')
    local filter, err
    if relpath then
      filter, err = self.repo:get_filter(relpath)
    end
    return { '' }, err, filter
  end

  assert(relpath)
  local repo = self.repo
  local stdout, stderr, filter
  if revision then
    stdout, stderr, filter = repo:get_revision_text(revision, relpath, self.encoding, true)
  else
    stdout, stderr, filter = repo:get_file_text(assert(self.object_name), relpath, self.encoding)
  end

  return stdout, stderr, filter
end

--- Subscribe to index changes reported by Gitsigns for this worktree.
--- @param repo Gitsigns.Repo
--- @param callback fun()
--- @param group? integer
--- @return integer
function M.on_changed(repo, callback, group)
  local prefix = vim.fs.normalize(repo.toplevel, { expand_env = false }):gsub('/$', '') .. '/'
  return vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'GitSignsChanged',
    callback = function(args)
      local file = args.data and args.data.file
      if file and vim.startswith(vim.fs.normalize(file, { expand_env = false }), prefix) then
        callback()
      end
    end,
  })
end

--- @param file string
function M.notify_changed(file)
  vim.schedule(function()
    vim.api.nvim_exec_autocmds('User', {
      pattern = 'GitSignsChanged',
      modeline = false,
      data = { file = file },
    })
  end)
end

--- @async
function Obj:unstage_file()
  self.repo:command({ 'reset', '--', assert(self.relpath) })
  M.notify_changed(self.file)
end

--- Stage saved files, or restore their index entries to HEAD.
--- @async
--- @param repo Gitsigns.Repo
--- @param entries Gitsigns.DiffEntry[]
--- @param how 'stage'|'unstage'|'toggle'
--- @param section? Gitsigns.DiffSectionKind
--- @return string[]? files Updated absolute paths, or nil if there was nothing to do.
function M.stage_files(repo, entries, how, section)
  -- A directory may contain both staged and unstaged files. Gather both operations.
  local stage_paths = {} --- @type string[]
  local unstage_paths = {} --- @type string[]

  for _, entry in ipairs(entries) do
    -- Split panels take staging direction and rename paths from the selected side.
    if section then
      local paths = section == 'staged' and unstage_paths or stage_paths
      paths[#paths + 1] = entry.path
      if entry.oldpath then
        paths[#paths + 1] = entry.oldpath
      end
    else
      -- Explicit worktree comparisons carry both statuses and their own rename paths.
      local index_status, worktree_status = entry.status:match('(.)(.)')
      if worktree_status ~= ' ' then
        vim.list_extend(stage_paths, entry.worktree_paths or { entry.path })
      end
      if index_status ~= ' ' and index_status ~= '?' then
        vim.list_extend(unstage_paths, entry.index_paths or { entry.path })
      end
    end
  end

  -- Toggling stages any remaining worktree changes before it unstages the selection.
  local stage = how == 'stage' or (how == 'toggle' and #stage_paths > 0)
  local paths = stage and stage_paths or unstage_paths
  if #paths == 0 then
    return
  end

  -- Update the whole selection in one command, serialized with other index writes.
  repo:lock(function()
    local _, err, code = repo:command(
      util.flatten({
        '--literal-pathspecs',
        stage and 'add' or 'reset',
        not stage and '-q',
        '--',
        paths,
      }),
      { ignore_error = true }
    )
    if code ~= 0 then
      error(err or 'Unable to update index', 0)
    end
  end)

  for i, path in ipairs(paths) do
    paths[i] = vim.fs.joinpath(repo.toplevel, path)
    M.notify_changed(paths[i])
  end

  return paths
end

--- @async
--- @param contents? string[] File-encoded contents.
--- @param lnum? integer|[integer, integer]
--- @param revision? string
--- @param opts? Gitsigns.BlameOpts
--- @return table<integer,Gitsigns.BlameInfo?>
--- @return table<string,Gitsigns.CommitInfo?>
function Obj:run_blame(contents, lnum, revision, opts)
  return require('gitsigns.git.blame').run_blame(self, contents, lnum, revision, opts)
end

--- @async
--- @private
--- @return string? err
function Obj:ensure_file_in_index()
  if self.object_name and not self.has_conflicts then
    return
  end

  if not self.object_name then
    -- If there is no object_name then it is not yet in the index so add it
    local _, err, code = self.repo:command(
      { 'add', '--intent-to-add', '--', assert(self.relpath) },
      { ignore_error = true }
    )
    if code ~= 0 then
      return err or 'Unable to add the file to the index'
    end
  else
    -- Update the index with the common ancestor (stage 1) which is what bcache
    -- stores
    local err = self.repo:update_index(self.mode_bits, self.object_name, assert(self.relpath), true)
    if err then
      return err
    end
  end

  return self:refresh()
end

--- @async
--- Store a prepared blob in the index.
--- @param object string
--- @return string? err
function Obj:stage_blob(object)
  local err = self.repo:update_index(self.mode_bits, object, assert(self.relpath))
  if err then
    return err
  end
  M.notify_changed(self.file)
end

--- @async
--- Store file-encoded text in the index.
--- @param lines string[]
--- @param apply_filters? boolean Apply Git's clean filters and line-ending conversion.
--- @return string? err
function Obj:stage_lines(lines, apply_filters)
  local relpath = assert(self.relpath)
  local new_object, err = self.repo:hash_object(apply_filters and relpath or nil, lines)
  if not new_object then
    return err
  end
  return self:stage_blob(new_object)
end

local sleep = async.wrap(2, function(duration, cb)
  vim.defer_fn(cb, duration)
end)

--- Stage hunks expressed in Git's stored index text.
--- Callers must convert or reject hunks derived from filtered checkout text.
--- @async
--- @param hunks Gitsigns.Hunk.Hunk[]
--- @param invert? boolean
--- @return string? err
function Obj:stage_hunks(hunks, invert)
  local ensure_err = self:ensure_file_in_index()
  if ensure_err then
    return ensure_err
  end

  local relpath = assert(self.relpath)
  local patch = require('gitsigns.hunks').create_patch(relpath, hunks, self.mode_bits, invert)

  local _, err, code = self.repo:command({
    'apply',
    '--whitespace=nowarn',
    '--cached',
    '--unidiff-zero',
    '-',
  }, {
    stdin = patch,
    ignore_error = true,
  })

  if code ~= 0 then
    return err or 'Unable to stage hunks'
  end

  -- Staging operations cause IO of the git directory so wait some time
  -- for the changes to settle.
  sleep(100)

  M.notify_changed(self.file)
end

--- @async
--- @param file string Absolute path or relative to toplevel
--- @param revision string?
--- @param encoding string
--- @param gitdir string?
--- @param toplevel string?
--- @return Gitsigns.GitObj?
function Obj.new(file, revision, encoding, gitdir, toplevel)
  local cwd = toplevel
  if not cwd and util.Path.is_abs(file) then
    cwd = vim.fn.fnamemodify(file, ':h')
  end

  local repo, err = Repo.get(cwd, gitdir, toplevel)
  if not repo then
    log.dprint('Not in git repo')
    if err and not err:match(errors.e.not_in_git) and not err:match(errors.e.worktree) then
      log.eprint(err)
    end
    return
  end

  local file_abs = vim.fn.fnamemodify(file, ':p')
  local gitdir_abs = vim.fn.fnamemodify(repo.gitdir, ':p')
  local toplevel_abs = vim.fn.fnamemodify(repo.toplevel, ':p')

  local in_gitdir = vim.startswith(file_abs, gitdir_abs)
  local in_toplevel = vim.startswith(file_abs, toplevel_abs)
  local worktree_in_bare = vim.startswith(toplevel_abs, gitdir_abs)

  if in_gitdir and not (worktree_in_bare and in_toplevel) then
    -- Normally this check would be caught (unintended) in the above
    -- block, as gitdir resolution will fail if `file` is inside a gitdir.
    -- If gitdir is explicitly passed (or set in the env with GIT_DIR)
    -- then resolution will succeed, but we still don't want to
    -- attach if `file` is inside the gitdir.
    log.dprint('In gitdir')
    repo:unref()
    return
  end

  -- When passing gitdir and toplevel, suppress stderr when resolving the file
  local silent = gitdir ~= nil and toplevel ~= nil

  revision = util.norm_base(revision)

  local info, err2 = repo:file_info(file, revision)

  if err2 and not silent then
    log.eprint(err2)
  end

  if not info then
    repo:unref()
    return
  end

  if info.relpath then
    file = vim.fs.joinpath(repo.toplevel, info.relpath)
  end

  local self = setmetatable({}, Obj)
  self.repo = repo
  self._closed = false
  self._gc = util.gc_proxy(function()
    self:close()
  end)
  self.file = util.cygpath(file, 'unix')
  self.revision = revision
  self.encoding = encoding

  self.relpath = info.relpath
  self.object_name = info.object_name
  self.object_missing = info.object_missing
  self.mode_bits = info.mode_bits
  self.has_conflicts = info.has_conflicts
  self.normalize_crlf = info.normalize_crlf

  return self
end

return M
