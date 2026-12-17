local api = vim.api
local fn = vim.fn
local compare_entries = require('gitsigns.git.diff').compare_entries
local diffstat = require('gitsigns.render.virt').diffstat
local ns = api.nvim_create_namespace('gitsigns_diff')
local ns_selection = api.nvim_create_namespace('gitsigns_diff_selection')
local ns_header = api.nvim_create_namespace('gitsigns_diff_header')
local M = {}

local HIGHLIGHTS = {
  A = 'GitSignsAdd',
  D = 'GitSignsDelete',
  M = 'GitSignsChange',
  ['?'] = 'GitSignsUntracked',
  [' '] = 'Comment',
}

--- @class Gitsigns.DiffNode
--- @field key string Tree position by section and path, or just the path for revision diffs.
--- @field lnum integer
--- @field section? Gitsigns.DiffSectionKind Git comparison used for previews and staging.
--- @field entries Gitsigns.DiffEntry[] The file itself or a directory's listed descendants.
--- @field directory? boolean
--- @field just_staged? boolean Keep the displayed file's place in Unstaged.
--- @field name_col? integer Byte offset of the filename.
--- @field file_index? integer Position in file navigation order.

--- @class Gitsigns.DiffDirectory : Gitsigns.DiffNode
--- @field name string
--- @field added integer
--- @field removed integer
--- @field binary boolean

--- @param node Gitsigns.DiffNode
--- @return Gitsigns.DiffEntry
local function file_entry(node)
  assert(not node.directory, 'Expected a file row')
  return assert(node.entries[1])
end

