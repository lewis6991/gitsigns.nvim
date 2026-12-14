local uv = vim.uv

local is_win = vim.fn.has('win32') == 1

--- @class Gitsigns.Util.Path
local Path = {}

--- @class Gitsigns.Util
local M = {}

--- @param path? string
--- @return boolean
function Path.exists(path)
  return path ~= nil and uv.fs_stat(path) ~= nil
end

--- @param path string
--- @return boolean
function Path.is_dir(path)
  ---@diagnostic disable-next-line:param-type-mismatch
  local stat = uv.fs_lstat(path)
  if stat then
    return stat.type == 'directory'
  end
  return false
end

--- @async
--- @param path string
--- @return boolean
function Path.is_abs(path)
  if is_win then
    return path:match('^%a:[/\\]') ~= nil or vim.startswith(path, '/') or vim.startswith(path, '\\')
  end

  -- Check if the path is absolute on Unix-like systems
  return vim.startswith(path, '/')
end

M.Path = Path

--- @param path string
--- @return string[]
function M.file_lines(path)
  local file = assert(io.open(path, 'rb'))
  local contents = file:read('*a')
  file:close()
  return vim.split(contents, '\n')
end

--- Convert a Lua string to a value accepted by VimL APIs.
--- @param line string
--- @return string
function M.lua2viml_str(line)
  -- VimL String values cannot safely carry embedded NUL bytes. Replace them
  -- with a readable sentinel before crossing the vim.fn.* boundary.
  if line:find('\0', 1, true) then
    return (line:gsub('%z', '<NUL>'))
  end
  return line
end

M.path_sep = package.config:sub(1, 1)

--- @param ... integer
--- @return string
local function make_bom(...)
  local r = {}
  ---@diagnostic disable-next-line:no-unknown
  for i, a in ipairs({ ... }) do
    ---@diagnostic disable-next-line:no-unknown
    r[i] = string.char(a)
  end
  return table.concat(r)
end

local BOM_TABLE = {
  ['utf-8'] = make_bom(0xef, 0xbb, 0xbf),
  ['utf-16le'] = make_bom(0xff, 0xfe),
  ['utf-16'] = make_bom(0xfe, 0xff),
  ['utf-16be'] = make_bom(0xfe, 0xff),
  ['utf-32le'] = make_bom(0xff, 0xfe, 0x00, 0x00),
  ['utf-32'] = make_bom(0xff, 0xfe, 0x00, 0x00),
  ['utf-32be'] = make_bom(0x00, 0x00, 0xfe, 0xff),
  ['utf-7'] = make_bom(0x2b, 0x2f, 0x76),
  ['utf-1'] = make_bom(0xf7, 0x54, 0x4c),
  ['ucs-2'] = make_bom(0xfe, 0xff),
  ['ucs-2le'] = make_bom(0xff, 0xfe),
  ['ucs-4'] = make_bom(0x00, 0x00, 0xfe, 0xff),
  ['ucs-4le'] = make_bom(0xff, 0xfe, 0x00, 0x00),
}

---@param x string?
---@param encoding string
---@return string?
local function add_bom(x, encoding)
  local bom = BOM_TABLE[encoding]
  if bom then
    return x and bom .. x or bom
  end
  return x
end

--- Convert text without adding or removing a BOM.
--- @param text string
--- @param from string
--- @param to string
--- @return string
function M.iconv(text, from, to)
  -- Neovim's 'utf-16' file encoding is big-endian. Use an explicit byte order
  -- so iconv does not add or consume a BOM.
  from = from == 'utf-16' and 'utf-16be' or from
  to = to == 'utf-16' and 'utf-16be' or to

  if from == to then
    return text
  end

  if vim.fn.has('nvim-0.13') == 1 then
    return assert(vim.iconv(text, from, to))
  end

  -- Work around a Neovim 0.12 bug that drops the byte order from 'utf-16be'.
  -- neovim/neovim#40262. Fixed in 0.13: neovim/neovim#40567
  -- Convert through UTF-16LE and swap bytes to preserve the BOM.
  if from == 'utf-16be' then
    text = text:gsub('..', string.reverse)
    from = 'utf-16le'
  end

  local swap_output = to == 'utf-16be'
  if swap_output then
    to = 'utf-16le'
  end

  local converted = assert(vim.iconv(text, from, to))
  return swap_output and converted:gsub('..', string.reverse) or converted
