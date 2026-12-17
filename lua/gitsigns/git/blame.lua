local uv = vim.uv

local error_once = require('gitsigns.message').error_once
local log = require('gitsigns.debug.log')
local errors = require('gitsigns.git.errors')
local util = require('gitsigns.util')

--- @class Gitsigns.CommitInfo
--- @field author string
--- @field author_mail string
--- @field author_time integer
--- @field author_tz string
--- @field committer string
--- @field committer_mail string
--- @field committer_time integer
--- @field committer_tz string
--- @field summary string
--- @field sha string
--- @field abbrev_sha string
--- @field boundary? true

--- @class Gitsigns.BlameInfoPublic: Gitsigns.BlameInfo, Gitsigns.CommitInfo
--- @field body? string[]
--- @field hunk_no? integer
--- @field num_hunks? integer
--- @field hunk? string[]
--- @field hunk_head? string
--- @field previous? string

--- @class Gitsigns.BlameInfo
--- @field orig_lnum integer
--- @field final_lnum integer
--- @field commit Gitsigns.CommitInfo
--- @field filename string
--- @field previous_filename? string
--- @field previous_sha? string

local NOT_COMMITTED = {
  author = 'Not Committed Yet',
  author_mail = '<not.committed.yet>',
  committer = 'Not Committed Yet',
  committer_mail = '<not.committed.yet>',
}

local M = {}

--- @param file string
--- @return Gitsigns.CommitInfo
local function not_committed(file)
  local time = os.time()
  return {
    sha = string.rep('0', 40),
    abbrev_sha = string.rep('0', 7),
    author = 'Not Committed Yet',
    author_mail = '<not.committed.yet>',
    author_tz = '+0000',
    author_time = time,
    committer = 'Not Committed Yet',
    committer_time = time,
    committer_mail = '<not.committed.yet>',
    committer_tz = '+0000',
    summary = 'Version of ' .. file,
  }
end

--- @param file string
--- @param lnum integer
--- @return Gitsigns.BlameInfo
function M.get_blame_nc(file, lnum)
  return {
    orig_lnum = 0,
    final_lnum = lnum,
    commit = not_committed(file),
    filename = file,
  }
end

--- @param file string
--- @param contents string[]
--- @return table<integer, Gitsigns.BlameInfo>
local function uncommitted_lines(file, contents)
  local commit = not_committed(file)
  local ret = {} --- @type table<integer, Gitsigns.BlameInfo>
  for i in ipairs(contents) do
    ret[i] = {
      orig_lnum = 0,
      final_lnum = i,
      commit = commit,
      filename = file,
    }
  end
  return ret
end

---@param x any
---@return integer
local function asinteger(x)
  return assert(util.tointeger(x))
end

--- @param readline fun(): string?
--- @param commits table<string,Gitsigns.CommitInfo?>
--- @param result table<integer,Gitsigns.BlameInfo>
local function incremental_iter(readline, commits, result)
  local line = assert(readline())

  local sha, orig_lnum_str, final_lnum_str, size_str = line:match('(%x+) (%d+) (%d+) (%d+)')
  if not sha then
    error(("Could not parse sha from line: '%s'"):format(line))
  end

  local orig_lnum = asinteger(orig_lnum_str)
  local final_lnum = asinteger(final_lnum_str)
  local size = asinteger(size_str)

  local commit = commits[sha]
    or {
      sha = sha,
      abbrev_sha = sha:sub(1, 7) --[[@as string]],
    }

  --- @type string?, string?
  local previous_sha, previous_filename

  line = assert(readline())

  -- filename terminates the entry
  while not line:match('^filename ') do
    local key, value = line:match('^([^%s]+) (.*)')
    if key == 'previous' then
      previous_sha, previous_filename = line:match('^previous (%x+) (.*)')
    elseif key then
      key = key:gsub('%-', '_') --- @type string
      if vim.endswith(key, '_time') then
        --- @diagnostic disable-next-line: assign-type-mismatch
        commit[key] = asinteger(value)
      else
        commit[key] = value
      end
    else
      --- @diagnostic disable-next-line: assign-type-mismatch
      commit[line] = true
      if line ~= 'boundary' then
        log.dprintf("Unknown tag: '%s'", line)
      end
    end
    line = assert(readline())
  end

  local filename = assert(line:match('^filename (.*)'))

  -- New in git 2.41:
  -- The output given by "git blame" that attributes a line to contents
  -- taken from the file specified by the "--contents" option shows it
  -- differently from a line attributed to the working tree file.
  if
    commit.author_mail == '<external.file>'
    or commit.author_mail == 'External file (--contents)'
  then
    commit = vim.tbl_extend('force', commit, NOT_COMMITTED)
  end
  local commit_info = commit --[[@as Gitsigns.CommitInfo]]
  commits[sha] = commit_info

  for j = 0, size - 1 do
    result[final_lnum + j] = {
      final_lnum = final_lnum + j,
      orig_lnum = orig_lnum + j,
      commit = commit_info,
      filename = filename,
      previous_filename = previous_filename,
      previous_sha = previous_sha,
    }
  end
