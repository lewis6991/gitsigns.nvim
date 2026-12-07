local util = require('gitsigns.util')
local api = vim.api
local M = {}

--- @class (exact) Gitsigns.RevisionFormat
--- @field buffer string Buffer 'fileformat' when the revision was read.
--- @field text 'unix'|'dos' Line endings removed for display and restored for writes.
--- @field filter? string Checkout filter used to populate this view.

--- Set the full revision text after it has been decoded to UTF-8.
--- @param bufnr integer
--- @param text string[]
--- @param encoding string
--- @param fileformat 'unix'|'dos' Line endings in the input text.
local function set_revision_text(bufnr, text, encoding, fileformat)
  vim.bo[bufnr].fileencoding = encoding

  local lines
  if fileformat == 'dos' then
    lines = util.strip_cr(text, text[#text] ~= '')
  else
    lines = vim.deepcopy(text)
  end

  local utf8_bom = '\239\187\191'
  local first_line = lines[1]
  if first_line and vim.startswith(first_line, utf8_bom) then
    vim.bo[bufnr].bomb = true
    lines[1] = first_line:sub(#utf8_bom + 1)
  else
    vim.bo[bufnr].bomb = false
  end

  if lines[#lines] == '' then
    lines[#lines] = nil
  else
    vim.bo[bufnr].eol = false
  end
  api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

--- @param bufnr integer
--- @param text string[]
local function decode(bufnr, text)
  -- Use Neovim's file reader to detect encoding, line endings, and the BOM.
  local path = vim.fn.tempname()
  local ok, err = pcall(function()
    vim.fn.writefile(text, path, 'b')
    api.nvim_buf_call(bufnr, function()
      api.nvim_buf_set_lines(bufnr, 0, -1, false, { '' })
      vim.cmd('silent noautocmd keepalt 0read ++edit ' .. vim.fn.fnameescape(path))

      -- :read leaves the empty buffer's original line after the inserted text.
      api.nvim_buf_set_lines(bufnr, -2, -1, false, {})
    end)
  end)

  vim.fn.delete(path)
  if not ok then
    error(err)
  end
end

--- Set revision text, using the source encoding when it is known.
--- @param bufnr integer
--- @param text string[]
--- @param bcache? Gitsigns.CacheEntry
--- @param relpath? string
--- @param filter? string
--- @return 'unix'|'dos' text_format
function M.populate(bufnr, text, bcache, relpath, filter)
  local bo = vim.bo[bufnr]
  local modifiable = bo.modifiable
  local same_file = bcache and relpath == bcache.git_obj.relpath
  bo.modifiable = true
  bo.fileformat = bcache and same_file and vim.bo[bcache.bufnr].fileformat
    or (text[1] and text[1]:sub(-1) == '\r' and 'dos' or 'unix')

  local text_format --- @type 'unix'|'dos'
  if bcache then
    -- Keep mixed endings and literal CR so editable index buffers can restore their bytes.
    local dos = (filter or bo.fileformat == 'dos')
      and util.is_dos(text)
      and (filter or not same_file or bcache:compare_fileformat(text) == 'dos')
    text_format = dos and 'dos' or 'unix'
    set_revision_text(bufnr, text, bcache.git_obj.encoding, text_format)
  else
    decode(bufnr, text)
    text_format = bo.fileformat --[[@as 'unix'|'dos']]
  end

  bo.modifiable = modifiable
  bo.modified = false
  return text_format
end

--- Set the filetype when detection is available for this diff buffer.
--- @param bufnr integer
--- @param path? string
function M.set_filetype(bufnr, path)
  local ok, filetype = pcall(vim.filetype.match, { buf = bufnr, filename = path })
  if ok then
    vim.bo[bufnr].filetype = filetype or ''
  end
end

--- @param mode string
--- @param worktree boolean
function M.is_special(mode, worktree)
  return mode == '000000' or mode == '160000' or (worktree and mode == '120000')
end

--- Read the live gitlink as Git displays it, including any reported dirty state.
--- @async
--- @param repo Gitsigns.Repo
--- @param path string
--- @param oid string Fallback when the nested repository is unavailable.
--- @return string
local function worktree_gitlink(repo, path, oid)
  local diff = repo:command({
    'diff',
    '--submodule=short',
    '--unified=0',
    '--no-ext-diff',
    '--no-textconv',
    '--',
    path,
  }, { ignore_error = true })
  for _, line in ipairs(diff) do
    local commit = line:match('^%+Subproject commit (%S+)$')
    if commit then
      return commit
    end
  end

  -- Untracked repositories and gitlinks without a working-tree diff still show HEAD.
  local absolute = vim.fs.joinpath(repo.toplevel, path)
  local subrepo = require('gitsigns.git.repo').get(absolute)
  if subrepo then
    if subrepo.toplevel == absolute then
      local head, _, code = subrepo:command(
        { 'rev-parse', '--verify', 'HEAD' },
        { ignore_error = true }
      )
      oid = code == 0 and assert(head[1]) or '(unborn)'
    end
    subrepo:unref()
  end
  return oid
end

--- Read a Git entry that cannot be represented by an ordinary file buffer.
--- @async
--- @param repo Gitsigns.Repo
--- @param path string
--- @param mode string
--- @param oid string
--- @param worktree boolean
--- @return string[]?
function M.read_special(repo, path, mode, oid, worktree)
  if mode == '000000' then
    return {}
  elseif mode == '160000' then
    return { 'Subproject commit ' .. (worktree and worktree_gitlink(repo, path, oid) or oid) }
  elseif worktree and mode == '120000' then
    -- Git compares the link target rather than the file it points to.
    local link = vim.uv.fs_readlink(vim.fs.joinpath(repo.toplevel, path))
    if link then
      return vim.split(link, '\n', { plain = true })
    end
  end
end

--- Identify a live working file. Reading it still uses saved disk contents.
--- @param path string
--- @param mode string
--- @return Gitsigns.DiffSource
function M.worktree(path, mode)
  return { kind = mode == '000000' and 'missing' or 'worktree', path = path, mode = mode, oid = '' }
end

--- Read saved content. This never loads or changes a user's file buffer.
--- @async
--- @param repo Gitsigns.Repo
--- @param source Gitsigns.DiffSource
--- @return string[] text
--- @return string? filter
function M.read(repo, source)
  local worktree = source.kind == 'worktree'
  local special = M.read_special(repo, source.path, source.mode, source.oid, worktree)
  if special then
    if source.mode == '160000' then
      special[#special + 1] = ''
    end
    return special
  end

  if worktree then
    local filter, err = repo:get_filter(source.path)
    assert(not err, err)
    return vim.fn.readfile(vim.fs.joinpath(repo.toplevel, source.path), 'b'), filter
  end

  if source.oid:find('[^0]') then
    local text, err, filter = repo:get_file_text(source.oid, source.path)
    assert(not err, err)
    return text, filter
  end
  return {}
end

--- Compare decoded saved text using Git's checkout and line-ending policy.
--- @async
--- @param repo Gitsigns.Repo
--- @param source Gitsigns.DiffSource
--- @param buf integer
--- @param filter? string
--- @return string[]
function M.comparison_lines(repo, source, buf, filter)
  local lines = util.buf_lines(buf)
  if source.kind ~= 'worktree' or filter or not vim.startswith(source.mode, '100') then
    return lines
  end

  -- Mixed endings can be read as unix. Inspect the bytes, not 'fileformat'.
  local crlf = false
  for i, line in ipairs(lines) do
    if i < #lines and vim.endswith(line, '\r') then
      crlf = true
      break
    end
  end
  if not crlf then
    return lines
  end
  local info = repo:ls_files(source.path)
  local mode = info and info.normalize_crlf
  if mode then
    local encoded, decoded = util.buf_lines(buf, true)
    local encoding = vim.bo[buf].fileencoding
    if require('gitsigns.git').should_normalize_crlf(encoded, decoded, encoding, mode) then
      return util.strip_cr(decoded, decoded[#decoded] ~= '')
    end
  end
  return lines
end

return M
