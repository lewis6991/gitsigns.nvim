local async = require('gitsigns.async')
local git_command = require('gitsigns.git.cmd')
local config = require('gitsigns.config').config
local log = require('gitsigns.debug.log')
local util = require('gitsigns.util')
local Path = util.Path
local errors = require('gitsigns.git.errors')
local Watcher = require('gitsigns.git.repo.watcher')

local check_version = require('gitsigns.git.version').check

local uv = vim.uv

--- @class Gitsigns.RepoInfo
--- @field gitdir string
--- @field toplevel string
--- @field detached boolean
--- @field abbrev_head string

--- @class Gitsigns.Repo : Gitsigns.RepoInfo
---
--- Username configured for the repo.
--- Needed for to determine "You" in current line blame.
--- @field username string
--- @field private _lock Gitsigns.async.Semaphore
--- @field private _watcher? Gitsigns.Repo.Watcher
--- @field private _refs integer
--- @field head_oid? string
--- @field head_ref? string
--- @field commondir string
--- @field private _empty_blob? string
--- @field private _empty_tree? string
local M = {}

--- @type table<string,Gitsigns.Repo?>
local repo_cache = setmetatable({}, { __mode = 'v' })

--- @param gitdir string
--- @return boolean
local function is_rebasing(gitdir)
  return Path.exists(vim.fs.joinpath(gitdir, 'rebase-merge'))
    or Path.exists(vim.fs.joinpath(gitdir, 'rebase-apply'))
end

--- @param value string?
--- @return string?
local function trim(value)
  if not value then
    -- Preserve nil to signal "no value".
    return
  end
  -- Normalize line endings/whitespace from ref files.
  local trimmed = vim.trim(value)
  -- Treat whitespace-only lines as absent.
  return trimmed ~= '' and trimmed or nil
end

--- @param path string
--- @return string?
local function read_first_line(path)
  local f = io.open(path, 'r')
  if not f then
    return
  end
  local line = f:read('*l')
  f:close()
  return trim(line)
end

--- @param path string
local function wait_for_unlock(path)
  -- Git updates refs by taking `<ref>.lock` and then renaming into place.
  -- Wait briefly so we don't read transient state when reacting to fs events.
  --
  -- TODO(lewis6991): should this be async?
  vim.wait(1000, function()
    return not Path.exists(path .. '.lock')
  end, 10, true)
end

--- Wait for `<path>.lock` to clear then read the first line of a file.
--- @param path string
--- @return string?
local function read_first_line_wait(path)
  wait_for_unlock(path)
  return read_first_line(path)
end

--- @param gitdir string
--- @return string?
local function read_head(gitdir)
  return read_first_line_wait(vim.fs.joinpath(gitdir, 'HEAD'))
end

--- @param head string?
--- @return string?
local function parse_head_ref(head)
  return head and head:match('^ref:%s*(.+)$') or nil
end

--- Return the abbreviated ref for HEAD (or short SHA if detached).
--- Equivalent to `git rev-parse --abbrev-ref HEAD`
--- @param gitdir string Must be an absolute path to the .git directory
--- @param head? string
--- @return string abbrev_head
local function get_abbrev_head(gitdir, head)
  head = head or assert(read_head(gitdir))
  -- HEAD content is either:
  --   "ref: refs/heads/<branch>"
  --   "<commitsha>" (detached HEAD)
  local refpath = parse_head_ref(head)
  if refpath then
    return refpath:match('^refs/heads/(.+)$') or refpath
  end

  assert(head:find('^[%x]+$'), 'Invalid HEAD content: ' .. head)

  -- Detached HEAD -> like `git rev-parse --abbrev-ref HEAD`, return literal "HEAD"
  local short_sha = log.debug_mode() and 'HEAD' or head:sub(1, 7)

  if is_rebasing(gitdir) then
    short_sha = short_sha .. '(rebasing)'
  end
  return short_sha
end

--- @param gitdir string
--- @return string
local function get_commondir(gitdir)
  -- In linked worktrees, `gitdir` points at `.git/worktrees/<name>` while most
  -- refs live under the main `.git` directory (the "commondir").
  local commondir = read_first_line(vim.fs.joinpath(gitdir, 'commondir'))
  if not commondir then
    return gitdir
  end
  local abs = vim.fs.joinpath(gitdir, commondir)
  return uv.fs_realpath(abs) or abs
end

--- @param commondir string
--- @param refname string
--- @return string?
local function read_packed_ref(commondir, refname)
  local packed_refs_path = vim.fs.joinpath(commondir, 'packed-refs')
  wait_for_unlock(packed_refs_path)
  -- `packed-refs` is a flat map from refname to OID (with optional peeled
  -- entries). Read it linearly as this is only used on debounced fs events.
  local f = io.open(packed_refs_path, 'r')
  if not f then
    return
  end
  for line in f:lines() do
    --- @cast line string
    if line:sub(1, 1) ~= '#' and line:sub(1, 1) ~= '^' then
      local oid, name = line:match('^(%x+)%s+(.+)$')
      if name == refname then
        f:close()
        return oid
      end
    end
  end
  f:close()
end