--- Fit closed directories and the header separator to the panel width.
--- @param win integer
--- @param header_lines integer
--- @param dirs table<string, Gitsigns.DiffDirectory>
local function resize_panel(win, header_lines, dirs)
  local panel, width = api.nvim_win_get_buf(win), api.nvim_win_get_width(win)

  -- Reserve space for counts and stats before clipping each closed directory label.
  local folds = {} --- @type table<string, Gitsigns.VirtTextChunk[]>
  for _, dir in pairs(dirs) do
    local count = ('(%d)'):format(#dir.entries)
    local stats = diffstat(dir.added, dir.removed, dir.binary)
    local stats_width = 0
    for _, chunk in ipairs(stats) do
      stats_width = stats_width + fn.strdisplaywidth(chunk[1])
    end

    -- %S clips by display cells, including wide characters and folder icons.
    local name_width = math.max(0, width - #count - stats_width - 2)
    local name = fn.printf('%.' .. name_width .. 'S', dir.name)
    local padding = math.max(1, width - fn.strdisplaywidth(name) - #count - stats_width - 1)
    folds[tostring(dir.lnum)] = vim.list_extend({
      { name .. ' ', 'Directory' },
      { count, 'Comment' },
      { string.rep(' ', padding), 'Normal' },
    }, stats)
  end

  vim.b[panel].gitsigns_diff_foldtext = folds

  -- A virtual separator follows the header without adding a selectable row.
  api.nvim_buf_set_extmark(panel, ns_header, header_lines - 1, 0, {
    id = 1,
    virt_lines = { { { string.rep('─', width), 'WinSeparator' } } },
  })
end

--- @param path string
--- @param section? Gitsigns.DiffSectionKind
--- @return string
function M.key(path, section)
  return section and section .. '/' .. path or path
end

--- Show a buffer's mappings in a focused popup.
--- @param buf integer
--- @param title string
--- @param extra? Gitsigns.LineSpec[]
function M.show_help(buf, title, extra)
  local popup = require('gitsigns.popup')
  popup.close('diff_help')

  -- Plain text inherits the popup's colors when the highlight list is empty.
  local lines = { { { title, 'Title' } } } --- @type Gitsigns.LineSpec[]
  for _, map in ipairs(api.nvim_buf_get_keymap(buf, 'n')) do
    local key = map.lhs == ' ' and '<Space>' or map.lhs
    lines[#lines + 1] = { { ('%-8s %s'):format(key, map.desc or map.rhs), {} } }
  end

  if extra then
    vim.list_extend(lines, extra)
  end
  vim.list_extend(lines, {
    { { '', {} } },
    { { 'q / <Esc> / g?  Close this help', 'Comment' } },
  })

  local win, help_buf =
    popup.create(lines, require('gitsigns.config').config.preview_config, 'diff_help')
  for _, key in ipairs({ '<Esc>', 'g?' }) do
    vim.keymap.set('n', key, '<cmd>close<CR>', { buffer = help_buf, silent = true })
  end

  api.nvim_set_current_win(win)
end

--- @class Gitsigns.FileTree : Gitsigns.FileTreeOptions
--- @field buf integer
--- @field win integer
--- @field files Gitsigns.DiffNode[]
--- @field rows table<integer, Gitsigns.DiffNode>
--- @field nodes table<string, Gitsigns.DiffNode>
--- @field dirs table<string, Gitsigns.DiffDirectory>
--- @field header_lines integer
--- @field current_file? Gitsigns.DiffNode
local Tree = {}
Tree.__index = Tree

--- Keep the displayed row in Unstaged until another comparison opens. Use the
--- live Staged entry so the preview and file actions follow the index on refresh.
--- @param sections Gitsigns.DiffSection[]
--- @param displayed? Gitsigns.DiffNode
--- @return Gitsigns.DiffEntry?
local function just_staged_entry(sections, displayed)
  if not displayed or (displayed.section ~= 'unstaged' and not displayed.just_staged) then
    return
  end

  local path = file_entry(displayed).path
  for _, section in ipairs(sections) do
    for _, entry in ipairs(section.entries) do
      if entry.path == path then
        -- Unstaged comes first. A partial stage still has its own row there.
        return section.kind == 'staged' and entry or nil
      end
    end
  end
end

--- Append the file tree for one section to the panel.
--- @private
--- @param section Gitsigns.DiffSection
--- @param lines string[]
--- @param folds string[]
--- @param staged? Gitsigns.DiffEntry Extra row to show in Unstaged.
function Tree:append_section(section, lines, folds, staged)
  local entries = section.entries
  if staged then
    entries = vim.list_slice(entries)
    entries[#entries + 1] = staged
    table.sort(entries, compare_entries)
  end

  for _, entry in ipairs(entries) do
    local just_staged = entry == staged
    local parts = vim.split(entry.path, '/', { plain = true })
    local dir = ''

    -- Emit each ancestor once, then accumulate this file into its directory totals.
    for depth = 1, #parts - 1 do
      local name = assert(parts[depth])
      dir = dir .. name .. '/'
      local key = M.key(dir, section.kind)

      if not self.dirs[key] then
        -- Keep leading spaces in directory names visible.
        name = fn.strtrans(name):gsub('^ ', '\\ ')
        lines[#lines + 1] = string.rep('  ', depth - 1) .. ' ' .. name .. '/'

        local node = {
          key = key,
          lnum = #lines,
          section = section.kind,
          entries = {},
          directory = true,
          name = lines[#lines],
          added = 0,
          removed = 0,
          binary = false,
        }
        self.dirs[key] = node
        self.rows[#lines] = node
        self.nodes[key] = node
        folds[#lines] = '>' .. depth
      end

      -- Keep the path visible even if the last file in this directory was
      -- staged. Only real descendants count towards totals and bulk actions.
      if not just_staged then
        local stats = self.dirs[key]
        stats.entries[#stats.entries + 1] = entry
        stats.added = stats.added + (entry.added or 0)
        stats.removed = stats.removed + (entry.removed or 0)
        stats.binary = stats.binary or not entry.added
      end
    end

    -- Display rename origins in the label, but index the node by its destination.
    local path = fn.strtrans(parts[#parts])
    if entry.oldpath then
      path = fn.strtrans(entry.oldpath) .. ' -> ' .. path
    end

    local status = just_staged and '✓' or entry.status
    local prefix = string.rep('  ', #parts - 1) .. ' ' .. status .. ' '
    lines[#lines + 1] = prefix .. path

    -- A temporary row stays under its Unstaged key but opens the Staged comparison.
    local key = M.key(entry.path, section.kind)
    local node = {
      key = key,
      lnum = #lines,
      section = just_staged and 'staged' or section.kind,
      entries = { entry },
      just_staged = just_staged,
      name_col = #prefix,
      file_index = #self.files + 1,
    }
    self.files[#self.files + 1] = node
    self.rows[#lines] = node
    self.nodes[key] = node
    folds[#lines] = tostring(#parts - 1)
  end
end

--- Build panel lines and fold levels, updating the file and directory lookup tables.
--- @private
--- @param displayed? Gitsigns.DiffNode
--- @return string[] lines
--- @return string[] folds
--- @return integer[] headings Section heading line numbers.
function Tree:build_tree(displayed)
  -- Keep the commit metadata outside the file folds.
  local lines = {} --- @type string[]
  if self.commit then
    local sha, summary = assert(self.commit[1]):match('^(%S+) (.*)$')
    lines[1] = assert(sha)
    lines[2] = fn.strtrans(assert(summary))
  else
    lines[1] = 'Diff: ' .. fn.strtrans(self.revision or 'working tree')
  end
  self.header_lines = #lines

  local folds = {} --- @type string[]
  for i = 1, self.header_lines do
    folds[i] = '0'
  end

  -- Every lookup must refer to the same nodes after a render.
  self.dirs = {}
  self.files = {}
  self.rows = {}
  self.nodes = {}

  local headings = {} --- @type integer[]
  local staged = self.keep_just_staged and just_staged_entry(self.sections, displayed)
  for _, section in ipairs(self.sections) do
    local extra = section.kind == 'unstaged' and staged or nil
    if #section.entries > 0 or extra then
      if section.kind then
        if #headings > 0 then
          lines[#lines + 1] = ''
          folds[#lines] = '0'
        end

        lines[#lines + 1] = section.kind == 'unstaged' and 'Unstaged' or 'Staged'
        folds[#lines] = '0'
        headings[#headings + 1] = #lines
      end

      self:append_section(section, lines, folds, extra)
    end
  end

  -- The empty-state message and key legend also stay outside the tree folds.
  if #self.files == 0 then
    lines[#lines + 1] = 'No changes'
  end
  vim.list_extend(lines, { '', 'g? help  <CR> open/fold  q close' })

  for i = #folds + 1, #lines do
    folds[i] = '0'
  end

  return lines, folds, headings
end

--- @param buf      integer
--- @param lnum     integer
--- @param hl_group string
local function highlight_line(buf, lnum, hl_group)
  api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
    end_row = lnum,
    end_col = 0,
    hl_group = hl_group,
  })
end

--- Add header, status, icon, and diffstat decorations to the rendered lines.
--- @private
--- @param lines string[]
--- @param headings integer[]
function Tree:highlight_tree(lines, headings)
  highlight_line(self.buf, #lines, 'Comment')

  if self.commit then
    highlight_line(self.buf, 1, 'Identifier')
    highlight_line(self.buf, 2, 'Title')
  end

  for _, lnum in ipairs(headings) do
    highlight_line(self.buf, lnum, 'Title')
  end

  -- Decorate status columns independently; attach each file's diffstat only once.
  local has_devicons, devicons = pcall(require, 'nvim-web-devicons')
  for _, node in ipairs(self.files) do
    local lnum = node.lnum
    local entry = file_entry(node)
    local col = select(2, entry.path:gsub('/', '')) * 2 + 1

    if node.just_staged then
      api.nvim_buf_set_extmark(self.buf, ns, lnum - 1, col, {
        end_col = #assert(lines[lnum]),
        hl_group = 'GitSignsDiffStaged',
        priority = 40, -- Let QuickFixLine override the dimmed filename.
        virt_text = { { 'staged', 'GitSignsDiffStaged' } },
        virt_text_pos = 'right_align',
        hl_mode = 'combine',
      })
    else
      for j = 1, #entry.status do
        local hl = HIGHLIGHTS[entry.status:sub(j, j)] or 'GitSignsChange'
        if node.section == 'staged' or (j == 1 and #entry.status == 2) then
          hl = hl:gsub('GitSigns', 'GitSignsStaged')
        end
        api.nvim_buf_set_extmark(self.buf, ns, lnum - 1, col + j - 1, {
          end_col = col + j,
          hl_group = hl,
          virt_text = j == 1 and diffstat(entry.added, entry.removed) or nil,
          virt_text_pos = 'right_align',
          hl_mode = 'combine',
        })
      end
    end

    -- Fully staged files have a clean working-tree column.
    if not node.just_staged and entry.status:match('^%S $') then
      api.nvim_buf_set_extmark(self.buf, ns, lnum - 1, col + 3, {
        end_col = #assert(lines[lnum]),
        hl_group = 'GitSignsDiffStaged',
      })
    end

    if has_devicons then
      local icon, hl = devicons.get_icon(fn.fnamemodify(entry.path, ':t'), nil, { default = true })
      if icon then
        -- Place icons after the status without changing the tree's text or indentation.
        api.nvim_buf_set_extmark(self.buf, ns, lnum - 1, assert(node.name_col), {
          virt_text = { { icon .. ' ', hl } },
          virt_text_pos = 'inline',
          hl_mode = 'combine',
        })
      end
    end
  end

  -- Fold labels use the same directory icon as the expanded tree.
  for _, dir in pairs(self.dirs) do
    local col = assert(dir.name:find('%S')) - 1
    local lnum = dir.lnum
    api.nvim_buf_set_extmark(self.buf, ns, lnum - 1, col, {
      end_row = lnum,
      end_col = 0,
      hl_group = 'Directory',
      -- Devicons supplies file icons; use a Nerd Font folder for directories.
      virt_text = has_devicons and { { ' ', 'Directory' } } or nil,
      virt_text_pos = 'inline',
      hl_mode = 'combine',
    })

    if has_devicons then
      dir.name = dir.name:sub(1, col) .. ' ' .. dir.name:sub(col + 1)
    end
  end
end

--- Render the panel and configure its window.
--- @package
--- @param displayed? Gitsigns.DiffNode
function Tree:render(displayed)
  local panel, panel_win = self.buf, self.win
  local initial = vim.bo[panel].filetype ~= 'gitsigns-diff'

  -- Replace the text, lookup tables, and decorations as one render.
  local lines, folds, headings = self:build_tree(displayed)
  vim.b[panel].gitsigns_diff_folds = folds

  vim.bo[panel].modifiable = true
  api.nvim_buf_clear_namespace(panel, ns, 0, -1)
  api.nvim_buf_clear_namespace(panel, ns_selection, 0, -1)
  api.nvim_buf_set_lines(panel, 0, -1, false, lines)
  self:highlight_tree(lines, headings)

  vim.bo[panel].bufhidden = 'wipe'
  vim.bo[panel].modifiable = false
  if initial then
    vim.bo[panel].filetype = 'gitsigns-diff'
  end

  -- Hide editor furniture and use tree depth for folding, independent of status text.
  local wo = vim.wo[panel_win][0]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'

  wo.foldexpr = 'get(b:gitsigns_diff_folds, v:lnum - 1, 0)'
  wo.foldtext = 'b:gitsigns_diff_foldtext[v:foldstart]'
  wo.foldmethod = 'expr'
  wo.foldminlines = 0

  wo.wrap = true
  wo.linebreak = true
  wo.breakindent = true
  wo.spell = false
  wo.list = false

  wo.cursorline = true
  wo.winfixbuf = true
  wo.winfixwidth = true

  if initial then
    --- @diagnostic disable-next-line: deprecated
    api.nvim_win_set_width(panel_win, 36)
  end

  -- Begin with all files visible; refresh restores closed directories.
  resize_panel(panel_win, self.header_lines, self.dirs)
  wo.foldenable = true
  vim.cmd('normal! zR')
  local first = self.files[1]
  api.nvim_win_set_cursor(
    panel_win,
    { first and first.lnum or (self.commit and 1 or self.header_lines + 1), 0 }
  )
end

--- Mark the displayed file without moving the panel cursor.
--- @param node? Gitsigns.DiffNode
function Tree:mark(node)
  self.current_file = node
  if not node then
    api.nvim_buf_clear_namespace(self.buf, ns_selection, 0, -1)
    return
  end
  local lnum = node.lnum
  local line = assert(api.nvim_buf_get_lines(self.buf, lnum - 1, lnum, false)[1])

  -- Skip the indentation, status columns, and their separator.
  api.nvim_buf_set_extmark(self.buf, ns_selection, lnum - 1, assert(node.name_col), {
    id = 1, -- Move the panel's single selection mark after a successful open.
    end_col = #line,
    hl_group = 'QuickFixLine',
    priority = 50, -- Preserve file icon colors above the filename highlight.
  })
end

--- Find a row after a refresh. A file can move to the other section.
--- @private
--- @param previous Gitsigns.DiffNode
--- @return Gitsigns.DiffNode?
function Tree:find_node(previous)
  local nodes = self.nodes
  local node = nodes[previous.key]
  if node or previous.directory or not previous.section then
    return node
  end

  -- The temporary Unstaged row uses the Staged comparison. When its key
  -- disappears, either section can still contain the file.
  local entry = file_entry(previous)
  return nodes[M.key(entry.path, 'unstaged')] or nodes[M.key(entry.path, 'staged')]
end

--- Refresh the current tree window while preserving selection and closed folds.
--- @private
--- @param prev? Gitsigns.DiffNode
--- @return Gitsigns.DiffNode? displayed
function Tree:redraw_in_window(prev)
  local view = fn.winsaveview()
  local node = self.rows[view.lnum]

  -- Open parents while collecting folds so closed children are remembered too.
  local closed = {} --- @type string[]
  for lnum = self.header_lines + 1, api.nvim_buf_line_count(self.buf) do
    local row = self.rows[lnum]
    if row and row.directory and fn.foldclosed(lnum) == lnum then
      closed[#closed + 1] = row.key
      vim.cmd.foldopen({ range = { lnum } })
    end
  end

  self:render(prev)

  -- The displayed diff and the panel cursor can refer to different files.
  local displayed = prev and self:find_node(prev)
  self:mark(displayed)

  -- Keep the selected path when it survives; otherwise select a nearby file.
  if #self.files > 0 then
    local selected = node and self:find_node(node)
    local index = math.min(node and node.file_index or 1, #self.files)
    api.nvim_win_set_cursor(self.win, {
      selected and selected.lnum or assert(self.files[index]).lnum,
      selected and view.col or 0,
    })
  end

  -- Restore children before their parents, using paths because rows can move.
  for i = #closed, 1, -1 do
    local dir = self.dirs[closed[i]]
    if dir then
      vim.cmd.foldclose({ range = { dir.lnum } })
    end
  end
  -- Keep the scroll position while allowing a reload to move the selected row.
  view.lnum, view.col = unpack(api.nvim_win_get_cursor(self.win))
  fn.winrestview(view)
  return displayed
end

--- @param sections Gitsigns.DiffSection[]
--- @param commit? string[]
--- @param displayed? Gitsigns.DiffNode
--- @return Gitsigns.DiffNode? displayed
function Tree:update(sections, commit, displayed)
  self.sections, self.commit = sections, commit
  return self:redraw(displayed)
end

--- @param displayed? Gitsigns.DiffNode
--- @return Gitsigns.DiffNode? displayed
function Tree:redraw(displayed)
  -- Update panels in other windows or tabs without taking focus.
  return api.nvim_win_call(self.win, function()
    return self:redraw_in_window(displayed)
  end)
end

--- @param key string
--- @param desc string
--- @param callback fun()
function Tree:map(key, desc, callback)
  vim.keymap.set('n', key, callback, { buffer = self.buf, desc = desc })
end

--- @param keep_focus boolean
function Tree:select(keep_focus)
  local node = self.rows[api.nvim_win_get_cursor(self.win)[1]]
  if node and node.directory and not keep_focus then
    vim.cmd('normal! za')
  else
    self.on_select(node, keep_focus)
  end
end

--- @param count integer Signed offset, clamped to the available files.
function Tree:navigate(count)
  if #self.files == 0 or (self.can_navigate and not self.can_navigate()) then
    return
  end
  local current = self.current_file and assert(self.current_file.file_index) or 0
  local index = math.max(1, math.min(#self.files, current + count))
  if index == current then
    return
  end
  local file = assert(self.files[index])

  -- Move the cursor now so another key can act on the row during a refresh.
  api.nvim_win_call(self.win, function()
    api.nvim_win_set_cursor(self.win, { file.lnum, 0 })
    vim.cmd('normal! zv')
  end)
  self.on_select(file, true, true)
end

--- Mark a displayed file without moving an established tree selection.
--- @param key string
function Tree:mark_key(key)
  local node = self.nodes[key]
  if node and node ~= self.current_file and api.nvim_buf_is_valid(self.buf) then
    if not self.current_file then
      api.nvim_win_set_cursor(self.win, { node.lnum, 0 })
    end
    self:mark(node)
  end
end

--- @private
function Tree:show_navigation_help()
  local lines = {
    { { '', {} } },
    { { 'File buffers', 'Title' } },
    { { ']f / [f  Next / previous file (accepts count)', {} } },
  } --- @type Gitsigns.LineSpec[]
  if self.changes then
    lines[#lines + 1] = { { ']c / [c  Next / previous change', {} } }
  end
  M.show_help(self.buf, 'File panel', lines)
end

--- Reuse a pristine startup window. Floating UI does not count as a split.
--- @return boolean
function M.can_reuse_tab()
  return #api.nvim_list_tabpages() == 1
    and fn.winlayout()[1] == 'leaf'
    and api.nvim_buf_get_name(0) == ''
    and vim.bo.buftype == ''
    and not vim.bo.modified
    and api.nvim_buf_line_count(0) == 1
    and fn.getline(1) == ''
end

--- Close a review tab that failed to open and restore its source window.
--- @param tab? integer
--- @param win integer
function M.close_failed_tab(tab, win)
  if not tab or not api.nvim_tabpage_is_valid(tab) then
    return
  end

  local restore_focus = api.nvim_get_current_tabpage() == tab
  vim.cmd.tabclose({ args = { tostring(api.nvim_tabpage_get_number(tab)) }, mods = { hide = true } })
  if restore_focus and api.nvim_win_is_valid(win) then
    api.nvim_set_current_win(win)
  end
end

--- Record the new tab before user TabNew and TabNewEntered hooks run.
--- @param keepalt? boolean
--- @return integer
function M.open_tab(keepalt)
  local win = api.nvim_get_current_win()
  local tabs = api.nvim_list_tabpages()
  local tab --- @type integer?
  local record_tab = api.nvim_create_autocmd('WinNew', {
    callback = function()
      local current = api.nvim_get_current_tabpage()
      if not vim.tbl_contains(tabs, current) then
        tab = current
        return true
      end
    end,
  })
  local ok, err = pcall(vim.cmd.tabnew, { mods = { keepalt = keepalt } })
  if not tab then
    api.nvim_del_autocmd(record_tab)
  end
  if not ok then
    M.close_failed_tab(tab, win)
    error(err, 0)
  end
  return tab or api.nvim_get_current_tabpage()
end

function M.close_tab()
  local tab = api.nvim_get_current_tabpage()
  if #api.nvim_list_tabpages() == 1 then
    M.open_tab()
  end
  if api.nvim_tabpage_is_valid(tab) then
    vim.cmd.tabclose({ args = { tostring(api.nvim_tabpage_get_number(tab)) } })
  end
end

function Tree:setup_keymaps()
  self:map('<CR>', self.open_desc, function()
    self:select(false)
  end)
  self:map('<LeftRelease>', 'Open clicked entry or toggle directory fold', function()
    local mouse = fn.getmousepos()
    if mouse.winid == self.win and mouse.line > 0 then
      self:select(false)
    end
  end)
  self:map('<S-CR>', 'Show file and keep focus in the panel', function()
    self:select(true)
  end)
  self:map(']f', 'Next file', function()
    self:navigate(vim.v.count1)
  end)
  self:map('[f', 'Previous file', function()
    self:navigate(-vim.v.count1)
  end)
  self:map('g?', 'Show available keys', function()
    self:show_navigation_help()
  end)
  self:map('q', 'Close diff', M.close_tab)
end

--- The tree owns its buffer and update group. It never acquires a repository.
--- Callers own file opening, staging, and any resources used by on_select.
--- @class Gitsigns.FileTreeOptions
--- @field name string
--- @field sections Gitsigns.DiffSection[]
--- @field revision? string
--- @field commit? string[]
--- @field changes boolean Include change navigation in help.
--- @field keep_just_staged? boolean Keep the displayed file under Unstaged after staging.
--- @field open_desc string
--- @field can_navigate? fun(): boolean
--- @field on_select fun(node: Gitsigns.DiffNode?, keep_focus: boolean, navigate?: boolean)

--- @param opts Gitsigns.FileTreeOptions
--- @param win integer
--- @param buf integer
--- @return Gitsigns.FileTree
local function setup_tree(opts, win, buf)
  api.nvim_win_set_buf(win, buf)
  api.nvim_buf_set_name(buf, opts.name)
  local self = setmetatable(
    vim.tbl_extend('force', opts, {
      buf = buf,
      win = win,
      files = {},
      rows = {},
      nodes = {},
      dirs = {},
      header_lines = 0,
    }),
    Tree
  ) --[[@as Gitsigns.FileTree]]
  self:render()
  self:setup_keymaps()
  local group = api.nvim_create_augroup('gitsigns_tree_' .. buf, {})
  api.nvim_create_autocmd('WinResized', {
    group = group,
    callback = function()
      if api.nvim_win_is_valid(win) then
        resize_panel(win, self.header_lines, self.dirs)
      end
    end,
  })
  api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      api.nvim_del_augroup_by_id(group)
    end,
  })
  return self
end

--- @param opts Gitsigns.FileTreeOptions
--- @return Gitsigns.FileTree
function M.open(opts)
  vim.cmd.vsplit({ mods = { split = 'topleft', keepalt = true } })
  local win = api.nvim_get_current_win()
  local buf --- @type integer?
  local ok, tree = pcall(function()
    buf = api.nvim_create_buf(false, true)
    return setup_tree(opts, win, buf)
  end)
  if not ok then
    -- BufEnter can fail before the caller receives the tree and can close it.
    if api.nvim_win_is_valid(win) then
      pcall(api.nvim_win_close, win, true)
    end
    if buf and api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
    error(tree, 0)
  end
  return tree
end

M.entry = file_entry
return M
