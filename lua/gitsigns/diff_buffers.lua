local api = vim.api
local async = require('gitsigns.async')
local cache = require('gitsigns.cache').cache
local manager = require('gitsigns.manager')
local message = require('gitsigns.message')
local Sources = require('gitsigns.diff_sources')
local Status = require('gitsigns.status')
local util = require('gitsigns.util')
local M = {}
local pending_reads = {} --- @type table<string, Gitsigns.async.Event>

--- @class Gitsigns.DiffBufferRef
--- @field refs integer
--- @field bufhidden ''|'hide'|'unload'|'delete'|'wipe'
--- @field loaded boolean
--- @field created boolean
--- @type table<integer, Gitsigns.DiffBufferRef>
local refs = {}

--- Dispose of a newly created buffer from an abandoned read.
--- @param buf integer?
--- @param created boolean?
local function discard(buf, created)
  if
    buf
    and created
    and not refs[buf]
    and api.nvim_buf_is_valid(buf)
    and #vim.fn.win_findbuf(buf) == 0
  then
    api.nvim_buf_delete(buf, { force = true })
  end
end

--- Keep a buffer loaded until the last view using it closes.
--- @param buf integer
--- @param created? boolean
--- @param loaded? boolean
local function retain(buf, created, loaded)
  local ref = refs[buf]
  if not ref then
    ref = {
      refs = 0,
      bufhidden = vim.bo[buf].bufhidden,
      loaded = loaded or false,
      created = created or false,
    }
    refs[buf] = ref
  end
  ref.refs = ref.refs + 1
  vim.bo[buf].bufhidden = 'hide'
end

--- Restore the original buffer policy once no view retains it.
--- @param buf integer
--- @param keep? boolean The buffer is about to be reused by another layout.
local function release(buf, keep)
  local ref = refs[buf]
  ref.refs = ref.refs - 1
  if ref.refs > 0 then
    return
  end
  refs[buf] = nil
  if not api.nvim_buf_is_valid(buf) then
    return
  end

  -- Preserve later user changes to buffer policy, text, or window placement.
  if vim.bo[buf].bufhidden == 'hide' then
    vim.bo[buf].bufhidden = ref.bufhidden
  end
  if not keep and not ref.loaded and not vim.bo[buf].modified and #vim.fn.win_findbuf(buf) == 0 then
    api.nvim_buf_delete(buf, { unload = not ref.created })
  end
end

--- @param name string
--- @return integer?
local function find_buffer(name)
  -- bufnr() can interpret a name as a pattern when there is no exact match.
  return util.bufexists(name) and vim.fn.bufnr(name) or nil
end

--- @async
--- @param repo Gitsigns.Repo
--- @param dbufnr integer
--- @param base string?
--- @param relpath string
--- @param bufnr integer?
local function bufread(repo, dbufnr, base, relpath, bufnr)
  local bcache = bufnr and cache[bufnr]
  local text --- @type string[]
  local filter --- @type string?
  local compare_text = bcache and not bcache.file_mode and bcache.compare_text

  if
    bcache
    and base == bcache.git_obj.revision
    and relpath == bcache.git_obj.relpath
    and compare_text
  then
    text = compare_text
    filter = bcache.compare_filter
  else
    local err
    text, err, filter =
      repo:get_revision_text(base or ':0', relpath, bcache and bcache.git_obj.encoding)
    if err then
      error(err, 2)
    end
    async.schedule()
    if not api.nvim_buf_is_valid(dbufnr) then
      return
    end
  end

  local text_format = Sources.populate(dbufnr, text, bcache, relpath, filter)
  vim.b[dbufnr].gitsigns_revision_format = {
    buffer = vim.bo[dbufnr].fileformat,
    text = text_format,
    filter = filter,
  }
  Sources.set_filetype(dbufnr)
  Status.update(dbufnr, { head = base })

  -- TODO(lewis6991): make this blocking
  require('gitsigns.attach').attach({
    bufnr = dbufnr,
    trigger = 'BufReadCmd',
    ctx = not bufnr and {
      file = relpath,
      base = base,
      gitdir = repo.gitdir,
      toplevel = repo.toplevel,
    } or nil,
  })
end

