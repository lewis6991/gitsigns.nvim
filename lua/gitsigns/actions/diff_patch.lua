local api = vim.api
local fn = vim.fn
local async = require('gitsigns.async')
local config = require('gitsigns.config').config
local CurrentLineBlame = require('gitsigns.current_line_blame')
local BackingDiff = require('gitsigns.actions.diff_patch.backing_diff')
local DiffBuffers = require('gitsigns.diff_buffers')
local DiffInt = require('gitsigns.diff_int')
local Layout = require('gitsigns.actions.diff_patch.layout')
local Git = require('gitsigns.git')
local git_diff = require('gitsigns.git.diff')
local Sources = require('gitsigns.diff_sources')
local FileTree = require('gitsigns.file_tree')
local Hunks = require('gitsigns.hunks')
local Navigation = require('gitsigns.navigation')
local message = require('gitsigns.message')
local Signs = require('gitsigns.sign_renderer')
local log = require('gitsigns.debug.log')
local Staging = require('gitsigns.actions.diff_patch.stage')
local Capture = require('gitsigns.render.capture')
local Overlay = require('gitsigns.render.overlay')
local util = require('gitsigns.util')
local diffstat = require('gitsigns.render.virt').diffstat

local ns = api.nvim_create_namespace('gitsigns_diff_patch')
local ns_header = api.nvim_create_namespace('gitsigns_patch_header')
local ns_filler = api.nvim_create_namespace('gitsigns_patch_filler')
local ns_fold = api.nvim_create_namespace('gitsigns_patch_fold')
local M = {}

--- @class Gitsigns.PatchSource: Gitsigns.DiffSource
--- @field lines?        string[]                           Saved display text, when captured.
--- @field first_change? integer                            Line to open from the file header.
--- @field contents?     string[]                           Original file bytes for blame of uncommitted lines.
--- @field filter?       string                             Checkout filter used to read these lines.
--- @field encoding?     string
--- @field blame?        table<integer, Gitsigns.BlameInfo>
--- @field blame_opts?   Gitsigns.BlameOpts
--- @field blame_head?   string

--- @class Gitsigns.PatchLabel
--- @field title       string
--- @field status_col? integer                  Byte column where the stage label starts.
--- @field stats       Gitsigns.VirtTextChunk[]
--- @field line_hl?    Gitsigns.HlName

--- @class Gitsigns.PatchFile: Gitsigns.PatchLabel
--- @field key            string               File tree key.
--- @field old            Gitsigns.PatchSource
--- @field new            Gitsigns.PatchSource
--- @field staged         boolean              Whether this section showed staged changes when loaded.
--- @field hunks          Gitsigns.PatchHunk[]
--- @field index?         Gitsigns.PatchIndex
--- @field block          Gitsigns.PatchBlock
--- @field error?         string

--- Temporary state used to project one side into the review.
--- @class Gitsigns.PatchCapture
--- @field syntax     Gitsigns.CapturedLine[]
--- @field source     Gitsigns.PatchSource
--- @field lines      string[]
--- @field projected  table<integer, integer> Source line to file-relative patch row.
--- @field comparison string[]

--- @class Gitsigns.PatchContent
--- @field old             Gitsigns.PatchCapture
--- @field new             Gitsigns.PatchCapture
--- @field alignment_opts? Gitsigns.DiffOpts

--- @class Gitsigns.PatchBlock
--- @field rows      Gitsigns.PatchViewRow[]
--- @field old_rows? Gitsigns.PatchViewRow[]
--- @field folds?    [integer, integer][]    File-relative context folds.
--- @field file?     Gitsigns.PatchFile
--- @field content?  Gitsigns.PatchContent   Only needed until the block is drawn.
--- @field offset    integer

--- @class Gitsigns.PatchViewRow
--- @field file?    Gitsigns.PatchFile
--- @field source?  Gitsigns.PatchSource
--- @field lnum?    integer
--- @field text     string
--- @field hl?      string
--- @field header?  boolean              First row of a file.
--- @field section? Gitsigns.PatchLabel
--- @field filler?  boolean
--- @field hunk?    Gitsigns.PatchHunk
--- @field hunk_offset? integer Aligned line within the hunk, including split filler.
--- @field no_nl_at_eof? true

--- @class Gitsigns.PatchSign: Gitsigns.Sign
--- @field offset integer

--- @class Gitsigns.PatchHunk
--- @field range?  Gitsigns.NavigationRange Rows relative to the file header.
--- @field staged  Gitsigns.PatchStage
--- @field file    Gitsigns.PatchFile
--- @field diff    Gitsigns.Hunk.Hunk
--- @field signs   table<integer, Gitsigns.PatchSign[]>

--- @class Gitsigns.PatchPane
--- @field buf             integer
--- @field side?           'old' | 'new'                              Nil in unified view.
--- @field view            Gitsigns.PatchView
--- @field rows            Gitsigns.PatchViewRow[]
--- @field closed?         table<integer, boolean>                    Visible fold states from the last redraw.
--- @field win?            integer
--- @field peer?           Gitsigns.PatchPane
--- @field filler_text     string
--- @field header_windows  table<integer, Gitsigns.PatchHeadingFloat>
--- @field redraw_pending? boolean

local patch_panes = {} --- @type table<integer, Gitsigns.PatchPane>

--- @param lnum    integer
--- @param virtnum integer
--- @return string
function M.statuscolumn(lnum, virtnum)
  local pane = patch_panes[api.nvim_get_current_buf()]
  local signs = '%s'
  if config._statuscolumn then
    signs = virtnum == 0 and require('gitsigns').statuscolumn() or '  '
  end
  local row = pane and pane.rows[lnum]
  local number = virtnum == 0 and row and row.lnum or ''
  local format = '%' .. (vim.wo.numberwidth - 1) .. 's '
  return '%C' .. signs .. '%=' .. format:format(number)
end

--- @param pane? Gitsigns.PatchPane
--- @return integer?
local function pane_window(pane)
  local win = pane and pane.win
  if pane and win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == pane.buf then
    return win
  end
end

--- @param pane Gitsigns.PatchPane
--- @param block Gitsigns.PatchBlock
--- @return Gitsigns.PatchViewRow[]
local function block_rows(pane, block)
  return pane.side == 'old' and block.old_rows or block.rows
end

--- @param hunk Gitsigns.PatchHunk
--- @return integer first, integer last
local function hunk_bounds(hunk)
  local range = assert(hunk.range)
  local offset = hunk.file.block.offset
  return offset + range.first, offset + range.last
end