end

--- Get buffer text with file line endings and a BOM when 'bomb' is set.
--- @param bufnr integer
--- @param encode? boolean Use 'fileencoding' for the text, line endings and any BOM.
--- @param fileformat? 'unix'|'dos' Override the buffer's line endings.
--- @param empty_as_line? boolean Include the placeholder line to mark an untracked file.
--- @return string[] UTF-8 by default; file-encoded bytes when encode is true.
--- @return string[] utf8_text UTF-8 comparison text.
function M.buf_lines(bufnr, encode, fileformat, empty_as_line)
  -- nvim_buf_get_lines strips carriage returns if fileformat==dos
  local buftext = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

  local dos = (fileformat or vim.bo[bufnr].fileformat) == 'dos'

  if dos then
    for i = 1, #buftext - 1 do
      buftext[i] = buftext[i] .. '\r'
    end
  end

  local eol = vim.bo[bufnr].endofline
  if eol and not empty_as_line and #buftext == 1 and buftext[1] == '' then
    -- Neovim exposes a placeholder line for a zero-byte buffer.
    eol = vim.api.nvim_buf_call(bufnr, function()
      return vim.fn.wordcount().bytes > 0
    end)
  end

  if eol then
    -- Add CR to the last line
    if dos then
      buftext[#buftext] = buftext[#buftext] .. '\r'
    end
    buftext[#buftext + 1] = ''
  end

  local utf8_text = buftext
  local encoding = encode and vim.bo[bufnr].fileencoding or 'utf-8'
  if encoding == '' then
    encoding = 'utf-8'
  end

  if encoding ~= 'utf-8' then
    -- Neovim stores buffer text as UTF-8. Convert the text and line endings
    -- to the file encoding before adding the BOM.
    local text = M.iconv(table.concat(buftext, '\n'), 'utf-8', encoding)
    buftext = vim.split(text, '\n')
  end

  if vim.bo[bufnr].bomb then
    buftext[1] = add_bom(buftext[1], encoding)
    if utf8_text ~= buftext then
      utf8_text[1] = add_bom(utf8_text[1], 'utf-8')
    end
  end

  return buftext, utf8_text
end

--- @param bufnr integer
--- @param old_name string
local function delete_old_name_buffer(bufnr, old_name)
  if old_name == '' then
    return
  end

  local stale_buf --- @type integer?
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= bufnr and vim.api.nvim_buf_get_name(buf) == old_name then
      stale_buf = buf
      break
    end
  end

  if not stale_buf or vim.bo[stale_buf].buflisted then
    return
  end

  pcall(vim.api.nvim_buf_delete, stale_buf, { force = true })
end

--- @param bufnr integer
--- @param name string
function M.buf_rename(bufnr, name)
  local old_name = vim.api.nvim_buf_get_name(bufnr)
  vim.api.nvim_buf_set_name(bufnr, name)
  delete_old_name_buffer(bufnr, old_name)
end

--- Open an existing named buffer without expanding its name.
--- Preserve the alternate file unless the caller sets keepalt to false.
--- @param bufnr integer
--- @param open 'edit'|'split'|'vsplit'|'tabnew'|'diffsplit'
--- @param mods? vim.api.keyset.cmd_mods
function M.open_buf(bufnr, open, mods)
  vim.cmd[open]({
    vim.api.nvim_buf_get_name(bufnr),
    -- Ex filename expansion can execute shell commands embedded in a filename.
    magic = { file = false, bar = false },
    mods = vim.tbl_extend('keep', mods or {}, { keepalt = true }),
  })
end

--- @param events string[]
--- @param f fun()
function M.noautocmd(events, f)
  local ei = vim.o.eventignore
  vim.o.eventignore = table.concat(events, ',')
  f()
  vim.o.eventignore = ei
end

--- Install a normal-mode mapping in the current buffer and return its cleanup.
--- @param key string
--- @param callback fun()
--- @param desc string
--- @return fun()
function M.temporary_normal_mapping(key, callback, desc)
  local api, fn = vim.api, vim.fn
  local buf = api.nvim_get_current_buf()
  local previous = fn.maparg(key, 'n', false, true)
  vim.keymap.set('n', key, callback, { buffer = buf, desc = desc })
  return function()
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_call(buf, function()
        -- Preserve mappings installed by the user since entering the window.
        if fn.maparg(key, 'n', false, true).callback == callback then
          vim.keymap.del('n', key, { buffer = buf })
          if previous.buffer == 1 then
            fn.mapset('n', false, previous)
          end
        end
      end)
    end
  end
end

--- @param time number
--- @param divisor integer
--- @param time_word string
--- @return string
local function to_relative_string(time, divisor, time_word)
  local num = math.floor(time / divisor)
  if num > 1 then
    time_word = time_word .. 's'
  end

  return num .. ' ' .. time_word .. ' ago'
end

--- @param timestamp number
--- @return string
function M.get_relative_time(timestamp)
  local current_timestamp = os.time()
  local elapsed = current_timestamp - timestamp

  if elapsed == 0 then
    return 'a while ago'
  end

  local minute_seconds = 60
  local hour_seconds = minute_seconds * 60
  local day_seconds = hour_seconds * 24
  local month_seconds = day_seconds * 30
  local year_seconds = month_seconds * 12

  if elapsed < minute_seconds then
    return to_relative_string(elapsed, 1, 'second')
  elseif elapsed < hour_seconds then
    return to_relative_string(elapsed, minute_seconds, 'minute')
  elseif elapsed < day_seconds then
    return to_relative_string(elapsed, hour_seconds, 'hour')
  elseif elapsed < month_seconds then
    return to_relative_string(elapsed, day_seconds, 'day')
  elseif elapsed < year_seconds then
    return to_relative_string(elapsed, month_seconds, 'month')
  else
    return to_relative_string(elapsed, year_seconds, 'year')
  end
end

--- @param xs string[]
--- @return boolean
function M.is_dos(xs)
  -- Do not check CR at EOF
  for i = 1, #xs - 1 do
    local x = xs[i] --[[@as string]]
    if x:sub(-1) ~= '\r' then
      return false
    end
  end
  return true
end

--- Strip CR terminators from text known to use DOS line endings.
--- @param xs0 string[]
--- @param no_nl_at_eof? boolean The last line has no newline, so its CR is content.
--- @return string[]
function M.strip_cr(xs0, no_nl_at_eof)
  local xs = vim.deepcopy(xs0)
  for i = 1, #xs - (no_nl_at_eof and 1 or 0) do
    local x = xs[i] --[[@as string]]
    if x:sub(-1) == '\r' then
      xs[i] = x:sub(1, -2)
    end
  end
  return xs
end

--- @param base? string
--- @return string?
function M.norm_base(base)
  if base == ':0' then
    return
  end
  if base and base:sub(1, 1):match('[~\\^]') then
    base = 'HEAD' .. base
  end
  return base
end

function M.emptytable()
  return setmetatable({}, {
    ---@param t table<any,any>
    ---@param k any
    ---@return any
    __index = function(t, k)
      t[k] = {}
      return t[k]
    end,
  })
end

local function expand_date(fmt, time)
  if fmt == '%R' then
    return M.get_relative_time(time)
  end
  return os.date(fmt, time)
end

---@param fmt string
---@param info table<string,any>
---@return string
function M.expand_format(fmt, info)
  local ret = {} --- @type string[]

  for _ = 1, 20 do -- loop protection
    -- Capture <name> or <name:format>
    local scol, ecol, match, key, time_fmt = fmt:find('(<([^:>]+):?([^>]*)>)')
    if not match then
      break
    end
    --- @cast scol -?
    --- @cast ecol -?
    --- @cast key string

    ret[#ret + 1], fmt = fmt:sub(1, scol - 1), fmt:sub(ecol + 1)

    local v = info[key]

    if v then
      if type(v) == 'table' then
        v = table.concat(v, '\n')
      end
      if vim.endswith(key, '_time') then
        if time_fmt == '' then
          time_fmt = '%Y-%m-%d'
        end
        v = expand_date(time_fmt, v)
      end
      match = tostring(v)
    end
    ret[#ret + 1] = match
  end

  ret[#ret + 1] = fmt
  return table.concat(ret, '')
end

--- @param buf string
--- @return boolean
function M.bufexists(buf)
  return vim.fn.bufexists(buf) == 1
end

--- @param x Gitsigns.BlameInfo
--- @return Gitsigns.BlameInfoPublic
function M.convert_blame_info(x)
  --- @type Gitsigns.BlameInfoPublic
  local ret = vim.tbl_extend('error', x, x.commit)
  ret.commit = nil
  if ret.previous_sha and ret.previous_filename then
    ret.previous = ret.previous_sha .. ' ' .. ret.previous_filename
  end
  return ret
end

--- Efficiently remove items from middle of a list.
---
--- Calling table.remove() in a loop will re-index the tail of the table on
--- every iteration, instead this function will re-index  the table exactly
--- once.
---
--- Based on https://stackoverflow.com/questions/12394841/safely-remove-items-from-an-array-table-while-iterating/53038524#53038524
---
---@param t any[]
---@param first integer
---@param last integer
function M.list_remove(t, first, last)
  local n = table.maxn(t)
  for i = 0, n - first do
    t[first + i] = t[last + 1 + i]
    t[last + 1 + i] = nil
  end
end

--- Efficiently insert items into the middle of a list.
---
--- Calling table.insert() in a loop will re-index the tail of the table on
--- every iteration, instead this function will re-index  the table exactly
--- once.
---
--- Based on https://stackoverflow.com/questions/12394841/safely-remove-items-from-an-array-table-while-iterating/53038524#53038524
---
---@param t any[]
---@param first integer
---@param last integer
---@param v any
function M.list_insert(t, first, last, v)
  local n = table.maxn(t)

  -- Shift table forward
  for i = n - first, 0, -1 do
    t[last + 1 + i] = t[first + i]
  end

  -- Fill in new values
  for i = first, last do
    t[i] = v
  end
end

--- Run a function once and ignore subsequent calls
--- @generic F: function
--- @param fn F
--- @return F
function M.once(fn)
  local called = false
  return function(...)
    if called then
      return
    end
    called = true
    return fn(...)
  end
end

--- @param x any
--- @return integer?
function M.tointeger(x)
  local nx = tonumber(x)
  if nx and nx == math.floor(nx) then
    --- @cast nx integer
    return nx
  end
end

local has_cygpath --- @type boolean?

--- @async
--- @param path string
--- @param mode? 'unix'|'windows'|'mixed' (default: 'windows')
--- @return string
function M.cygpath(path, mode)
  local async = require('gitsigns.async')
  local system = require('gitsigns.system').system

  if has_cygpath == nil then
    has_cygpath = is_win and vim.fn.executable('cygpath') == 1
  end

  if not has_cygpath or uv.fs_stat(path) then
    return path
  end

  -- If on windows and path isn't recognizable as a file, try passing it
  -- through cygpath
  --- @type string
  local stdout = async.await(3, system, {
    'cygpath',
    '--absolute',
    '--' .. (mode or 'windows'),
    path,
  }, { text = true }).stdout

  async.schedule()

  local result = vim.split(stdout, '\n')[1]
  -- Strip trailing newline/carriage return that may be present in cygpath output on MSYS2
  if result then
    result = result:match('^(.-)[\r\n]*$')
  end

  return assert(result)
end

--- Flattens a nested table structure into a flat array of strings. Only
--- traverses numeric keys, recursively flattening tables and collecting
--- strings.
--- @param x table<integer,string|string[]?> The input table to flatten.
--- @return string[] # A flat array of strings extracted from the nested table.
function M.flatten(x)
  local ret = {} --- @type string[]
  for i = 1, table.maxn(x) do
    local v = x[i]
    if type(v) == 'table' then
      vim.list_extend(ret, M.flatten(v))
    elseif type(v) == 'string' then
      ret[#ret + 1] = v
    elseif not v then
      -- skip
    else
      error('Expected string, table, false or nil, got ' .. type(v))
    end
  end
  return ret
end

--- @param fn fun()
--- @return userdata
function M.gc_proxy(fn)
  local proxy = newproxy(true)
  getmetatable(proxy).__gc = fn
  return proxy
end

--- @generic T
--- @param x T
--- @return {ref: T}
function M.weak_ref(x)
  return setmetatable({ ref = x }, { __mode = 'v' })
end

return M