--- @param gitdir string
--- @param commondir? string
--- @param refname string
--- @return string?
local function resolve_ref(gitdir, commondir, refname)
  -- Resolve a refname to an OID by following symbolic refs and checking:
  -- - worktree-local loose refs in `gitdir/`
  -- - shared loose refs in `commondir/`
  -- - `commondir/packed-refs`
  local seen = {} --- @type table<string, true>
  local current = refname

  while current and current ~= '' do
    if seen[current] then
      log.dprintf('cycle detected in symbolic refs: %s', vim.inspect(vim.tbl_keys(seen)))
      return
    end
    seen[current] = true

    local line = read_first_line_wait(vim.fs.joinpath(gitdir, current))

    if not line and commondir and commondir ~= gitdir then
      line = read_first_line_wait(vim.fs.joinpath(commondir, current))
    end

    if not line then
      log.dprintf('Ref %s not found as loose ref; checking packed-refs', current)
      break
    elseif line:match('^%x+$') then
      return line
    end

    local symref = line:match('^ref:%s*(.+)$')
    if symref then
      current = symref
    else
      log.dprintf('Ref %s has invalid contents (%s); checking packed-refs', current, line)
      break
    end
  end

  if commondir and current then
    -- Some refs are only stored in packed-refs.
    local packed = read_packed_ref(commondir, current)
    if packed and packed:match('^%x+$') then
      return packed
    end
  end
end

--- Manual implementation of `git rev-parse HEAD`.
--- @param gitdir string
--- @param commondir string
--- @return string? oid
--- @return string? err
local function get_head_oid0(gitdir, commondir)
  -- `.git/HEAD` can remain unchanged while its target ref moves (e.g. `git pull`
  -- updating the checked-out branch). Resolve `HEAD` through loose refs and
  -- packed-refs so we can detect branch moves without spawning `git`.
  local head = read_head(gitdir)
  if not head then
    -- Unable to read HEAD.
    return nil, 'unable to read HEAD file'
  end

  if head:match('^%x+$') then
    -- Detached HEAD contains an OID directly.
    return head
  end

  local ref = parse_head_ref(head)
  if not ref then
    -- Unrecognized HEAD format.
    return nil, ('unrecognized HEAD contents: %s'):format(head)
  end

  local oid = resolve_ref(gitdir, commondir, ref)
  if oid then
    -- Resolved via loose refs or packed-refs.
    return oid
  end

  -- Reftable stores refs in a different backend (no loose/packed refs).
  if Path.exists(vim.fs.joinpath(commondir, 'reftable')) then
    return nil, 'reftable'
  end

  -- Reftable cannot be parsed via loose refs/packed-refs. Keep a synchronous
  -- fallback for correctness (rare setup). Some other backends or transient
  -- states can also cause resolution to fail, so keep this as a general
  -- fallback.
  return nil, ('unable to resolve %s via loose refs/packed-refs'):format(ref)
end

--- Manual implementation of `git rev-parse HEAD` with command fallback.
--- @param gitdir string
--- @param commondir string
--- @return string? oid
local function get_head_oid(gitdir, commondir)
  local oid0, err = get_head_oid0(gitdir, commondir)
  if oid0 then
    return oid0
  end

  log.dprintf('Falling back to `git rev-parse HEAD`: %s', err)

  local stdout, stderr, code = async
    .run(git_command, { '--git-dir', gitdir, 'rev-parse', 'HEAD' }, { ignore_error = true })
    :wait()

  local oid = stdout[1]

  if code ~= 0 or not oid or not oid:match('^%x+$') then
    log.dprintf('Fallback `git rev-parse HEAD` failed: code=%s oid=%s stderr=%s', code, oid, stderr)
    return
  end
  return oid
end

--- @private
function M:_close()
  repo_cache[self.gitdir] = nil
  if self._watcher then
    self._watcher:close()
    self._watcher = nil
  end
end

function M:ref()
  self._refs = self._refs + 1
  return self
end

function M:unref()
  if self._refs == 0 then
    return
  end

  self._refs = self._refs - 1

  if self._refs == 0 then
    self:_close()
  end
end

--- Registers a callback to be invoked on update events.
---
--- The provided callback function `cb` will be stored and called when an update
--- occurs. Returns a deregister function that, when called, will remove the
--- callback from the watcher.
---
--- @param callback fun() Callback function to be invoked on update.
--- @return fun() deregister Function to remove the callback from the watcher.
function M:on_update(callback)
  assert(self._watcher, 'Watcher not initialized')
  return self._watcher:on_update(callback)
end

--- Run a function while holding the repo lock.
--- This serializes git operations that mutate repo state such as the index.
--- @async
--- @generic R
--- @param fn async fun(): R...
--- @return R...
function M:lock(fn)
  return self._lock:with(fn)
end