--- @param pane   Gitsigns.PatchPane
--- @param target 'unstaged' | 'staged' | 'all'
--- @param greedy boolean
--- @return Gitsigns.NavigationRange[]
local function navigation_ranges(pane, target, greedy)
  local hunks = {} --- @type Gitsigns.NavigationRange[]
  for _, hunk in ipairs(pane.view.hunks) do
    if target == 'all' or type(hunk.staged) == 'table' or (target == 'staged') == hunk.staged then
      local first, last = hunk_bounds(hunk)
      local previous = hunks[#hunks]
      if greedy and previous and previous.last + 1 == first then
        previous.last = last
      else
        hunks[#hunks + 1] = { first = first, last = last }
      end
    end
  end
  return hunks
end

--- Blame uses a commit or compares captured index and working-tree text with HEAD.
--- @param source Gitsigns.DiffSource
--- @return string?
local function blame_revision(source)
  local revision = source.revision
  return revision and not vim.startswith(revision, ':') and revision or nil
end

--- Blame the saved source behind a visible review row.
--- @async
--- @param repo Gitsigns.Repo
--- @param row? Gitsigns.PatchViewRow
--- @param opts Gitsigns.BlameOpts
--- @return Gitsigns.BlameInfo?
local function blame_row(repo, row, opts)
  local source = row and row.source
  local lnum = row and row.lnum
  if not source or not lnum or source.filter or not vim.startswith(source.mode, '100') then
    return
  end

  local blame = require('gitsigns.git.blame')
  local revision = blame_revision(source)
  local head = not revision and repo.head_oid or nil
  local entries = source.blame
  if not entries or source.blame_opts ~= opts or source.blame_head ~= head then
    entries = {}
    source.blame, source.blame_opts, source.blame_head = entries, opts, head
  end

  if not entries[lnum] then
    if not revision and repo.abbrev_head == '' then
      entries[lnum] = blame.get_blame_nc(source.path, lnum)
    else
      for line, info in
        pairs(blame.run_blame_path(repo, source.path, source.contents, lnum, revision, opts))
      do
        entries[line] = info
      end
    end
  end
  return entries[lnum]
end

--- @param rows     Gitsigns.PatchViewRow[]
--- @param old_rows Gitsigns.PatchViewRow[]?
--- @param row      Gitsigns.PatchViewRow
local function append_shared_row(rows, old_rows, row)
  rows[#rows + 1] = row
  if old_rows then
    old_rows[#old_rows + 1] = row
  end
end

--- @param rows    Gitsigns.PatchViewRow[]
--- @param file    Gitsigns.PatchFile
--- @param capture Gitsigns.PatchCapture
--- @param first   integer
--- @param count   integer
--- @param height? integer               Pad to this height when aligning split panes.
--- @param hl?     string
--- @param hunk?   Gitsigns.PatchHunk
local function append_source_rows(rows, file, capture, first, count, height, hl, hunk)
  local source = capture.source
  for i = 0, (height or count) - 1 do
    local lnum = first + i
    local text = i < count and capture.lines[lnum]
    local row --- @type Gitsigns.PatchViewRow?
    if text then
      row = { text = text, source = source, lnum = lnum, hl = hl }
      capture.projected[lnum] = #rows + 1
    elseif height then
      row = { text = '', filler = true, hl = 'DiffDelete' }
    end
    if row then
      row.file = file
      row.hunk = hunk
      row.hunk_offset = hunk and i + 1 or nil
      rows[#rows + 1] = row
    end
  end
end

--- @param block Gitsigns.PatchBlock
--- @return [integer, integer][] folds
local function add_rows(block)
  local rows, old_rows = block.rows, block.old_rows
  local file = assert(block.file)
  local folds = {} --- @type [integer, integer][]
  local content = block.content
  if not content then
    append_shared_row(rows, old_rows, {
      text = file.error or 'Binary files differ',
      file = file,
      hl = file.error and 'DiagnosticError' or 'Comment',
    })
    return folds
  end

  -- In split view each block has the same height in both panes. In unified
  -- view the removed lines precede the replacements in the same buffer.
  local old_line, new_line = 1, 1
  --- @param old_count integer
  --- @param new_count integer
  --- @param hunk?      Gitsigns.PatchHunk
  local function add_block(old_count, new_count, hunk)
    local old_hl = hunk and 'DiffDelete' or nil
    local new_hl = hunk and (old_count == 0 and 'DiffAdd' or 'DiffChange') or nil
    if old_rows then
      local height = math.max(old_count, new_count)
      append_source_rows(old_rows, file, content.old, old_line, old_count, height, old_hl, hunk)
      append_source_rows(rows, file, content.new, new_line, new_count, height, new_hl, hunk)
    else
      if hunk then
        append_source_rows(rows, file, content.old, old_line, old_count, nil, old_hl, hunk)
      end
      append_source_rows(rows, file, content.new, new_line, new_count, nil, new_hl, hunk)
    end
    old_line, new_line = old_line + old_count, new_line + new_count
  end

  --- Append the context before the next hunk, or the remaining lines at EOF.
  --- Start at old_line and new_line and advance both to their exclusive bounds.
  ---
  --- In split view, 'iblank' can leave blank-line edits inside a context block.
  --- Diff the block again to place filler at those edits and keep matching lines
  --- aligned. The ignored edits remain part of the context.
  --- @param old_end integer First old source line after the block.
  --- @param new_end integer First new source line after the block.
  local function add_context(old_end, new_end)
    local opts = content.alignment_opts
    if opts and old_line < old_end and new_line < new_end then
      local old_start, new_start = old_line, new_line
      local before = table.concat(content.old.comparison, '\n', old_start, old_end - 1) .. '\n'
      local after = table.concat(content.new.comparison, '\n', new_start, new_end - 1) .. '\n'
      if before ~= after then
        for _, range in ipairs(DiffInt.run_diff_indices(before, after, opts, false)) do
          local rstart, rcount, astart, acount = unpack(range)
          -- An empty range starts after the reported line.
          local old_blank = old_start + rstart - (rcount == 0 and 0 or 1)
          local new_blank = new_start + astart - (acount == 0 and 0 or 1)
          add_block(old_blank - old_line, new_blank - new_line)
          add_block(rcount, acount)
        end
      end
    end
    add_block(old_end - old_line, new_end - new_line)
  end

  local context = (tonumber(vim.o.diffopt:match('context:(%d+)')) or 6) --[[@as integer]]
  -- Keep the first content row outside context folds so it can toggle the file fold.
  local fold_start = 2
  for _, hunk in ipairs(file.hunks) do
    local added, removed = hunk.diff.added, hunk.diff.removed
    local old_start = removed.start + (removed.count == 0 and 1 or 0)
    local new_start = added.start + (added.count == 0 and 1 or 0)
    add_context(old_start, new_start)
    local first = #rows + 1
    if fold_start + 1 < first - context then
      folds[#folds + 1] = { fold_start, first - context - 1 }
    end
    add_block(removed.count, added.count, hunk)
    hunk.range = { first = first, last = #rows }
    if removed.no_nl_at_eof then
      local old = old_rows or rows
      local lnum = content.old.projected[removed.start + removed.count - 1]
      local row = assert(old[lnum])
      row.no_nl_at_eof = true
    end
    if added.no_nl_at_eof then
      local lnum = content.new.projected[added.start + added.count - 1]
      local row = assert(rows[lnum])
      row.no_nl_at_eof = true
    end
    fold_start = #rows + context + 1
  end
  add_context(#content.old.lines + 1, #content.new.lines + 1)
  if fold_start < #rows then
    folds[#folds + 1] = { fold_start, #rows }
  end
  if #rows == 0 then
    -- An empty file still needs a row to anchor its header and file fold.
    append_shared_row(rows, old_rows, { text = '', file = file })
  end
  return folds
end

--- @param block Gitsigns.PatchBlock
--- @return Gitsigns.PatchBlock
local function render_file(block)
  block.folds = add_rows(block)
  assert(block.rows[1]).header = true
  if block.old_rows then
    assert(block.old_rows[1]).header = true
  end
  return block
end

--- @param buf?    integer
--- @param capture Gitsigns.PatchCapture
--- @param start   integer
--- @param regions Gitsigns.Region[]
--- @param offset  integer
local function project_inline(buf, capture, start, regions, offset)
  if not buf then
    return
  end
  for _, region in ipairs(regions) do
    local line, _, first, last = unpack(region)
    local row = capture.projected[start + line - 1]
    if row and last > first then
      api.nvim_buf_set_extmark(buf, ns, offset + row - 1, first - 1, {
        end_col = last - 1,
        hl_group = 'DiffText',
        priority = 200,
      })
    end
  end
end

--- @param old_pane? Gitsigns.PatchPane
--- @param new_pane? Gitsigns.PatchPane
--- @param block    Gitsigns.PatchBlock
local function project_signs(old_pane, new_pane, block)
  local file, content = assert(block.file), assert(block.content)
  local hunks = file.hunks
  for i, hunk in ipairs(hunks) do
    local diff = hunk.diff
    --- @param pane? Gitsigns.PatchPane
    --- @param lnum? integer
    --- @param kind Gitsigns.SignType
    --- @param count? integer
    local function add(pane, lnum, kind, count)
      if pane and lnum then
        local row = assert(block_rows(pane, block)[lnum])
        local offset = assert(row.hunk_offset)
        local signs = assert(row.hunk).signs
        local list = signs[pane.buf] or {}
        list[#list + 1] = { lnum = lnum, offset = offset, type = kind, count = count }
        signs[pane.buf] = list
      end
    end

    if diff.added.count > 0 then
      local prev, next_hunk = hunks[i - 1], hunks[i + 1]
      for _, sign in
        ipairs(Hunks.calc_signs(prev and prev.diff, diff, next_hunk and next_hunk.diff))
      do
        add(new_pane, content.new.projected[sign.lnum], sign.type, sign.count)
      end
    end
    -- Put deletion signs on the removed rows so they can be staged individually.
    for offset = diff.added.count + 1, diff.removed.count do
      local row = content.old.projected[diff.removed.start + offset - 1]
      local count = offset == diff.added.count + 1 and diff.removed.count - diff.added.count or nil
      add(old_pane, row, 'delete', count)
    end
  end

  for _, hunk in ipairs(hunks) do
    for target, list in pairs(hunk.signs) do
      Signs.add_signs(target, list, file.staged, block.offset)
    end
  end
end

--- @param old_pane Gitsigns.PatchPane
--- @param new_pane Gitsigns.PatchPane
--- @param block    Gitsigns.PatchBlock
local function decorate(old_pane, new_pane, block)
  local content, file = assert(block.content), assert(block.file)
  local old = api.nvim_buf_is_valid(old_pane.buf) and old_pane.buf or nil
  local new = api.nvim_buf_is_valid(new_pane.buf) and new_pane.buf or nil
  if old then
    Overlay.apply(old, ns, content.old.syntax, content.old.projected, block.offset)
  end
  if new then
    Overlay.apply(new, ns, content.new.syntax, content.new.projected, block.offset)
  end
  local word_diff = DiffInt.run_word_diff
  for _, hunk in ipairs(file.hunks) do
    local removed, added = hunk.diff.removed, hunk.diff.added
    if removed.count > 0 and added.count > 0 then
      -- Use the displayed text so columns exclude BOM and CRLF bytes hidden by decoding.
      local before =
        vim.list_slice(content.old.lines, removed.start, removed.start + removed.count - 1)
      local after = vim.list_slice(content.new.lines, added.start, added.start + added.count - 1)
      local rems, adds = word_diff(before, after)
      project_inline(old, content.old, removed.start, rems, block.offset)
      project_inline(new, content.new, added.start, adds, block.offset)
    end
  end
  project_signs(old and old_pane or nil, new and new_pane or nil, block)
end

--- @param lnum integer
--- @return integer
local function section_topfill(lnum)
  -- The first banner uses the winbar as its top padding.
  return lnum == 1 and 1 or 2
end

--- @param lnum integer
--- @return integer
local function file_topfill(lnum)
  -- The first file uses the winbar for its top separator.
  return lnum == 1 and 2 or 3
end

--- Find the first header at or after lnum in the ordered list.
--- @param headers integer[]
--- @param lnum    integer
--- @return integer index One past the end if no header matches.
local function header_index(headers, lnum)
  local low, high = 1, #headers + 1
  while low < high do
    local mid = math.floor((low + high) / 2)
    if headers[mid] < lnum then
      low = mid + 1
    else
      high = mid
    end
  end
  return low
end

--- @param buf  integer
--- @param lnum integer
--- @param row  Gitsigns.PatchViewRow
local function set_header_lines(buf, lnum, row)
  local blank = { { '', 'Normal' } } --- @type Gitsigns.VirtTextChunk[]
  local lines --- @type Gitsigns.VirtTextChunk[][]
  if row.section then
    -- The real anchor provides the bottom padding of the section banner.
    lines = { { { row.section.title, row.section.line_hl or 'Title' } } }
    if section_topfill(lnum) > 1 then
      table.insert(lines, 1, blank)
    end
  else
    lines = { { { assert(row.file).title, 'Title' } }, blank }
    if file_topfill(lnum) > 2 then
      table.insert(lines, 1, blank)
    end
  end
  api.nvim_buf_set_extmark(buf, ns_header, lnum - 1, 0, {
    virt_lines = lines,
    virt_lines_above = true,
  })
end

--- @class Gitsigns.PatchHeading
--- @field label   Gitsigns.PatchLabel
--- @field row     integer
--- @field width   integer
--- @field above?  boolean
--- @field below?  boolean
--- @field indent? integer             Align file titles beyond the cursor on closed fold rows.

--- @class Gitsigns.PatchHeadingFloat
--- @field win     integer
--- @field col     integer
--- @field heading Gitsigns.PatchHeading

--- @class Gitsigns.PatchHeadings
--- @field col      integer
--- @field width    integer
--- @field headings table<integer, Gitsigns.PatchHeading> Buffer line, or 0 for sticky.

--- @param pane Gitsigns.PatchPane
--- @param win  integer
--- @return Gitsigns.PatchHeadings?
local function headings_in_window(pane, win)
  local info = assert(fn.getwininfo(win)[1])
  local width = info.width - 1 -- Leave the native fold marker visible.
  if width < 1 then
    return
  end
  local pos = api.nvim_win_get_position(win)
  local bottom = pos[1] + info.height
  local indent = math.max(0, info.textoff - 2)
  local view = fn.winsaveview()
  local headings = {} --- @type table<integer, Gitsigns.PatchHeading>
  local top = pane.rows[view.topline]
  if
    top
    and top.file
    and (not top.header or (view.topfill < 2 and fn.foldclosed(view.topline) == -1))
  then
    headings[0] = { label = top.file, row = pos[1], width = width, indent = indent }
  end

  -- Leave the winbar clear when it already holds the sticky title.
  local first_separator_row = pos[1] + (headings[0] and 1 or 0)

  --- @param lnum integer
  local function screen_row(lnum)
    local height = api.nvim_win_text_height(win, {
      start_row = (view.topline - 1),
      start_vcol = view.skipcol,
      end_row = lnum - 1,
      end_vcol = 0,
    }).all
    return pos[1] + 1 + view.topfill + height
  end

  local headers = pane.view.headers
  for i = header_index(headers, view.topline), #headers do
    local lnum = headers[i]
    -- The section banner can appear before its anchor and the first file.
    if lnum > info.botline + 2 then
      break
    end
    local file = assert(assert(pane.rows[lnum]).file)
    local fold = fn.foldclosed(lnum)
    local folded = fold == lnum
    if fold == -1 or folded then
      local row = screen_row(lnum) - (folded and 0 or 2)
      if row > pos[1] and row <= bottom then
        headings[lnum] = {
          label = file,
          row = row,
          width = width,
          above = not folded and row > first_separator_row,
          below = not folded and row < bottom,
          indent = indent,
        }
      end
    end
    local anchor = lnum - 1
    local section = pane.rows[anchor] and pane.rows[anchor].section
    if section and anchor >= view.topline and fn.foldclosed(anchor) == -1 then
      local section_row = screen_row(anchor) - 1
      if section_row >= pos[1] and section_row <= bottom then
        headings[-lnum] = {
          label = section,
          row = section_row,
          width = width,
          above = section_row > pos[1],
          below = section_row < bottom,
        }
      end
    end
  end
  return { col = pos[2], width = info.width, headings = headings }
end

--- @param pane Gitsigns.PatchPane
--- @return Gitsigns.PatchHeadings?
local function visible_headings(pane)
  local win = pane_window(pane)
  if win then
    return api.nvim_win_call(win, function()
      return headings_in_window(pane, win)
    end)
  end
end

--- @param buf    integer
--- @param row    integer
--- @param label  Gitsigns.PatchLabel
--- @param indent integer
local function highlight_heading(buf, row, label, indent)
  api.nvim_buf_set_extmark(buf, ns_header, row, 0, {
    end_col = indent + (label.status_col or #label.title),
    hl_group = label.line_hl or 'Title',
    line_hl_group = label.line_hl,
    virt_text = #label.stats > 0 and label.stats or nil,
    virt_text_pos = 'right_align',
    hl_mode = label.line_hl and 'combine' or nil,
  })
  if label.status_col then
    api.nvim_buf_set_extmark(buf, ns_header, row, indent + label.status_col, {
      end_col = indent + #label.title,
      hl_group = 'Comment',
    })
  end
end

--- @param buf     integer
--- @param heading Gitsigns.PatchHeading
local function render_heading(buf, heading)
  local label = heading.label
  local indent = heading.indent or 0

  if indent > 0 then
    local text_width = fn.strdisplaywidth(label.title)
    for _, chunk in ipairs(label.stats) do
      text_width = text_width + fn.strdisplaywidth(chunk[1])
    end
    indent = math.min(indent, math.max(0, heading.width - text_width))
  end

  local separator = ''
  if (heading.above or heading.below) and not label.line_hl then
    separator = string.rep('─', heading.width)
  end

  local lines = {}
  if heading.above then
    lines[1] = separator
  end

  local title_row = #lines
  lines[title_row + 1] = string.rep(' ', indent) .. label.title
  if heading.below then
    lines[#lines + 1] = separator
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_clear_namespace(buf, ns_header, 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for row = 0, #lines - 1 do
    if row ~= title_row then
      api.nvim_buf_set_extmark(buf, ns_header, row, 0, {
        end_col = #separator,
        hl_group = label.line_hl or 'WinSeparator',
        line_hl_group = label.line_hl,
      })
    end
  end
  highlight_heading(buf, title_row, label, indent)
  vim.bo[buf].modifiable = false
end

--- @param col     integer
--- @param heading Gitsigns.PatchHeading
--- @param opts?   vim.api.keyset.win_config
--- @return vim.api.keyset.win_config
local function heading_config(col, heading, opts)
  local above = heading.above and 1 or 0
  local height = (1 + above + (heading.below and 1 or 0)) --[[@as integer]]

  opts = opts or {}
  opts.relative = 'editor'
  opts.row = heading.row - above
  opts.col = col + 1
  opts.width = heading.width
  opts.height = height
  return opts
end

--- @param float   Gitsigns.PatchHeadingFloat?
--- @param col     integer
--- @param heading Gitsigns.PatchHeading
--- @return Gitsigns.PatchHeadingFloat
local function show_heading(float, col, heading)
  if float and api.nvim_win_is_valid(float.win) then
    local previous = float.heading
    local layout_changed = previous.width ~= heading.width
      or previous.above ~= heading.above
      or previous.below ~= heading.below

    if layout_changed or previous.row ~= heading.row or float.col ~= col then
      api.nvim_win_set_config(float.win, heading_config(col, heading))
    end

    -- File and section labels are immutable once added to the view.
    if layout_changed or previous.label ~= heading.label or previous.indent ~= heading.indent then
      render_heading(api.nvim_win_get_buf(float.win), heading)
    end

    float.col = col
    float.heading = heading
    return float
  end

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'

  local win = api.nvim_open_win(
    buf,
    false,
    heading_config(col, heading, {
      style = 'minimal',
      border = 'none',
      focusable = false,
      mouse = false,
      noautocmd = true,
      zindex = 20,
    })
  )

  vim.wo[win].wrap = false
  vim.wo[win].winblend = 0
  vim.wo[win].winhighlight = 'NormalFloat:Normal'
  render_heading(buf, heading)
  return { win = win, col = col, heading = heading }
end

--- @param pane  Gitsigns.PatchPane
--- @param view? Gitsigns.PatchHeadings
local function update_headings(pane, view)
  local windows = pane.header_windows
  for lnum, float in pairs(windows) do
    if not view or not view.headings[lnum] then
      if api.nvim_win_is_valid(float.win) then
        api.nvim_win_close(float.win, true)
      end
      windows[lnum] = nil
    end
  end
  if view then
    for lnum, heading in pairs(view.headings) do
      windows[lnum] = show_heading(windows[lnum], view.col, heading)
    end
  end
end

--- @param pane Gitsigns.PatchPane Right pane in a split, or the unified pane.
local function refresh_headings(pane)
  local peer = pane.peer
  local right = visible_headings(pane)
  local left = peer and visible_headings(peer)
  if left and right and left.col + left.width + 1 == right.col then
    for lnum, heading in pairs(left.headings) do
      local match = right.headings[lnum]
      if
        match
        and heading.label == match.label
        and heading.row == match.row
        and heading.above == match.above
        and heading.below == match.below
      then
        heading.width = heading.width + 1 + right.width
        right.headings[lnum] = nil
      end
    end
  end
  if peer then
    update_headings(peer, left)
  end
  update_headings(pane, right)
end

--- Align the visible rows without changing focus or the peer's horizontal scroll.
--- @param from integer
--- @param to   integer
local function align_view(from, to)
  local src = api.nvim_win_call(from, fn.winsaveview)
  api.nvim_win_call(to, function()
    local view = fn.winsaveview()
    if view.topline == src.topline and view.topfill == src.topfill then
      return
    end
    view.topline, view.topfill = src.topline, src.topfill
    if view.lnum ~= src.lnum then
      view.lnum, view.col, view.coladd = src.lnum, 0, 0
    end
    fn.winrestview(view)
  end)
end

api.nvim_create_autocmd('WinScrolled', {
  callback = function()
    local current = api.nvim_get_current_win()
    -- Several windows can scroll or resize in one event.
    for id, change in pairs(vim.v.event) do
      local win = util.tointeger(id)
      if win and (change.topline ~= 0 or change.topfill ~= 0) and api.nvim_win_is_valid(win) then
        local pane = patch_panes[api.nvim_win_get_buf(win)]
        local peer = pane_window(pane and pane.peer)
        if peer and pane.win == win then
          local peer_change = vim.v.event[tostring(peer)]
          local follow_peer = current == peer or (current ~= win and pane.side == 'old')
          if
            peer_change
            and (peer_change.topline ~= 0 or peer_change.topfill ~= 0)
            and follow_peer
          then
            align_view(peer, win)
          else
            align_view(win, peer)
          end
          return
        end
      end
    end
  end,
})

--- Mirror the visible fold states, including folds changed by native motions.
--- @param pane Gitsigns.PatchPane
local function sync_folds(pane)
  local win = pane_window(pane)
  local peer = pane.peer
  local other = pane_window(peer)
  if not win or not peer or not other then
    return
  end

  local enabled, level = vim.wo[win].foldenable, vim.wo[win].foldlevel
  local closed = enabled
      and api.nvim_win_call(win, function()
        return Layout.read_fold_states(pane.view.folds)
      end)
    or {}

  if
    vim.deep_equal(closed, pane.closed)
    and enabled == vim.wo[other].foldenable
    and level == vim.wo[other].foldlevel
  then
    return
  end
  pane.closed = closed

  api.nvim_win_call(other, function()
    local view = fn.winsaveview()
    if vim.wo.foldlevel ~= level then
      vim.wo.foldlevel = level
    end
    if vim.wo.foldenable ~= enabled then
      vim.wo.foldenable = enabled
    end
    Layout.restore_fold_states(pane.view.folds, closed)
    fn.winrestview(view)
  end)
  peer.closed = closed
  align_view(win, other)
end

--- @param owner Gitsigns.PatchPane
--- @param win   integer
local function refresh_after_redraw(owner, win)
  owner.redraw_pending = nil
  if
    not api.nvim_win_is_valid(win)
    or api.nvim_win_get_tabpage(win) ~= api.nvim_get_current_tabpage()
  then
    return
  end
  local active = patch_panes[api.nvim_get_current_buf()]
  if active and (active == owner or active == owner.peer) then
    sync_folds(active)
  end
  refresh_headings(owner)
end

-- Refresh after redraw so folds, scroll and resize use the current viewport.
api.nvim_set_decoration_provider(ns_fold, {
  on_win = function(_, win, buf)
    local pane = patch_panes[buf]
    if not pane or win ~= pane.win then
      return false
    end
    local char = vim.wo[win].fillchars:match('diff:(.*)') or '-'
    pane.filler_text = fn.strcharpart(char, 0, 1):rep(api.nvim_win_get_width(win))
    local owner = pane.side == 'old' and pane.peer or pane
    if not owner.redraw_pending then
      owner.redraw_pending = true
      vim.schedule(function()
        refresh_after_redraw(owner, win)
      end)
    end
    return true
  end,

  on_line = function(_, _, buf, line)
    local pane = patch_panes[buf]
    local row = pane.rows[line + 1]
    if row and row.filler then
      api.nvim_buf_set_extmark(buf, ns_filler, line, 0, {
        virt_text = { { pane.filler_text, 'DiffDelete' } },
        virt_text_win_col = 0,
        ephemeral = true,
      })
    end
  end,
})

--- Put a file header and its section banner at the top of the current pane.
--- @param pane Gitsigns.PatchPane
--- @param lnum integer
local function show_file_header(pane, lnum)
  local folded = fn.foldclosed(lnum) == lnum
  local section = pane.rows[lnum - 1] and pane.rows[lnum - 1].section
  local topline = section and lnum - 1 or lnum
  local topfill = section and section_topfill(topline) or (folded and 0 or file_topfill(lnum))
  fn.winrestview({ lnum = lnum, col = 0, topline = topline, topfill = topfill })
end

--- Align both patch panes at a file or hunk, without entering either window.
--- @param pane     Gitsigns.PatchPane
--- @param win      integer
--- @param lnum     integer
--- @param foldopen boolean
--- @param top?     boolean            Put a file header at the top of its window.
local function reveal_row(pane, win, lnum, foldopen, top)
  --- @param target integer
  local function reveal(target)
    api.nvim_win_call(target, function()
      if foldopen then
        vim.cmd.normal({ 'zv', bang = true })
      end
      if top then
        show_file_header(pane, lnum)
      end
    end)
  end

  reveal(win)
  local peer = pane.peer
  local other = pane_window(peer)
  if peer and other and win == pane.win then
    if not top then
      api.nvim_win_set_cursor(other, { lnum, 0 })
    end
    reveal(other)
    align_view(win, other)
  end
end

--- @param pane   Gitsigns.PatchPane
--- @param digits integer
local function configure_pane_window(pane, digits)
  vim.wo.foldmethod = 'manual'
  vim.wo.foldenable = true
  vim.wo.foldtext = ''
  vim.wo.foldminlines = 0
  vim.wo.foldcolumn = '1'

  -- Show source line numbers beside the sign column.
  vim.wo.signcolumn = config._statuscolumn and 'no' or 'yes'
  vim.wo.number = false
  vim.wo.relativenumber = false
  vim.wo.numberwidth = digits + 1
  vim.wo.statuscolumn =
    [[%{%v:lua.require'gitsigns.actions.diff_patch'.statuscolumn(v:lnum, v:virtnum)%}]]

  -- Reserve a row for the sticky float above the buffer text.
  vim.wo.winbar = ' '
  vim.opt_local.winhighlight:append({ WinBar = 'Normal', WinBarNC = 'Normal' })

  local first = pane.view.headers[1]
  if first then
    show_file_header(pane, first)
  else
    api.nvim_win_set_cursor(assert(pane.win), { 1, 0 })
  end
end

--- @param pane Gitsigns.PatchPane
--- @param step integer
local function jump_file_header(pane, step)
  local current = api.nvim_get_current_win()
  local lnum = api.nvim_win_get_cursor(current)[1]
  local headers = pane.view.headers
  local first = step > 0 and header_index(headers, lnum + 1) or header_index(headers, lnum) - 1
  local offset = step * (vim.v.count1 - 1)
  local index = math.max(1, math.min(#headers, first + offset))
  local target = headers[index]
  if target and (target - lnum) * step > 0 then
    reveal_row(pane, current, target, false, true)
  end
end

--- @param pane Gitsigns.PatchPane
--- @param lnum integer
--- @return Gitsigns.PatchViewRow?
local function backing_diff_row(pane, lnum)
  local row = pane.rows[lnum]
  if row and row.header and fn.foldclosed(lnum) == lnum then
    -- Open a closed file at its first change.
    return { text = '', file = row.file }
  elseif pane.peer and row and row.filler then
    return pane.peer.rows[lnum]
  end
  return row
end

--- @param pane   Gitsigns.PatchPane
--- @param win    integer
--- @param digits integer
--- @param gutter table<string, string | boolean | integer>
local function setup_pane(pane, win, digits, gutter)
  local buf = pane.buf
  pane.win = win

  api.nvim_win_call(win, function()
    configure_pane_window(pane, digits)
  end)

  local function nmap(lhs, rhs, desc)
    vim.keymap.set('n', lhs, rhs, { buffer = buf, desc = desc })
  end

  nmap(']f', function()
    jump_file_header(pane, 1)
  end, 'Next file header')

  nmap('[f', function()
    jump_file_header(pane, -1)
  end, 'Previous file header')

  nmap(']c', function()
    require('gitsigns').nav_hunk('next')
  end, 'Next patch hunk')

  nmap('[c', function()
    require('gitsigns').nav_hunk('prev')
  end, 'Previous patch hunk')

  local opening --- @type Gitsigns.async.Task<nil>?

  nmap('<CR>', function()
    if opening and opening:status() ~= 'dead' then
      return
    end
    local row = backing_diff_row(pane, api.nvim_win_get_cursor(0)[1])
    if row and row.file and not row.file.error then
      opening = async.run(BackingDiff.open, pane.view.repo, row, gutter)
      opening:raise_on_error()
    end
  end, 'Open full file diff')

  nmap('g?', function()
    FileTree.show_help(buf, 'Patch buffer')
  end, 'Show available keys')

  nmap('q', FileTree.close_tab, 'Close review')
  nmap('R', function()
    pane.view:refresh_async()
  end, 'Refresh patch')

  if pane.peer then
    -- Wrapped lines and independent folds would shift the aligned rows.
    vim.wo[win].wrap = false
    vim.wo[win].scrollbind = false
    vim.wo[win].cursorbind = true
  end

  api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    callback = function()
      if api.nvim_get_current_win() == win then
        sync_folds(pane)
      end
    end,
  })
end

--- @param pane  Gitsigns.PatchPane
--- @param first integer
--- @param lines string[]
local function write_lines(pane, first, lines)
  local buf = pane.buf
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, first, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

--- @param pane  Gitsigns.PatchPane
--- @param first integer
--- @param last integer
--- @return integer max_lnum
local function paint_rows(pane, first, last)
  local buf = pane.buf
  local max_lnum = 0
  for i = first, last do
    local row = assert(pane.rows[i])
    max_lnum = math.max(max_lnum, row.lnum or 0)
    if row.header or row.section then
      set_header_lines(buf, i, row)
    end
    if row.hl then
      api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { line_hl_group = row.hl })
    end
    local peer_row = pane.peer and pane.peer.rows[i]
    if row.no_nl_at_eof or (peer_row and peer_row.no_nl_at_eof) then
      -- Pad the opposite pane so the note preserves split alignment.
      local note = row.no_nl_at_eof and '\\ No newline at end of file' or ''
      api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
        virt_lines = { { { note, 'GitSignsNoEOLPreview' } } },
      })
    end
  end
  return max_lnum
end

--- @class Gitsigns.PatchView
--- @field repo           Gitsigns.Repo
--- @field source_win     integer
--- @field source_buf     integer
--- @field split          boolean
--- @field revision?      string
--- @field paths?         string[]
--- @field cwd            string
--- @field show_commit?   boolean
--- @field staging?       boolean
--- @field load_task?     Gitsigns.async.Task<nil>
--- @field on_open?       fun(err?: any)
--- @field progress?      string
--- @field indexes        table<string, Gitsigns.PatchIndex>
--- @field index_task?    Gitsigns.async.Task<nil>
--- @field index_pending? boolean
--- @field stop_updates?  fun()
--- @field panes          Gitsigns.PatchPane[]                                Target pane first, then the base pane in split mode.
--- @field hunks          Gitsigns.PatchHunk[]
--- @field folds          [integer, integer][]
--- @field headers        integer[]                                           Ordered header rows shared by both panes.
--- @field file_headers   table<string, integer>
--- @field max_lnum       integer
--- @field sidebar?       Gitsigns.FileTree
--- @field displayed?     boolean Layout is ready and the startup window no longer needs rollback.
--- @field opened_tab?    integer
--- @field startup?       { win: integer, buffer: Gitsigns.BufferHandle }
--- @field pending_visit? { key: string, keep_focus: boolean, lnum: integer, focus: integer }
local PatchView = {}
PatchView.__index = PatchView

--- @return Gitsigns.PatchPane?, integer?
function PatchView:visible_pane()
  for _, pane in ipairs(self.panes) do
    local win = pane_window(pane)
    if win then
      return pane, win
    end
  end
end

--- @param key        string
--- @param keep_focus boolean
--- @param focus?     integer Window to keep focused while waiting for a refreshed file.
function PatchView:visit(key, keep_focus, focus)
  local target, win = self:visible_pane()
  if not target or not win then
    return
  end

  local sidebar = assert(self.sidebar)
  local header = self.file_headers[key]
  if not header then
    -- The file list is ready before the contents of every section are available.
    self.pending_visit = {
      key = key,
      keep_focus = keep_focus,
      lnum = api.nvim_win_get_cursor(sidebar.win)[1],
      focus = focus or sidebar.win,
    }
    return
  end

  self.pending_visit = nil
  reveal_row(target, win, header, false, true)
  sidebar:mark_key(key)
  if not keep_focus then
    api.nvim_set_current_win(win)
  end
end

function PatchView:visit_pending()
  local request = self.pending_visit
  if not request or not self.file_headers[request.key] then
    return
  end

  self.pending_visit = nil
  local sidebar = self.sidebar
  if
    sidebar
    and api.nvim_win_is_valid(sidebar.win)
    and api.nvim_get_current_win() == request.focus
    and api.nvim_win_get_cursor(sidebar.win)[1] == request.lnum
  then
    self:visit(request.key, request.keep_focus)
  end
end

--- @param pane Gitsigns.PatchPane
function PatchView:mark_current(pane)
  local sidebar = self.sidebar
  if sidebar and api.nvim_get_current_win() == pane.win then
    local row = pane.rows[api.nvim_win_get_cursor(0)[1]]
    if row and row.file then
      sidebar:mark_key(row.file.key)
    end
  end
end

--- @param pane Gitsigns.PatchPane
local function release_pane(pane)
  local buf = pane.buf
  patch_panes[buf] = nil
  local view = pane.view
  if view.stop_updates and not (pane.peer and patch_panes[pane.peer.buf]) then
    view.stop_updates()
    view.stop_updates = nil
  end
  CurrentLineBlame.set_source(buf)
  Navigation.set_source(buf)
  view.repo:unref()
  Signs.clear_signs(buf)
  vim.schedule(function()
    update_headings(pane)
    local peer = pane_window(pane.peer)
    if peer then
      api.nvim__redraw({ win = peer, valid = false, flush = true })
    end
  end)
end

--- @param pane          Gitsigns.PatchPane
--- @param previous_lnum integer
--- @return integer
local function skip_section_anchor(pane, previous_lnum)
  local lnum = api.nvim_win_get_cursor(0)[1]
  local row = pane.rows[lnum]
  if row and row.section then
    local down = lnum == 1 or lnum >= previous_lnum
    local at_top = fn.line('w0') == lnum
    vim.cmd.normal({ down and 'j' or 'k', bang = true })
    if down and at_top then
      -- Keep the banner in view after a jump to its anchor, such as gg.
      fn.winrestview({ topline = lnum, topfill = section_topfill(lnum) })
    end
  end
  return api.nvim_win_get_cursor(0)[1]
end

--- @param side? 'old' | 'new'
--- @return Gitsigns.PatchPane
function PatchView:make_pane(side)
  local buf = api.nvim_create_buf(false, true)
  local repo = self.repo:ref()

  --- @type Gitsigns.PatchPane
  local pane = {
    buf = buf,
    side = side,
    view = self,
    rows = {},
    filler_text = '',
    header_windows = {},
  }

  self.panes[#self.panes + 1] = pane
  patch_panes[buf] = pane

  Navigation.set_source(buf, {
    default_target = 'all',
    ranges = function(target, greedy)
      return navigation_ranges(pane, target, greedy)
    end,
    reveal = function(lnum, foldopen)
      reveal_row(pane, api.nvim_get_current_win(), lnum, foldopen)
    end,
  })

  CurrentLineBlame.set_source(buf, {
    username = repo.username,
    read = function(lnum, opts)
      local row = pane.rows[lnum]
      local blame_info = blame_row(repo, row, opts)
      async.schedule()
      if row == pane.rows[lnum] then
        return blame_info
      end
    end,
  })

  vim.bo[buf].bufhidden = 'wipe'

  api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      release_pane(pane)
    end,
  })

  local previous_lnum = 1

  api.nvim_create_autocmd({ 'CursorMoved', 'BufEnter', 'WinEnter' }, {
    buffer = buf,
    callback = function()
      if api.nvim_get_current_win() == pane.win then
        previous_lnum = skip_section_anchor(pane, previous_lnum)
        self:mark_current(pane)
      end
    end,
  })

  local name = side and ('Patch (' .. side .. ')') or 'Patch'
  api.nvim_buf_set_name(buf, ('gitsigns-patch://%s//%d/%s'):format(repo.gitdir, buf, name))
  vim.bo[buf].modifiable = false
  return pane
end

--- @private
--- @param digits     integer
--- @param comparison Gitsigns.DiffComparison
function PatchView:display(digits, comparison)
  local pane = assert(self.panes[1])
  for _, target in ipairs(self.panes) do
    vim.bo[target.buf].filetype = 'gitsigns-patch'
  end

  local gutter = {
    number = vim.wo.number,
    relativenumber = vim.wo.relativenumber,
    numberwidth = vim.wo.numberwidth,
    signcolumn = vim.wo.signcolumn,
    statuscolumn = vim.wo.statuscolumn,
    foldcolumn = vim.wo.foldcolumn,
    conceallevel = vim.wo.conceallevel,
    concealcursor = vim.wo.concealcursor,
  }

  if FileTree.can_reuse_tab() then
    -- Keep the startup buffer available until the layout is ready.
    self.startup = {
      win = api.nvim_get_current_win(),
      buffer = DiffBuffers.hold(api.nvim_get_current_buf(), false, true),
    }
  else
    self.opened_tab = FileTree.open_tab()
    vim.bo.bufhidden = 'wipe'
  end
  api.nvim_win_set_buf(0, pane.buf)
  local win = api.nvim_get_current_win()
  self.sidebar = FileTree.open({
    name = ('gitsigns-diff://%s//%d'):format(self.repo.gitdir, api.nvim_get_current_tabpage()),
    revision = self.revision,
    sections = comparison.sections,
    commit = comparison.commit,
    changes = true,
    open_desc = 'Jump to file or toggle directory fold',
    on_select = function(node, keep_focus)
      if node and not node.directory then
        self:visit(node.key, keep_focus)
      end
    end,
  })
  self.sidebar:map('R', 'Refresh patch', function()
    self:refresh_async()
  end)

  api.nvim_set_current_win(win)

  local old_pane = pane.peer
  if old_pane then
    local old_win = api.nvim_open_win(old_pane.buf, false, {
      split = 'left',
      win = win,
    })
    setup_pane(old_pane, old_win, digits, gutter)
  end
  setup_pane(pane, win, digits, gutter)
  self.displayed = true
  self:release_startup(false)
end

function PatchView:watch_updates()
  local function index_changed()
    self.index_pending = true
    self:flush_index_updates()
  end

  local change = Git.on_changed(self.repo, index_changed)
  local unwatch = self.repo:has_watcher() and self.repo:on_update(index_changed)
  self.stop_updates = function()
    api.nvim_del_autocmd(change)
    if unwatch then
      unwatch()
    end
  end
end

--- Respect a focus change before opening. Once open, the review can load in the background.
function PatchView:is_active()
  if #self.panes == 0 then
    return api.nvim_get_current_win() == self.source_win
      and api.nvim_get_current_buf() == self.source_buf
  end
  return self:visible_pane() ~= nil
end

--- @private
--- @async
--- @generic T
--- @param source Gitsigns.DiffSource
--- @param active fun(): boolean
--- @param read fun(buf: integer, text: string[], comparison: string[], filter: string?): T
--- @return T?
function PatchView:with_source(source, active, read)
  local text, filter = Sources.read(self.repo, source)
  if not active() then
    return
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  local ref = DiffBuffers.hold(buf, true, false)

  local ok, result = pcall(function()
    local comparison = {} --- @type string[]
    if #text > 1 or (text[1] and text[1] ~= '') then
      Sources.populate(buf, text, nil, source.path, filter)
      comparison = Sources.comparison_lines(self.repo, source, buf, filter)
    end
    if active() then
      return read(buf, text, comparison, filter)
    end
  end)

  ref:release()
  if not ok then
    error(result, 0)
  end
  return result
end

--- @async
--- @param source Gitsigns.DiffSource
--- @param active fun(): boolean
--- @return Gitsigns.PatchCapture?
function PatchView:capture_source(source, active)
  return self:with_source(source, active, function(buf, text, comparison, filter)
    local lines = #comparison > 0 and api.nvim_buf_get_lines(buf, 0, -1, false) or {}
    Sources.set_filetype(buf, source.path)
    vim.bo[buf].modified = false

    return {
      syntax = Capture.capture_syntax(buf, 0, #lines),
      source = vim.tbl_extend('force', source, {
        encoding = vim.bo[buf].fileencoding,
        lines = lines,
        filter = filter,
        contents = not blame_revision(source) and vim.startswith(source.mode, '100') and text
          or nil,
      }) --[[@as Gitsigns.PatchSource]],
      lines = lines,
      projected = {},
      comparison = comparison,
    }
  end)
end

--- @param added?      integer
--- @param removed?    integer
--- @param binary?     boolean
--- @param padding_hl? Gitsigns.HlName
--- @return Gitsigns.VirtTextChunk[]
local function header_stats(added, removed, binary, padding_hl)
  local stats = diffstat(added, removed, binary)
  if #stats > 0 then
    local hl = padding_hl or 'Normal'
    table.insert(stats, 1, { '  ', hl })
    stats[#stats + 1] = { ' ', hl }
  end
  return stats
end

--- @param kind    Gitsigns.DiffSectionKind
--- @param entries Gitsigns.DiffEntry[]
--- @return Gitsigns.PatchLabel
local function section_label(kind, entries)
  local added, removed, binary = 0, 0, false
  for _, entry in ipairs(entries) do
    added = added + (entry.added or 0)
    removed = removed + (entry.removed or 0)
    binary = binary or entry.added == nil
  end
  return {
    title = kind == 'staged' and '  Staged changes' or '  Unstaged changes',
    stats = header_stats(added, removed, binary, 'StatusLine'),
    line_hl = 'StatusLine',
  }
end

--- @async
--- @param kind? Gitsigns.DiffSectionKind
--- @param entry Gitsigns.DiffEntry
--- @param active fun(): boolean
--- @return Gitsigns.PatchBlock?
function PatchView:read_file(kind, entry, active)
  local header =
    fn.strtrans(entry.oldpath and (entry.oldpath .. ' → ' .. entry.path) or entry.path)
  local staged = kind == 'staged'
  local suffix = staged and '  ·  Staged' or ''
  if
    entry.before.kind ~= 'missing'
    and entry.after.kind ~= 'missing'
    and entry.before.mode ~= entry.after.mode
  then
    suffix = suffix .. ('  ·  mode %s → %s'):format(entry.before.mode, entry.after.mode)
  end
  local block = { rows = {}, old_rows = self.split and {} or nil, offset = 0 } --- @type Gitsigns.PatchBlock
  --- @type Gitsigns.PatchFile
  local file = {
    key = FileTree.key(entry.path, kind),
    title = '  ' .. header .. suffix,
    status_col = suffix ~= '' and (#header + 2) or nil,
    stats = header_stats(entry.added, entry.removed),
    old = entry.before,
    new = entry.after,
    staged = staged,
    hunks = {},
    block = block,
  }
  block.file = file
  if entry.added == nil then
    return block
  end

  local ok, old, new = pcall(function()
    local before = self:capture_source(file.old, active)
    if before and active() then
      return before, self:capture_source(file.new, active)
    end
  end)
  if not active() then
    return
  elseif not ok then
    file.error = 'Could not load patch: ' .. fn.strtrans(tostring(old))
    return block
  end

  if not old or not new then
    return
  end
  local alignment_opts --- @type Gitsigns.DiffOpts?
  local opts = config.diff_opts
  if self.split and opts.internal and opts.ignore_blank_lines then
    alignment_opts = vim.deepcopy(opts)
    alignment_opts.ignore_blank_lines = nil
  end
  local hunks = require('gitsigns.diff')(old.comparison, new.comparison)
  for _, hunk in ipairs(hunks) do
    file.hunks[#file.hunks + 1] = { staged = staged, file = file, diff = hunk, signs = {} }
  end
  local first = hunks[1]
  if first then
    old.source.first_change = first.removed.start
    new.source.first_change = first.added.start
  end
  file.old, file.new = old.source, new.source
  block.content = { old = old, new = new, alignment_opts = alignment_opts }
  return block
end

--- @param source Gitsigns.DiffSource
--- @return Gitsigns.IndexEntry
local function index_entry(source)
  return source.intent_to_add
    or (
      source.kind == 'missing' and { kind = 'absent' }
      or { kind = 'blob', oid = source.oid, mode = source.mode }
    )
end

--- @param indexes table<string, Gitsigns.PatchIndex>
--- @param file Gitsigns.PatchFile
--- @param capture Gitsigns.PatchCapture
--- @param comparison_base string
local function track_index(indexes, file, capture, comparison_base)
  local base = capture.source
  local entry = index_entry(base)
  local index = indexes[base.path]
  if not index then
    index = {
      base = base,
      text = capture.comparison,
      entry = entry,
      comparison_base = comparison_base,
      hunks = {},
    }
    indexes[base.path] = index
  end
  -- Git may have changed the index between the two comparisons.
  if vim.deep_equal(entry, index.entry) then
    file.index = index
    vim.list_extend(index.hunks, file.hunks)
  end
end

--- @param row Gitsigns.PatchViewRow
--- @return Gitsigns.PatchBlock
local function shared_block(row)
  return { rows = { row }, offset = 0 }
end

--- @param block Gitsigns.PatchBlock
function PatchView:index_block(block)
  local pane = assert(self.panes[1])
  local offset = #pane.rows
  block.offset = offset
  for _, target in ipairs(self.panes) do
    vim.list_extend(target.rows, block_rows(target, block))
  end

  local file = block.file
  if file then
    local header = offset + 1
    self.headers[#self.headers + 1] = header
    self.file_headers[file.key] = header
    vim.list_extend(self.hunks, file.hunks)
    local context, outer = Layout.fold_ranges(block)
    self.folds[#self.folds + 1] = assert(outer)
    vim.list_extend(self.folds, context)
  end
end

--- @param block Gitsigns.PatchBlock
function PatchView:paint_block(block)
  local pane = assert(self.panes[1])
  local first, last = block.offset + 1, block.offset + #block.rows
  for _, target in ipairs(self.panes) do
    if api.nvim_buf_is_valid(target.buf) then
      self.max_lnum = math.max(self.max_lnum, paint_rows(target, first, last))
    end
  end
  if block.content and block.file then
    decorate(pane.peer or pane, pane, block)
    block.content = nil
  end
end

--- @param pane Gitsigns.PatchPane
--- @param first integer
--- @param blocks Gitsigns.PatchBlock[]
--- @param footer? string
local function write_blocks(pane, first, blocks, footer)
  local lines = {} --- @type string[]
  for _, block in ipairs(blocks) do
    for _, row in ipairs(block_rows(pane, block)) do
      lines[#lines + 1] = row.text
    end
  end
  if footer then
    lines[#lines + 1] = footer
  end
  write_lines(pane, first, lines)
end

--- @param blocks Gitsigns.PatchBlock[]
--- @param comparison Gitsigns.DiffComparison
function PatchView:append(blocks, comparison)
  local pane = self.panes[1]
  if not pane then
    pane = self:make_pane(self.split and 'new' or nil)
    if self.split then
      local old_pane = self:make_pane('old')
      pane.peer, old_pane.peer = old_pane, pane
    end
  end

  local first = #pane.rows
  for _, block in ipairs(blocks) do
    self:index_block(block)
  end
  for _, target in ipairs(self.panes) do
    if api.nvim_buf_is_valid(target.buf) then
      write_blocks(target, first, blocks, self.progress)
    end
  end
  for _, block in ipairs(blocks) do
    self:paint_block(block)
  end

  local digits = #tostring(self.max_lnum)
  if not pane.win then
    self:display(digits, comparison)
  end

  for _, target in ipairs(self.panes) do
    local win = pane_window(target)
    if win then
      for _, block in ipairs(blocks) do
        Layout.append_folds(win, block, digits)
      end
      self:mark_current(target)
    end
  end

  self:visit_pending()
end

--- @async
--- @param kind Gitsigns.DiffSectionKind?
--- @param entry Gitsigns.DiffEntry
--- @param comparison Gitsigns.DiffComparison
--- @param active fun(): boolean
--- @return Gitsigns.PatchBlock?
function PatchView:read_block(kind, entry, comparison, active)
  local block = self:read_file(kind, entry, active)
  async.schedule()
  if not block or not active() then
    return
  end

  local file, content = assert(block.file), block.content
  if content and not self.revision and not self.show_commit then
    track_index(
      self.indexes,
      file,
      file.staged and content.new or content.old,
      assert(comparison.base)
    )
  end
  return render_file(block)
end

--- @async
--- @param task Gitsigns.async.Task<nil>
function PatchView:load(task)
  local function active()
    return self.load_task == task and self:is_active()
  end
  if not active() then
    return
  end

  local sidebar = self.sidebar
  local previous --- @type Gitsigns.DiffNode?
  local focus --- @type integer?
  if sidebar then
    previous = sidebar.current_file
    if self.pending_visit then
      previous = sidebar.nodes[self.pending_visit.key] or previous
    end
    focus = api.nvim_get_current_win()
    self.progress = 'Refreshing patch...'
    self:clear()
  end

  local comparison = git_diff.read(self.repo, self.revision, self.paths, self.cwd, self.show_commit)
  if not active() then
    return
  end
  local loaded, total = 0, 0
  if sidebar then
    if api.nvim_win_is_valid(sidebar.win) then
      local displayed = not self.pending_visit and previous or nil
      local node = sidebar:update(comparison.sections, comparison.commit, displayed)
      if node and not self.pending_visit then
        self:visit(node.key, true, focus)
      end
    end
    for _, group in ipairs(comparison.sections) do
      total = total + #group.entries
    end
    self.progress = ('Refreshing (%d/%d)'):format(loaded, total)
    self:write_footer(self.progress)
  end
  for _, group in ipairs(comparison.sections) do
    for i, entry in ipairs(group.entries) do
      if not active() then
        return
      end
      local block = self:read_block(group.kind, entry, comparison, active)
      if not block then
        return
      end

      local blocks = {} --- @type Gitsigns.PatchBlock[]
      if i == 1 and group.kind then
        blocks[1] = shared_block({ text = '', section = section_label(group.kind, group.entries) })
      end
      blocks[#blocks + 1] = block
      loaded = loaded + 1
      if sidebar then
        self.progress = ('Refreshing (%d/%d)'):format(loaded, total)
      end
      self:append(blocks, comparison)
    end
  end
  if loaded == 0 and active() then
    self:append({ shared_block({ text = 'No changes' }) }, comparison)
  end
end

function PatchView:clear()
  self.hunks, self.headers, self.folds, self.file_headers = {}, {}, {}, {}
  self.indexes = {}
  self.pending_visit = nil
  self.max_lnum = 0
  for _, pane in ipairs(self.panes) do
    pane.rows, pane.closed = {}, nil
    if api.nvim_buf_is_valid(pane.buf) then
      for _, namespace in ipairs({ ns, ns_header, ns_filler, ns_fold }) do
        api.nvim_buf_clear_namespace(pane.buf, namespace, 0, -1)
      end
      Signs.clear_signs(pane.buf)
    end
    local win = pane_window(pane)
    if win then
      api.nvim_win_call(win, function()
        vim.cmd('normal! zE')
      end)
    end
    update_headings(pane)
  end
  self:write_footer(self.progress)
end

--- @param text? string
function PatchView:write_footer(text)
  local lines = text and { text } or {}
  for _, pane in ipairs(self.panes) do
    if api.nvim_buf_is_valid(pane.buf) then
      write_lines(pane, #pane.rows, lines)
    end
  end
end

function PatchView:start_load()
  -- A superseded task can finish its current read and release its resources.
  -- Only the current task can update the view or complete the open request.
  local repo = self.repo:ref()
  local task --- @type Gitsigns.async.Task<nil>
  task = async.run(function()
    async.schedule()
    self:load(task)
  end)
  self.load_task = task
  task:await(vim.schedule_wrap(function(err)
    repo:unref()
    if self.load_task ~= task then
      return
    end
    self.load_task = nil
    if self.progress or (err and self.displayed) then
      local failure = self.progress and 'Could not refresh patch' or 'Could not load patch'
      self.progress = nil
      self:write_footer(err and failure or nil)
    end
    local on_open = self.on_open
    if on_open then
      self.on_open = nil
      on_open(err)
    elseif err then
      message.error('%s', err)
    end
    self:flush_index_updates()
  end))
end

function PatchView:refresh_async()
  if not self:is_active() then
    return
  end
  if self.staging then
    message.warn('Patch review is busy')
    return
  end
  self.index_pending = nil
  self:start_load()
end

--- @param hunk Gitsigns.PatchHunk
--- @param state Gitsigns.PatchStage
local function update_hunk_signs(hunk, state)
  for buf, signs in pairs(hunk.signs) do
    if api.nvim_buf_is_valid(buf) then
      local staged, unstaged = {}, {} --- @type Gitsigns.Sign[], Gitsigns.Sign[]
      for _, sign in ipairs(signs) do
        local is_staged = Staging.staged_at(state, sign.offset)
        if is_staged ~= Staging.staged_at(hunk.staged, sign.offset) then
          local moved = is_staged and staged or unstaged
          moved[#moved + 1] = sign
        end
      end
      local offset = hunk.file.block.offset
      if #staged > 0 then
        Signs.move_signs(buf, staged, true, offset)
      end
      if #unstaged > 0 then
        Signs.move_signs(buf, unstaged, false, offset)
      end
    end
  end
  hunk.staged = state
end

--- @async
--- @param indexes table<string, Gitsigns.PatchIndex>
function PatchView:sync_index(indexes)
  local function active()
    return self.indexes == indexes and not self.load_task and self:is_active()
  end
  if not active() then
    return
  end

  local previous = vim.tbl_map(function(index)
    return index.entry
  end, indexes)
  local comparison = git_diff.read(self.repo, nil, self.paths, self.cwd)
  local sources = {} --- @type table<string, Gitsigns.DiffSource>
  for _, group in ipairs(comparison.sections) do
    for _, entry in ipairs(group.entries) do
      sources[entry.path] = group.kind == 'staged' and entry.after or entry.before
    end
  end

  for path, index in pairs(indexes) do
    if not active() then
      return
    end
    local expected = previous[path]
    if
      index.entry == expected
      and index.comparison_base == comparison.base
      and #index.hunks > 0
    then
      local source = sources[path]
      local entry
      if not source then
        -- The file can disappear from the fresh diff as it becomes clean.
        entry = self.repo:index_entry(path)
      elseif source.revision ~= ':2' then
        entry = index_entry(source)
      end
      if entry and not vim.deep_equal(expected, entry) and active() then
        source = source
          or {
            kind = entry.kind == 'absent' and 'missing' or 'blob',
            path = path,
            oid = entry.oid or '',
            mode = entry.mode or Git.FileMode.missing,
          }
        if source.kind == 'missing' or vim.startswith(source.mode, '100') then
          local lines = self:with_source(source, active, function(_, _, comparison_lines)
            return comparison_lines
          end)
          local updates = lines and Staging.reconcile(self.repo, index, entry, lines)
          -- Staging can finish while the index read is in flight.
          if updates and active() and not self.staging and index.entry == expected then
            index.entry = entry
            for hunk, state in pairs(updates) do
              update_hunk_signs(hunk, state)
            end
          end
        end
      end
    end
  end
end

function PatchView:flush_index_updates()
  if not self.index_pending or self.load_task or self.index_task or self.staging then
    return
  end
  self.index_pending = nil
  if not self:is_active() or not next(self.indexes) then
    return
  end

  local repo, indexes = self.repo:ref(), self.indexes
  local task = async.run(function()
    self:sync_index(indexes)
  end)
  self.index_task = task
  task:await(vim.schedule_wrap(function(err)
    repo:unref()
    self.index_task = nil
    if err then
      log.eprintf('Could not update patch staging signs: %s', err)
    end
    self:flush_index_updates()
  end))
end

--- @param before Gitsigns.Hunk.Node
--- @param after Gitsigns.Hunk.Node
--- @return boolean
local function touches(before, after)
  return before.start + math.max(before.count, 1) == after.start + (after.count == 0 and 1 or 0)
end

--- @param before Gitsigns.PatchHunk
--- @param after Gitsigns.PatchHunk
--- @return boolean
local function contiguous(before, after)
  return before.file == after.file
    and touches(before.diff.removed, after.diff.removed)
    and touches(before.diff.added, after.diff.added)
end

--- @param rows Gitsigns.PatchViewRow[]
--- @param hunk Gitsigns.PatchHunk
--- @return integer first, integer last
local function greedy_range(rows, hunk)
  local function hunk_at(lnum)
    local row = rows[lnum]
    return row and row.hunk
  end

  local first, last = hunk_bounds(hunk)
  local left, right = hunk, hunk
  local prev = hunk_at(first - 1)
  while prev and contiguous(prev, left) do
    left = prev
    first = hunk_bounds(left)
    prev = hunk_at(first - 1)
  end
  local next_hunk = hunk_at(last + 1)
  while next_hunk and contiguous(right, next_hunk) do
    right = next_hunk
    local _, last_row = hunk_bounds(right)
    last = last_row
    next_hunk = hunk_at(last + 1)
  end
  return first, last
end

--- @param rows Gitsigns.PatchViewRow[]
--- @param first integer
--- @param last integer
--- @param whole_hunk boolean
--- @return table<Gitsigns.PatchHunk, Gitsigns.PatchSelection> selected, boolean has_unstaged
local function select_hunks(rows, first, last, whole_hunk)
  local selected = {} --- @type table<Gitsigns.PatchHunk, Gitsigns.PatchSelection>
  local has_unstaged = false
  for lnum = first, last do
    local row = rows[lnum]
    local hunk = row and row.hunk
    if row and hunk then
      local offsets = selected[hunk]
      if offsets == nil then
        local hunk_first, hunk_last = hunk_bounds(hunk)
        offsets = (whole_hunk or (first <= hunk_first and hunk_last <= last)) and true or {}
        selected[hunk] = offsets
      end
      if offsets == true then
        has_unstaged = has_unstaged or hunk.staged ~= true
      else
        local offset = assert(row.hunk_offset)
        offsets[offset] = true
        has_unstaged = has_unstaged or not Staging.staged_at(hunk.staged, offset)
      end
    end
  end
  return selected, has_unstaged
end

--- @async
--- @param index? Gitsigns.PatchIndex
--- @param selection table<Gitsigns.PatchHunk, Gitsigns.PatchSelection>
--- @param staging boolean
function PatchView:stage(index, selection, staging)
  if not self:is_active() then
    return
  end
  if self.staging or self.load_task then
    message.warn('Patch review is busy')
    return
  end
  if not index then
    message.error(Staging.stale_patch)
    return
  end

  self.staging = true
  local repo = self.repo:ref()
  local ok, err = pcall(function()
    local updates = Staging.apply(repo, index, selection, staging, function()
      return self:is_active()
    end)
    for hunk, state in pairs(updates) do
      update_hunk_signs(hunk, state)
    end
    local path = index.base.path
    Git.notify_changed(vim.fs.joinpath(repo.toplevel, path))
    require('gitsigns.manager').refresh_file(repo, path)
  end)
  repo:unref()
  self.staging = nil
  if not ok then
    message.error('%s', err)
  end
  self:flush_index_updates()
end

--- @param buf integer
--- @return Gitsigns.PatchPane?
local function staging_pane(buf)
  local pane = patch_panes[buf]
  if pane and (pane.view.revision or pane.view.show_commit) then
    message.error('Hunk staging is available in working-tree patches')
    return
  end
  return pane
end

--- @async
--- @param buf integer
--- @param lnum integer
--- @param range? [integer, integer]
--- @param greedy boolean
function M.stage_hunk(buf, lnum, range, greedy)
  local pane = staging_pane(buf)
  if not pane then
    return
  end
  local view = pane.view
  local first, last = lnum, lnum
  if range then
    first, last = math.min(range[1], range[2]), math.max(range[1], range[2])
  end
  local start_row, end_row = pane.rows[first], pane.rows[last]
  local file = start_row and start_row.file
  if range and (not file or not end_row or file ~= end_row.file) then
    message.error('Select lines in one patch file section')
    return
  end
  if not file then
    message.warn('No patch hunk at the cursor')
    return
  end
  local cursor_hunk = start_row and start_row.hunk
  if
    not range
    and greedy
    and config.diff_opts.internal
    and config.diff_opts.linematch
    and cursor_hunk
  then
    first, last = greedy_range(pane.rows, cursor_hunk)
  end
  local selection, stage = select_hunks(pane.rows, first, last, range == nil)
  if not next(selection) then
    message.warn(range and 'No patch hunks in the selection' or 'No patch hunk at the cursor')
    return
  end
  view:stage(file.index, selection, stage)
end

--- @async
--- @param buf integer
--- @param lnum integer
function M.stage_buffer(buf, lnum)
  local pane = staging_pane(buf)
  if not pane then
    return
  end
  local row = pane.rows[lnum]
  local file = row and row.file
  if not file then
    message.warn('No patch file at the cursor')
    return
  end

  local index = file.index
  if not index then
    if #file.hunks > 0 then
      message.error(Staging.stale_patch)
    else
      message.warn('No unstaged hunks in this file')
    end
    return
  end

  local selection = {} --- @type table<Gitsigns.PatchHunk, Gitsigns.PatchSelection>
  -- The staged and unstaged sections share the same index snapshot.
  for _, hunk in ipairs(index.hunks) do
    if hunk.staged ~= true then
      selection[hunk] = true
    end
  end
  if not next(selection) then
    message.warn('No unstaged hunks in this file')
    return
  end
  pane.view:stage(index, selection, true)
end

--- @param restore boolean
function PatchView:release_startup(restore)
  local startup = self.startup
  if not startup then
    return
  end

  local buf, win = startup.buffer.buf, startup.win
  local pane = self.panes[1]
  if
    restore
    and pane
    and api.nvim_win_is_valid(win)
    and api.nvim_win_get_buf(win) == pane.buf
    and api.nvim_buf_is_valid(buf)
  then
    pcall(api.nvim_win_set_buf, win, buf)
  end

  startup.buffer:release()
  self.startup = nil
  if
    not restore
    and api.nvim_buf_is_valid(buf)
    and #fn.win_findbuf(buf) == 0
    and api.nvim_buf_get_name(buf) == ''
    and not vim.bo[buf].modified
  then
    pcall(api.nvim_buf_delete, buf, {})
  end
end

function PatchView:discard()
  FileTree.close_failed_tab(self.opened_tab, self.source_win)
  local sidebar = self.sidebar
  if sidebar and api.nvim_buf_is_valid(sidebar.buf) then
    api.nvim_buf_delete(sidebar.buf, { force = true })
  end
  for _, pane in ipairs(self.panes) do
    if api.nvim_buf_is_valid(pane.buf) then
      api.nvim_buf_delete(pane.buf, { force = true })
    end
  end
end

--- @async
--- @param repo        Gitsigns.Repo
--- @param revision    string?
--- @param paths       string[]?
--- @param cwd         string
--- @param show_commit boolean?
--- @param source_win  integer
--- @param source_buf  integer
--- @param split       boolean
function M.open(repo, revision, paths, cwd, show_commit, source_win, source_buf, split)
  --- @type Gitsigns.PatchView
  local view = setmetatable({
    repo = repo,
    source_win = source_win,
    source_buf = source_buf,
    split = split,
    revision = revision,
    paths = paths,
    cwd = cwd,
    show_commit = show_commit,
    indexes = {},
    panes = {},
    hunks = {},
    folds = {},
    headers = {},
    file_headers = {},
    max_lnum = 0,
  }, PatchView)

  if not revision and not show_commit then
    view:watch_updates()
  end

  local err = async.await(1, function(done)
    view.on_open = done
    view:start_load()
  end)
  if not view.displayed and view.stop_updates then
    view.stop_updates()
    view.stop_updates = nil
  end
  if err then
    if not view.displayed then
      view:release_startup(true)
      view:discard()
    end
    error(err, 0)
  end
end

return M
