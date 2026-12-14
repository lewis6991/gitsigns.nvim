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

return M