--- Hold Git's index lock while checking the current index and editing a copy.
--- @async
--- @param repo Gitsigns.Repo
--- @param edit async fun(env: table<string, string>): boolean
--- @return boolean
local function edit_index(repo, edit)
  local lines, err, code = repo:command({ 'rev-parse', '--git-path', 'index' }, {
    ignore_error = true,
  })
  assert(code == 0 and lines[1], err or 'Unable to locate the Git index')
  local path = table.concat(lines, '\n')
  if not Path.is_abs(path) then
    path = vim.fs.joinpath(repo.toplevel, path)
  end
  path = util.cygpath(path)

  -- Git follows a symlink before creating its lock next to the index.
  local stat = uv.fs_lstat(path)
  if stat and stat.type == 'link' then
    path = assert(uv.fs_realpath(path))
  end
  local lock_path = path .. '.lock'
  local lock = assert(uv.fs_open(lock_path, 'wx', 438)) -- 0666 before umask
  local copy --- @type string?

  local ok, updated = pcall(function()
    assert(uv.fs_close(lock))
    local fd, filename = uv.fs_mkstemp(path .. '.gitsigns.XXXXXX')
    assert(fd, filename)
    copy = filename
    assert(uv.fs_close(fd))

    local exists, stat_err, stat_code = uv.fs_stat(path)
    if exists then
      assert(uv.fs_copyfile(path, copy))
    else
      assert(stat_code == 'ENOENT', stat_err)
      -- Git treats an absent index as empty. A zero-byte index is invalid.
      assert(uv.fs_unlink(copy))
    end

    if edit({ GIT_INDEX_FILE = copy }) then
      assert(uv.fs_rename(copy, lock_path))
      assert(uv.fs_rename(lock_path, path))
      return true
    end
    return false
  end)

  if not ok or not updated then
    if copy then
      uv.fs_unlink(copy)
      uv.fs_unlink(copy .. '.lock')
    end
    uv.fs_unlink(lock_path)
  end
  if not ok then
    error(updated, 0)
  end
  return updated == true
end

--- Run git command the with the objects gitdir and toplevel
--- @async
--- @param args table<any,any>
--- @param spec? Gitsigns.Git.JobSpec
--- @return string[] stdout
--- @return string? stderr
--- @return integer code
function M:command(args, spec)
  spec = spec or {}
  spec.cwd = self.toplevel

  local args0 = { '--git-dir', self.gitdir }

  if self.detached then
    -- If detached, we need to set the work tree to the toplevel so that git
    -- commands work correctly.
    args0 = vim.list_extend(args0, { '--work-tree', self.toplevel })
  end

  vim.list_extend(args0, args)

  return git_command(args0, spec)
end

--- @async
--- @return boolean
function M:trust_file_mode()
  local lines, err, code = self:command({ 'config', '--bool', '--get', 'core.filemode' }, {
    ignore_error = true,
  })
  assert(code == 0 or code == 1, err or 'Unable to read core.filemode')
  return code == 1 or lines[1] == 'true'
end

--- @async
--- @param repo Gitsigns.Repo
--- @param kind 'blob'|'tree'
--- @return string
local function empty_object(repo, kind)
  local lines, err, code = repo:command({ 'hash-object', '-t', kind, '--stdin' }, {
    stdin = '',
    ignore_error = true,
  })
  assert(code == 0, err or 'Unable to hash empty ' .. kind)
  return assert(lines[1])
end

--- @async
--- @return string
function M:empty_blob()
  self._empty_blob = self._empty_blob or empty_object(self, 'blob')
  return self._empty_blob
end

--- @async
--- @return string
function M:empty_tree()
  self._empty_tree = self._empty_tree or empty_object(self, 'tree')
  return self._empty_tree
end