--- @async
--- @param bufnr integer?
--- @param dbufnr integer
local function bufwrite(bufnr, dbufnr)
  -- The source can be a historical buffer that was wiped when the index opened.
  if
    not bufnr
    or not cache[bufnr]
    or (cache[dbufnr] and cache[bufnr].git_obj.relpath ~= cache[dbufnr].git_obj.relpath)
  then
    bufnr = dbufnr
  end

  local bcache = assert(cache[bufnr])
  local repo = bcache.git_obj.repo
  local relpath = assert(bcache.git_obj.relpath)
  local format = vim.b[dbufnr].gitsigns_revision_format --[[@as Gitsigns.RevisionFormat]]
  local filter, err = repo:get_filter(relpath)
  if err or filter ~= format.filter then
    message.error('%s', err or 'Git filter changed; reload the index buffer before writing')
    return
  end

  -- An explicit format change uses Git's normal conversion rules when written.
  local fileformat = format.buffer == vim.bo[dbufnr].fileformat and format.text or nil
  local contents = util.buf_lines(dbufnr, true, fileformat)
  local write_err = repo:lock(function()
    return bcache.git_obj:stage_lines(contents, filter ~= nil or fileformat == nil)
  end)

  if write_err then
    message.error('%s', write_err)
    return
  end

  async.schedule()
  if api.nvim_buf_is_valid(dbufnr) then
    vim.bo[dbufnr].modified = false
  end
  manager.refresh_file(repo, relpath)
end

--- @async
--- Create a gitsigns buffer for a certain revision of a file
--- @param repo Gitsigns.Repo
--- @param base string?
--- @param relpath string
--- @param bufnr integer? Source buffer for the encoding and comparison cache.
--- @return integer? bufnr Buffer number
--- @return boolean? created Whether a new buffer was created.
--- @return boolean? loaded Whether the buffer was already loaded.
local function revision_buffer(repo, base, relpath, bufnr)
  base = util.norm_base(base or (bufnr and assert(cache[bufnr]).git_obj.revision))

  local bufname = ('gitsigns://%s//%s:%s'):format(repo.gitdir, base or ':0', relpath)

  -- Neovim marks a new scratch buffer loaded before its Git read finishes.
  while pending_reads[bufname] do
    pending_reads[bufname]:wait()
  end

  -- Editable index buffers already have a BufReadCmd to reload them.
  local dbuf = find_buffer(bufname)
  local loaded = dbuf ~= nil and api.nvim_buf_is_loaded(dbuf)
  if dbuf and (loaded or vim.bo[dbuf].buftype == 'acwrite') then
    return dbuf, false, loaded
  end

  local created = not dbuf
  dbuf = dbuf or api.nvim_create_buf(false, true)
  local ready = async.event()
  pending_reads[bufname] = ready
  local ok, err = pcall(function()
    if created then
      -- Reloads must preserve retention by a panel or unified view.
      vim.bo[dbuf].bufhidden = 'wipe'
      api.nvim_buf_set_name(dbuf, bufname)
    end

    bufread(repo, dbuf, base, relpath, bufnr)
  end)
  if not ok then
    message.error(err --[[@as string]])
    async.schedule()
  end

  -- Let the first caller retain the finished buffer or discard its read.
  vim.schedule(function()
    pending_reads[bufname] = nil
    ready:set()
  end)

  if not ok then
    -- A failed reload must not delete a buffer that already belonged to the user.
    if api.nvim_buf_is_valid(dbuf) then
      if created then
        discard(dbuf, true)
      else
        vim.bo[dbuf].modifiable = false
      end
    end
    return
  end
  if not api.nvim_buf_is_loaded(dbuf) then
    return
  end

  -- Index buffers write back to Git; historical revisions remain read-only.
  if not util.norm_base(base) then
    vim.bo[dbuf].buftype = 'acwrite'

    api.nvim_create_autocmd('BufReadCmd', {
      group = 'gitsigns',
      buffer = dbuf,
      callback = function()
        async.run(bufread, repo, dbuf, base, relpath, bufnr):raise_on_error()
      end,
    })

    api.nvim_create_autocmd('BufWriteCmd', {
      group = 'gitsigns',
      buffer = dbuf,
      callback = function()
        async.run(bufwrite, bufnr, dbuf):raise_on_error()
      end,
    })
  else
    vim.bo[dbuf].buftype = 'nowrite'
    vim.bo[dbuf].modifiable = false
  end

  return dbuf, created, false
end