end

--- @param data string
--- @param partial? string
--- @return string[] lines
--- @return string? partial
local function data_to_lines(data, partial)
  local lines = vim.split(data, '\n')
  if partial then
    lines[1] = partial .. lines[1]
    partial = nil
  end

  -- if data doesn't end with a newline, then the last line is partial
  if lines[#lines] ~= '' then
    partial = lines[#lines]
  end

  -- Clear the last line as it will be empty of the partial line
  lines[#lines] = nil
  return lines, partial
end

--- @param f fun(readline: fun(): string?))
--- @return fun(data: string?)
local function buffered_line_reader(f)
  --- @param data string?
  return coroutine.wrap(function(data)
    if not data then
      return
    end

    local data_lines, partial_line = data_to_lines(data)
    local i = 0

    --- @async
    local function readline(peek)
      if not data_lines[i + 1] then
        -- No more data, wait for more
        data = coroutine.yield()
        if not data then
          -- No more data, return the partial line if there is one
          return partial_line
        end
        data_lines, partial_line = data_to_lines(data, partial_line)
        i = 0
      end

      if peek then
        return data_lines[i + 1]
      end
      i = i + 1
      return data_lines[i]
    end

    while readline(true) do
      f(readline)
    end
  end)
end

--- @async
--- @param obj Gitsigns.GitObj
--- @param contents? string[] File-encoded contents.
--- @param lnum? integer|[integer, integer]
--- @param revision? string
--- @param opts? Gitsigns.BlameOpts
--- @return table<integer, Gitsigns.BlameInfo>
--- @return table<string, Gitsigns.CommitInfo?>
function M.run_blame(obj, contents, lnum, revision, opts)
  if obj.object_missing or not obj.object_name or obj.repo.abbrev_head == '' then
    assert(contents, 'contents must be provided for files without a base object')
    -- Untracked files and files missing from the selected revision have no
    -- blame source, so report their contents as uncommitted.
    return uncommitted_lines(obj.file, contents), {}
  end

  return M.run_blame_path(obj.repo, assert(obj.relpath), contents, lnum, revision, opts)
end

--- @async
--- @param repo Gitsigns.Repo
--- @param path string
--- @param contents? string[] File-encoded contents.
--- @param lnum? integer|[integer, integer]
--- @param revision? string
--- @param opts? Gitsigns.BlameOpts
--- @return table<integer, Gitsigns.BlameInfo>
--- @return table<string, Gitsigns.CommitInfo?>
function M.run_blame_path(repo, path, contents, lnum, revision, opts)
  --- @type Gitsigns.BlameOpts
  --- EmmyLuaLs/emmylua-analyzer-rust#921
  opts = opts or {}

  local ignore_file = repo.toplevel .. '/.git-blame-ignore-revs'

  local ret = {} --- @type table<integer, Gitsigns.BlameInfo>
  local commits = {} --- @type table<string,Gitsigns.CommitInfo?>

  local reader = buffered_line_reader(function(readline)
    incremental_iter(readline, commits, ret)
  end)

  --- @param data string?
  local function on_stdout(_, data)
    reader(data)
  end

  local contents_str = contents and table.concat(contents, '\n') or nil

  local _, stderr = repo:command(
    util.flatten({
      'blame',
      -- Stdin represents the file, not the output of its textconv filter.
      contents and '--no-textconv',
      '--incremental',
      contents and { '--contents', '-' },
      opts.ignore_whitespace and '-w' or nil,
      lnum and { '-L', type(lnum) == 'table' and (lnum[1] .. ',' .. lnum[2]) or (lnum .. ',+1') },
      opts.extra_opts,
      uv.fs_stat(ignore_file) and { '--ignore-revs-file', ignore_file },
      revision,
      '--',
      path,
    }),
    {
      stdin = contents_str,
      stdout = on_stdout,
      ignore_error = true,
    }
  )

  if stderr and contents and stderr:match(errors.e.no_such_path) then
    return uncommitted_lines(path, contents), {}
  end

  if stderr then
    local msg = 'Error running git-blame: ' .. stderr
    error_once(msg)
    log.eprint(msg)
  end

  return ret, commits
end

return M
