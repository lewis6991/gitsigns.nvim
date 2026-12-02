local Hunks = require('gitsigns.hunks')

local schedule = require('gitsigns.async').schedule
local config = require('gitsigns.config').config
local git_command = require('gitsigns.git.cmd')

local M = {}

--- @param path string
--- @param text string[]
local function write_to_file(path, text)
  local f, err = io.open(path, 'wb')
  if f == nil then
    error(err)
  end
  f:write(table.concat(text, '\n'))
  f:close()
end

--- @async
--- @param text_cmp string[]
--- @param text_buf string[]
--- @return Gitsigns.Hunk.Hunk[]
function M.run_diff(text_cmp, text_buf)
  local results = {} --- @type Gitsigns.Hunk.Hunk[]

  -- tmpname must not be called in a callback
  local in_fast_event = vim.in_fast_event() --[[@as boolean]]
  if in_fast_event then
    schedule()
  end

  local file_buf = vim.fn.tempname()
  local file_cmp = vim.fn.tempname()

  write_to_file(file_buf, text_buf)
  write_to_file(file_cmp, text_cmp)

  -- Taken from gitgutter, diff.vim:
  --
  -- If a file has CRLF line endings and git's core.autocrlf is true, the file
  -- in git's object store will have LF line endings. Writing it out via
  -- git-show will produce a file with LF line endings.
  --
  -- If this last file is one of the files passed to git-diff, git-diff will
  -- convert its line endings to CRLF before diffing -- which is what we want
  -- but also by default outputs a warning on stderr.
  --
  --    warning: LF will be replace by CRLF in <temp file>.
  --    The file will have its original line endings in your working directory.
  --
  -- We can safely ignore the warning, we turn it off by passing the '-c
  -- "core.safecrlf=false"' argument to git-diff.

  local opts = config.diff_opts
  local out = git_command({
    '-c',
    'core.safecrlf=false',
    'diff',
    '--color=never',
    '--' .. (opts.indent_heuristic and '' or 'no-') .. 'indent-heuristic',
    '--diff-algorithm=' .. opts.algorithm,
    '--patch-with-raw',
    '--unified=0',
    file_cmp,
    file_buf,
  }, {
    -- git-diff implies --exit-code
    ignore_error = true,
    text = false,
  })

  local node --- @type Gitsigns.Hunk.Node?
  for _, line in ipairs(out) do
    if vim.startswith(line, '@@') then
      results[#results + 1] = Hunks.parse_diff_line(line)
      node = nil
    elseif #results > 0 then
      local r = results[#results]
      --- @cast r -?
      if line:sub(1, 1) == '-' then
        node = r.removed
        node.lines[#node.lines + 1] = line:sub(2)
      elseif line:sub(1, 1) == '+' then
        node = r.added
        node.lines[#node.lines + 1] = line:sub(2)
      elseif node and line == '\\ No newline at end of file' then
        node.no_nl_at_eof = true
      end
    end
  end

  os.remove(file_buf)
  os.remove(file_cmp)
  return results
end

return M