--- Open an immutable index snapshot for the diff panel.
--- @async
--- @param repo Gitsigns.Repo
--- @param oid string
--- @param relpath string
--- @return integer? buf
--- @return boolean? created
--- @return boolean? loaded
local function blob_buffer(repo, oid, relpath)
  local name = ('gitsigns-blob://%s//%s:%s'):format(repo.gitdir, oid, relpath)
  local buf = find_buffer(name)
  if buf and api.nvim_buf_is_loaded(buf) then
    return buf, false, true
  end

  -- Read before publishing a buffer. Another panel may finish the same read first.
  local text, err = repo:get_file_text(oid, relpath)
  async.schedule()
  buf = find_buffer(name)
  if buf and api.nvim_buf_is_loaded(buf) then
    return buf, false, true
  end
  if err then
    message.error('%s', err)
    return
  end

  local created = not buf
  buf = buf or api.nvim_create_buf(false, true)
  local ok, read_err = pcall(Sources.populate, buf, text)
  if not api.nvim_buf_is_valid(buf) then
    return
  end

  local bo = vim.bo[buf]
  bo.modifiable = false
  if not ok then
    discard(buf, created)
    message.error(read_err --[[@as string]])
    return
  end

  bo.buftype = 'nowrite'
  if created then
    bo.bufhidden = 'wipe'
    api.nvim_buf_set_name(buf, name)
  end
  Sources.set_filetype(buf)
  Status.update(buf, { head = oid })
  return buf, created, false
end

--- One owner's reference. Releasing it twice is harmless.
--- @class Gitsigns.BufferHandle
--- @field buf integer
--- @field loaded boolean
--- @field release fun(self: Gitsigns.BufferHandle, keep?: boolean)

--- @param buf integer
--- @param created? boolean
--- @param loaded? boolean
--- @return Gitsigns.BufferHandle
function M.hold(buf, created, loaded)
  retain(buf, created, loaded)
  local released = false
  return {
    buf = buf,
    loaded = loaded or false,
    release = function(_, keep)
      if not released then
        released = true
        release(buf, keep)
      end
    end,
  }
end

--- Open a named Git revision. Index revisions remain editable.
--- @async
--- @param repo Gitsigns.Repo
--- @param base string?
--- @param path string
--- @param source_buf? integer Encoding/cache source for diffthis and show.
--- @return Gitsigns.BufferHandle?
function M.revision(repo, base, path, source_buf)
  local buf, created, loaded = revision_buffer(repo, base, path, source_buf)
  if buf then
    return M.hold(buf, created, loaded)
  end
end

--- Immutable synthetic contents have content-based identity, not a fake Git ref.
--- @param repo Gitsigns.Repo
--- @param path string
--- @param lines string[] Decoded display lines.
--- @return Gitsigns.BufferHandle
function M.snapshot(repo, path, lines)
  local key = vim.fn.sha256(vim.inspect(lines))
  local name = ('gitsigns-snapshot://%s//%s:%s'):format(repo.gitdir, key, path)
  local buf = find_buffer(name)
  if buf and api.nvim_buf_is_loaded(buf) then
    return M.hold(buf, false, true)
  end

  local created = not buf
  buf = buf or api.nvim_create_buf(false, true)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  Sources.set_filetype(buf, path)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buftype = 'nowrite'
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  api.nvim_buf_set_name(buf, name)
  return M.hold(buf, created, false)
end

--- Materialize a source for a full-file view, preserving live unsaved edits.
--- By default blob sources are immutable. follow_revision=true reopens their revision
--- selector, including an editable index buffer, instead of the captured OID.
--- @async
--- @param repo Gitsigns.Repo
--- @param source Gitsigns.DiffSource
--- @param opts? {follow_revision?: boolean}
--- @return Gitsigns.BufferHandle?
function M.open(repo, source, opts)
  local worktree = source.kind == 'worktree'
  local special = Sources.is_special(source.mode, worktree)
  if special then
    local text = Sources.read_special(repo, source.path, source.mode, source.oid, worktree)
    if text then
      return M.snapshot(repo, source.path, text)
    end
  end

  if worktree then
    local path = vim.fs.joinpath(repo.toplevel, source.path)
    if special then
      -- With core.symlinks=false Git checks out the link target as text.
      local stat = vim.uv.fs_lstat(path)
      if not stat or stat.type ~= 'file' then
        return
      end
    end
    local buf = vim.fn.bufadd(path)
    local loaded = api.nvim_buf_is_loaded(buf)
    vim.fn.bufload(buf)
    vim.bo[buf].buflisted = true
    return M.hold(buf, false, loaded)
  elseif opts and opts.follow_revision and source.revision then
    return M.revision(repo, source.revision, source.path)
  else
    local buf, created, loaded = blob_buffer(repo, source.oid, source.path)
    if buf then
      return M.hold(buf, created, loaded)
    end
  end
end

return M