--- @async
--- @param base string?
--- @param include_untracked? boolean
--- @return {path:string, oldpath?:string, deleted?:boolean}[]
function M:files_changed(base, include_untracked)
  local ret = {} --- @type {path:string, oldpath?:string, deleted?:boolean}[]

  if base and base ~= ':0' then
    local results = self:command({ 'diff', '--name-status', base })
    for _, result in ipairs(results) do
      local parts = vim.split(result, '\t', { plain = true })
      local status = parts[1]
      local path = parts[#parts]
      local renamed = status and (vim.startswith(status, 'R') or vim.startswith(status, 'C'))
      if path then
        ret[#ret + 1] = {
          path = path,
          oldpath = renamed and parts[2] or nil,
          deleted = status and vim.startswith(status, 'D') or nil,
        }
      end
    end
    if include_untracked then
      local untracked = self:command({ 'ls-files', '--others', '--exclude-standard' })
      for _, path in ipairs(untracked) do
        ret[#ret + 1] = { path = path }
      end
    end
    return ret
  end

  local results = self:command(util.flatten({
    'status',
    '--porcelain',
    '--ignore-submodules',
    include_untracked and '--untracked-files=all',
  }))

  for _, line in ipairs(results) do
    local status = line:sub(1, 2)
    local deleted = status:sub(1, 1) == 'D' or status:sub(2, 2) == 'D'
    if status:match('^.M') or deleted or (include_untracked and status == '??') then
      ret[#ret + 1] = { path = line:sub(4, -1), deleted = deleted or nil }
    end
  end
  return ret
end

--- @async
--- @param attr string
--- @param files string[]
--- @return table<string,'set'|'unset'|'unspecified'|string>
--- @return string? err
function M:check_attr(attr, files)
  local ret = {} --- @type table<string,'set'|'unset'|'unspecified'|string>

  if #files == 0 then
    return ret
  end

  for _, f in ipairs(files) do
    ret[f] = 'unspecified'
  end

  local output, err, code = self:command(
    { 'check-attr', attr, '--stdin' },
    { stdin = files, ignore_error = true }
  )

  if code ~= 0 then
    return ret, err or 'Unable to read Git attributes'
  end

  local sep = ': ' .. attr .. ': '

  for _, line in ipairs(output) do
    local parts = vim.split(line, sep, { plain = true })
    local file = parts[1]
    if file and #parts >= 2 then
      local value = table.concat(parts, sep, 2)
      ret[file] = value
    end
  end

  return ret
end

--- @async
--- @param relpath string
--- @return string? driver, string? err
--- @return table<string,boolean>? commands
function M:get_filter(relpath)
  local attrs, attr_err = self:check_attr('filter', { relpath })
  if attr_err then
    return nil, attr_err
  end

  local driver = attrs[relpath]
  if not driver or driver == 'set' or driver == 'unset' or driver == 'unspecified' then
    return
  end

  local output, err, code = self:command(
    { 'config', '--get-regexp', '^filter\\..*\\.(clean|smudge|process)$' },
    { ignore_error = true }
  )
  if code > 1 then
    return driver, err or 'Unable to read Git filter configuration'
  end

  local commands = {} --- @type table<string,boolean>
  for _, line in ipairs(output) do
    for _, kind in ipairs({ 'clean', 'smudge', 'process' }) do
      local prefix = 'filter.' .. driver .. '.' .. kind .. ' '
      if vim.startswith(line, prefix) and #line > #prefix then
        commands[kind] = true
      end
    end
  end
  if next(commands) then
    return driver, nil, commands
  end
end

--- @async
--- @param self Gitsigns.Repo
--- @param cmd string[]
--- @param encoding? string
--- @return string[] stdout, string? stderr, integer code
--- @return string[] encoded Original bytes before decoding.
local function read_text(self, cmd, encoding)
  local encoded, stderr, code = self:command(cmd, { text = false, ignore_error = true })
  local stdout = encoded

  if encoding and encoding ~= '' and encoding ~= 'utf-8' then
    -- Decode line endings with the text before splitting into UTF-8 lines.
    local text = util.iconv(table.concat(encoded, '\n'), encoding, 'utf-8')
    stdout = vim.split(text, '\n')
  end

  return stdout, stderr, code, encoded
end

--- @async
--- Read stored content without applying checkout filters.
--- @param object string
--- @param encoding? string
--- @return string[] stdout, string? stderr, integer code
--- @return string[] encoded Original bytes before decoding.
function M:get_blob_text(object, encoding)
  return read_text(self, { 'show', object }, encoding)
end

--- @async
--- Read content using the configured checkout filter for this path.
--- @param object string
--- @param relpath string
--- @param encoding? string
--- @return string[] stdout, string? stderr, string? filter
--- @return string[] encoded Original bytes before decoding.
function M:get_file_text(object, relpath, encoding)
  local filter, err, commands = self:get_filter(relpath)
  if err then
    return {}, err, filter, {}
  end

  local stdout, stderr, code, encoded
  if filter then
    -- A clean-only driver has no checkout conversion to require.
    local required = commands and (commands.smudge or commands.process)
    local cmd = util.flatten({
      required and { '-c', 'filter.' .. filter .. '.required=true' },
      'cat-file',
      '--filters',
      '--path=' .. relpath,
      object,
    })
    stdout, stderr, code, encoded = read_text(self, cmd, encoding)
  else
    stdout, stderr, code, encoded = self:get_blob_text(object, encoding)
  end

  if filter then
    if code ~= 0 then
      return {}, stderr or 'Unable to read filtered content for ' .. relpath, filter, encoded
    end
    stderr = nil
  end

  return stdout, stderr, filter, encoded
end

--- @async
--- Get version of file at revision. If the path was renamed after `revision`,
--- resolve the old path before reading the blob.
--- @param revision string
--- @param relpath string
--- @param encoding? string
--- @param missing_as_empty? boolean Use empty text when the object cannot be resolved.
--- @return string[] stdout, string? stderr, string? filter
--- @return string[] encoded Original bytes before decoding.
function M:get_revision_text(revision, relpath, encoding, missing_as_empty)
  local object = revision .. ':' .. relpath
  local stdout, stderr, filter, encoded = self:get_file_text(object, relpath, encoding)

  if
    stderr
    and (
      stderr:match(errors.e.path_does_not_exist)
      or stderr:match(errors.e.path_exist_on_disk_but_not_in)
    )
  then
    log.dprintf('%s not found in %s looking for renames', relpath, revision)
    local old_path = self:diff_rename_status(revision, true)[relpath]
      or self:log_rename_status(revision, relpath)
    if old_path then
      log.dprintf('found rename %s -> %s', old_path, relpath)
      object = revision .. ':' .. old_path
      stdout, stderr, filter, encoded = self:get_file_text(object, old_path, encoding)
    end
  end

  if stderr and missing_as_empty then
    -- A filter can write its own errors to stderr. Verify the object directly.
    local _, _, code = self:command(
      { 'rev-parse', '--verify', '--quiet', '--end-of-options', object },
      { ignore_error = true }
    )
    if code == 1 then
      return { '' }, nil, filter, { '' }
    end
  end

  return stdout, stderr, filter, encoded
end

--- @async
--- @private
--- @param info Gitsigns.RepoInfo
--- @return Gitsigns.Repo
function M._new(info)
  --- @type Gitsigns.Repo
  local self = setmetatable(info, { __index = M })
  self._lock = async.semaphore(1)
  self._refs = 0
  self.username = self:command({ 'config', 'user.name' }, { ignore_error = true })[1]

  self.commondir = get_commondir(self.gitdir)

  if config.watch_gitdir.enable then
    local head = read_head(self.gitdir)
    self.head_ref = parse_head_ref(head)
    self.head_oid = get_head_oid(self.gitdir, self.commondir)
    self._watcher = Watcher.new(self.gitdir, self.commondir)
    self._watcher:set_head_ref(self.head_ref)
    self._watcher:on_update(function()
      -- Recompute on every debounced tick. The checked-out branch can move
      -- without `HEAD` changing (e.g. `refs/heads/main` update).
      local head2 = read_head(self.gitdir)
      if not head2 then
        return
      end

      self.head_oid = get_head_oid(self.gitdir, self.commondir)
      -- Set abbrev_head to empty string if head_oid is unavailable (.e.g repo
      -- with no commits). This is consistent with `git rev-parse --abrev-ref
      -- HEAD` which returns "HEAD" in this case.
      local abbrev_head = self.head_oid and get_abbrev_head(self.gitdir, head2) or ''
      if self.abbrev_head ~= abbrev_head then
        self.abbrev_head = abbrev_head
        log.dprintf('HEAD changed, updating abbrev_head to %s', self.abbrev_head)
      end

      local head_ref = parse_head_ref(head2)
      if self.head_ref ~= head_ref then
        self.head_ref = head_ref
        self._watcher:set_head_ref(self.head_ref)
      end
    end)
  end

  return self
end

function M:has_watcher()
  return self._watcher ~= nil
end

local sem = async.semaphore(1)

--- @async
--- @param cwd? string
--- @param gitdir? string
--- @param toplevel? string
--- @return Gitsigns.Repo? repo
--- @return string? err
function M.get(cwd, gitdir, toplevel)
  --- EmmyLuaLs/emmylua-analyzer-rust#659
  --- @return Gitsigns.Repo? repo
  --- @return string? err
  return sem:with(function()
    local info, err = M.get_info(cwd, gitdir, toplevel)
    if not info then
      return nil, err
    end

    local repo = repo_cache[info.gitdir]
    if repo then
      -- Keep cached repo metadata in sync with git's current state.
      -- Without this, branch/rebase transitions can leave abbrev_head stale
      -- until a watcher callback runs.
      repo.abbrev_head = info.abbrev_head
      repo.detached = info.detached
    else
      repo = M._new(info)
      repo_cache[info.gitdir] = repo
    end
    repo:ref()
    return repo
  end)
end

local has_win_cygpath = vim.fn.has('win32') == 1 and vim.fn.executable('cygpath') == 1

--- Normalize repo discovery paths for comparisons and returned repo metadata.
--- On Windows with MSYS/Cygwin Git, convert `/c/...` style paths to mixed
--- Windows form before applying `vim.fs.normalize()`.
--- @async
--- @param path? string
--- @return string?
local function normalize_path(path)
  if not path then
    return
  end
  if has_win_cygpath then
    path = util.cygpath(path, 'mixed')
  end
  return vim.fs.normalize(path)
end

--- @async
--- @param gitdir string
--- @return string
local function infer_worktree_root(gitdir)
  -- Linked worktrees point back to their working tree's .git file.
  local dotgit = read_first_line(vim.fs.joinpath(gitdir, 'gitdir'))
  if dotgit then
    if not Path.is_abs(dotgit) then
      dotgit = vim.fs.joinpath(gitdir, dotgit)
    end
    return vim.fs.dirname(assert(normalize_path(dotgit)))
  end
  return vim.fs.dirname(gitdir)
end

--- @async
--- @param gitdir string
--- @param head_str string
--- @param cwd string
--- @return string
local function process_abbrev_head(gitdir, head_str, cwd)
  if head_str ~= 'HEAD' then
    return head_str
  end

  local short_sha = git_command({ 'rev-parse', '--short', 'HEAD' }, {
    ignore_error = true,
    cwd = cwd,
  })[1] or ''

  -- Make tests easier
  if short_sha ~= '' and log.debug_mode() then
    short_sha = 'HEAD'
  end

  if is_rebasing(gitdir) then
    return short_sha .. '(rebasing)'
  end

  return short_sha
end

--- @async
--- @param dir? string
--- @param gitdir? string
--- @param worktree? string
--- @return Gitsigns.RepoInfo? info, string? err
function M.get_info(dir, gitdir, worktree)
  -- Does git rev-parse have --absolute-git-dir, added in 2.13:
  --    https://public-inbox.org/git/20170203024829.8071-16-szeder.dev@gmail.com/
  local has_abs_gd = check_version(2, 13)

  -- Wait for internal scheduler to settle before running command (#215)
  async.schedule()

  if dir and not uv.fs_stat(dir) then
    -- Cwd can be deleted externally, so check if it exists (see #1331)
    log.dprintf("dir '%s' does not exist", dir)
    return
  end

  -- Explicitly fallback to env vars for better debug
  gitdir = gitdir or vim.env.GIT_DIR
  worktree = worktree or vim.env.GIT_WORK_TREE
  if gitdir and not worktree then
    -- Redirected `.git` files (for example submodules) store the real working
    -- tree in `core.worktree`.
    local core_worktree = trim(git_command({ '--git-dir', gitdir, 'config', 'core.worktree' }, {
      ignore_error = true,
    })[1])
    if core_worktree then
      worktree = Path.is_abs(core_worktree) and core_worktree
        or vim.fs.joinpath(gitdir, core_worktree)
    else
      worktree = infer_worktree_root(gitdir)
    end
  end

  -- gitdir and worktree must be provided together from `man git`:
  -- > Specifying the location of the ".git" directory using this option (or GIT_DIR environment
  -- > variable) turns off the repository discovery that tries to find a directory with ".git"
  -- > subdirectory (which is how the repository and the top-level of the working tree are
  -- > discovered), and tells Git that you are at the top level of the working tree. If you are
  -- > not at the top-level directory of the working tree, you should tell Git where the
  -- > top-level of the working tree is, with the --work-tree=<path> option (or GIT_WORK_TREE
  -- > environment variable)
  local stdout, stderr, code = git_command(
    util.flatten({
      gitdir and { '--git-dir', gitdir },
      worktree and { '--work-tree', worktree },
      'rev-parse',
      '--show-toplevel',
      has_abs_gd and '--absolute-git-dir' or '--git-dir',
      '--abbrev-ref',
      'HEAD',
    }),
    {
      ignore_error = true,
      -- Worktree may be a relative path, so don't set cwd when it is provided.
      cwd = not worktree and dir or nil,
    }
  )

  -- If the repo has no commits yet, rev-parse will fail. Ignore this error.
  if code > 0 and stderr and stderr:match(errors.e.ambiguous_head) then
    code = 0
  end

  if code > 0 then
    return nil, string.format('got stderr: %s', stderr or '')
  end

  if #stdout < 3 then
    return nil, string.format('incomplete stdout: %s', table.concat(stdout, '\n'))
  end
  --- @cast stdout [string, string, string]

  local toplevel_r = assert(normalize_path(stdout[1]))
  local gitdir_r = assert(normalize_path(stdout[2]))
  dir = normalize_path(dir)
  gitdir = normalize_path(gitdir)

  -- On windows, git will emit paths with `/` but dir may contain `\` so need to
  -- normalize.
  if gitdir and dir and vim.startswith(dir, gitdir_r) then
    -- Allow repository resolution for files inside an explicit gitdir (for
    -- example COMMIT_EDITMSG in submodules with redirected `.git` files).
    dir = nil
  end

  if dir and not vim.startswith(dir, toplevel_r) then
    log.dprintf("'%s' is outside worktree '%s'", dir, toplevel_r)
    -- outside of worktree
    return
  end

  if not has_abs_gd then
    gitdir_r = assert(normalize_path(uv.fs_realpath(gitdir_r)))
  end

  if gitdir and not worktree and gitdir ~= gitdir_r then
    log.eprintf('expected gitdir to be %s, got %s', gitdir, gitdir_r)
  end

  return {
    toplevel = toplevel_r,
    gitdir = gitdir_r,
    abbrev_head = process_abbrev_head(gitdir_r, stdout[3], toplevel_r),
    detached = gitdir_r ~= assert(normalize_path(vim.fs.joinpath(toplevel_r, '.git'))),
  }
end

--- @class (exact) Gitsigns.Repo.LsTree.Result
--- @field relpath string
--- @field mode_bits string
--- @field object_name string
--- @field object_type 'blob'|'tree'|'commit'

--- @async
--- @param path string
--- @param revision string
--- @return Gitsigns.Repo.LsTree.Result? info
--- @return string? err
function M:ls_tree(path, revision)
  local results, stderr, code = self:command({
    'ls-tree',
    revision,
    '--',
    path,
  }, { ignore_error = true })

  if code > 0 then
    return nil, stderr or tostring(code)
  end

  local res = results[1]

  if not res then
    -- Not found, see if it was renamed
    log.dprintf('%s not found in %s looking for renames', path, revision)
    local old_path = self:diff_rename_status(revision, true)[path]
    if old_path then
      log.dprintf('found rename %s -> %s', old_path, path)
      return self:ls_tree(old_path, revision)
    end

    -- The revision is valid but may predate the file.
    return
  end

  local info, relpath = unpack(vim.split(res, '\t'))
  assert(info and relpath)
  local mode_bits, object_type, object_name = unpack(vim.split(info, '%s+'))
  --- @cast object_type 'blob'|'tree'|'commit'

  return {
    relpath = relpath,
    mode_bits = assert(mode_bits),
    object_name = assert(object_name),
    object_type = object_type,
  }
end

--- @class (exact) Gitsigns.Repo.LsFiles.Result
--- @field relpath? string nil if file is not in working tree
--- @field mode_bits? string
--- @field object_name? string nil if file is untracked
--- @field object_missing? true File is missing from the selected revision
--- @field normalize_crlf? 'text'|'auto' Git's line-ending conversion for this file
--- @field has_conflicts? true

--- @async
--- @param repo Gitsigns.Repo
--- @return boolean
local function autocrlf_enabled(repo)
  local output = repo:command(
    { 'config', '--null', '--get-regexp', '^core\\.autocrlf$' },
    { ignore_error = true, text = false }
  )
  local entries = vim.split(table.concat(output, '\n'), '\0', { plain = true, trimempty = true })
  local entry = entries[#entries]
  if not entry then
    return false
  end
  if entry == 'core.autocrlf' then
    -- A key without a value means true; an explicitly empty value means false.
    return true
  end

  -- Git separates the key and value with a newline.
  local value = entry:sub(#'core.autocrlf\n' + 1):lower()
  if value == 'input' or value == 'true' or value == 'yes' or value == 'on' then
    return true
  end

  -- Git has already validated the config in ls-files. Numeric values may have
  -- a unit suffix, which does not affect whether they are zero.
  local number = tonumber((value:gsub('[kmg]$', ''))) or 0
  return number ~= 0
end

--- @async
--- Get information about files in the index and the working tree
--- @param file string
--- @return Gitsigns.Repo.LsFiles.Result? info
--- @return string? err
function M:ls_files(file)
  local has_eol = check_version(2, 9)

  -- --others + --exclude-standard means ignored files won't return info, but
  -- untracked files will. Unlike file_info_tree which won't return untracked
  -- files.
  local results, stderr, code = self:command(
    util.flatten({
      '--literal-pathspecs',
      'ls-files',
      '--stage',
      '--others',
      '--exclude-standard',
      has_eol and '--eol',
      '--',
      file,
    }),
    { ignore_error = true }
  )

  -- ignore_error for the cases when we run:
  --    git ls-files --others exists/nonexist
  if code > 0 then
    -- A path outside the worktree is not attachable, but it should not surface
    -- as an error (for example COMMIT_EDITMSG in redirected `.git` layouts).
    if stderr and stderr:match(errors.e.path_is_outside_worktree) then
      return
    end
    if not stderr or not stderr:match(errors.e.path_does_not_exist) then
      return nil, stderr or tostring(code)
    end
  end

  local relpath_idx = has_eol and 2 or 1

  local result = {}
  for _, line in ipairs(results) do
    local parts = vim.split(line, '\t')
    local eol_info --- @type string?
    if #parts > relpath_idx then -- tracked file
      local attrs = vim.split(assert(parts[1]), '%s+')
      local stage = tonumber(attrs[3])
      if stage <= 1 then
        result.mode_bits = attrs[1]
        result.object_name = attrs[2]
      else
        result.has_conflicts = true
      end

      result.relpath = parts[relpath_idx + 1]
      eol_info = parts[2]
    else -- untracked file
      result.relpath = parts[relpath_idx]
      eol_info = parts[1]
    end

    if has_eol then
      local eol = vim.split(assert(eol_info), '%s+')
      -- `--eol` reports attributes for tracked and untracked files alike.
      -- For auto detection, Git preserves an index that already contains CRLF.
      local index_eol, text_attr = eol[1], eol[3]
      if text_attr == 'attr/text' then
        result.normalize_crlf = 'text'
      elseif index_eol ~= 'i/crlf' and index_eol ~= 'i/mixed' then
        if text_attr == 'attr/text=auto' or (text_attr == 'attr/' and autocrlf_enabled(self)) then
          result.normalize_crlf = 'auto'
        end
      end
    end
  end

  return result
end

--- @param revision? string
--- @return boolean
function M.from_tree(revision)
  return revision ~= nil and not vim.startswith(revision, ':')
end

--- @async
--- @param file string
--- @param revision? string
--- @return Gitsigns.Repo.LsFiles.Result? info
--- @return string? err
function M:file_info(file, revision)
  -- Git runs from toplevel. Relative pathspecs avoid MSYS rewriting absolute paths.
  if Path.is_abs(file) then
    file = vim.fs.relpath(self.toplevel, assert(normalize_path(file))) or file
  end

  if M.from_tree(revision) then
    local info, err = self:ls_tree(file, assert(revision))
    if err then
      return nil, err
    end

    if info and info.object_type == 'blob' then
      local worktree_info = self:ls_files(file)
      return {
        relpath = info.relpath,
        mode_bits = info.mode_bits,
        object_name = info.object_name,
        normalize_crlf = worktree_info and worktree_info.normalize_crlf,
      }
    end

    if not info then
      local worktree_info, err2 = self:ls_files(file)
      if err2 or not worktree_info or not worktree_info.relpath then
        return nil, err2
      end

      -- Keep current path metadata for tracked-file handling, but mark the
      -- selected base as empty.
      worktree_info.object_missing = true
      return worktree_info
    end
  else
    return self:ls_files(file)
  end
end

--- @async
--- @param mode_bits string? Required when writing an object.
--- @param object string? Remove the index entry when nil.
--- @param path string
--- @param add? boolean
--- @param env? table<string, string>
--- @return string? err
function M:update_index(mode_bits, object, path, add, env)
  local args = object
      and util.flatten({
        'update-index',
        add and '--add',
        '--cacheinfo',
        ('%s,%s,%s'):format(assert(mode_bits), object, path),
      })
    or { 'update-index', '--force-remove', '--', path }
  local _, err, code = self:command(args, { ignore_error = true, env = env })
  if code ~= 0 then
    return err or 'Unable to update the index'
  end
end

--- @class (exact) Gitsigns.IndexEntry
--- @field kind 'absent'|'blob'|'intent_to_add'
--- @field oid? string
--- @field mode? string

--- @async
--- @param repo Gitsigns.Repo
--- @param path string
--- @param oid string
--- @param env? table<string, string>
--- @return boolean
local function is_intent_to_add(repo, path, oid, env)
  -- Intent-to-add entries store the empty blob. Comparing the index with
  -- an empty tree exposes any real entry, even when its worktree file is gone.
  if oid ~= repo:empty_blob() then
    return false
  end
  local _, err, code = repo:command({
    '--literal-pathspecs',
    'diff',
    '--cached',
    '--no-ext-diff',
    '--quiet',
    '--ita-invisible-in-index',
    repo:empty_tree(),
    '--',
    path,
  }, { ignore_error = true, env = env })
  assert(code == 0 or code == 1, err or 'Unable to check intent-to-add status')
  return code == 0
end

--- @async
--- @param path string
--- @param env? table<string, string>
--- @return Gitsigns.IndexEntry? entry Nil for an unmerged path.
function M:index_entry(path, env)
  local lines, err, code = self:command({
    '--literal-pathspecs',
    'ls-files',
    '--stage',
    '-z',
    '--',
    path,
  }, { text = false, ignore_error = true, env = env })
  assert(code == 0, err or 'Unable to read the index entry')

  for record in table.concat(lines, '\n'):gmatch('[^%z]+') do
    local mode, oid, stage, file = record:match('^(%d+) (%x+) (%d)\t(.*)$')
    if file == path then
      if stage == '0' then
        local kind = is_intent_to_add(self, path, assert(oid), env) and 'intent_to_add' or 'blob'
        return { kind = kind, oid = oid, mode = mode }
      end
      return
    end
  end
  return { kind = 'absent' }
end

--- Validate and replace one entry while holding Git's index lock.
--- @async
--- @param path string
--- @param expected Gitsigns.IndexEntry
--- @param replacement Gitsigns.IndexEntry
--- @param validate? async fun(): string? Check a caller precondition before writing.
--- @return boolean updated
--- @return string? err Nil when the expected entry no longer matches.
function M:replace_index_entry(path, expected, replacement, validate)
  local ok, updated = pcall(edit_index, self, function(env)
    local current = self:index_entry(path, env)
    if not current or not vim.deep_equal(current, expected) then
      return false
    end

    local failure = validate and validate()
    if failure then
      error(failure, 0)
    end
    local oid = replacement.kind == 'blob' and assert(replacement.oid) or nil
    local write_err = self:update_index(replacement.mode, oid, path, current.kind == 'absent', env)
    assert(not write_err, write_err)
    if replacement.kind == 'intent_to_add' then
      local chmod = replacement.mode == '100755' and '+x' or '-x'
      local _, err, code = self:command({
        '--literal-pathspecs',
        'add',
        '--intent-to-add',
        '--force',
        '--chmod=' .. chmod,
        '--',
        path,
      }, { ignore_error = true, env = env })
      assert(code == 0, err or 'Unable to restore intent-to-add entry')
    end
    return true
  end)
  if not ok then
    return false, tostring(updated)
  end
  return updated
end

--- @async
--- @param path? string Apply clean filters for this path when given.
--- @param lines string[]
--- @param encoding? string Encode UTF-8 lines with this file encoding before cleaning.
--- @param write? boolean Store the object unless false.
--- @return string? object, string? err
function M:hash_object(path, lines, encoding, write)
  -- Concatenate the lines into a single string to ensure EOL
  -- is respected
  local text = table.concat(lines, '\n')
  if encoding and encoding ~= '' then
    text = util.iconv(text, 'utf-8', encoding)
  end
  local filter, err, commands
  if path then
    filter, err, commands = self:get_filter(path)
    if err then
      return nil, err
    end
  end

  -- Require clean to succeed, while allowing ordinary line-ending warnings.
  local required = commands and (commands.clean or commands.process)

  local stdout, stderr, code = self:command(
    util.flatten({
      filter and required and { '-c', 'filter.' .. filter .. '.required=true' },
      'hash-object',
      write ~= false and '-w',
      path and { '--path', path },
      '--stdin',
    }),
    { stdin = text, ignore_error = true }
  )

  if code ~= 0 or not stdout[1] then
    return nil, stderr or 'Unable to hash file content'
  end

  return stdout[1]
end

--- @param line string?
--- @return string? status
--- @return string? path
--- @return string? path2
local function parse_name_status_line(line)
  if not line then
    return
  end

  local parts = vim.split(line, '\t', { plain = true })
  if #parts < 2 then
    return
  end

  local status = parts[1]
  if not status then
    return
  end

  if vim.startswith(status, 'R') or vim.startswith(status, 'C') then
    return status, parts[2], parts[3]
  end

  return status, parts[2]
end

--- @async
--- @param revision string
--- @param path string
--- @return string?
function M:log_rename_status(revision, path)
  local out = self:command({
    'log',
    '--follow',
    '--name-status',
    '--diff-filter=R',
    '--format=',
    revision .. '..HEAD',
    '--',
    path,
  })
  local _, old_path = parse_name_status_line(out[#out])
  return old_path
end

--- @async
--- @param revision? string
--- @param invert? boolean
--- @return table<string,string>
function M:diff_rename_status(revision, invert)
  local out = self:command({
    'diff',
    '--name-status',
    '--find-renames',
    '--find-copies',
    '--cached',
    revision,
  })
  local ret = {} --- @type table<string,string>
  for _, l in ipairs(out) do
    local stat, orig_file, new_file = parse_name_status_line(l)
    if stat and vim.startswith(stat, 'R') and orig_file and new_file then
      if invert then
        ret[new_file] = orig_file
      else
        ret[orig_file] = new_file
      end
    end
  end
  return ret
end

return M
