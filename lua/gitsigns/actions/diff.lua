local async = require('gitsigns.async')
local cache = require('gitsigns.cache').cache
local git = require('gitsigns.git')
local git_diff = require('gitsigns.git.diff')
local diffthis = require('gitsigns.actions.diffthis')
local message = require('gitsigns.message')
local Unified = require('gitsigns.unified')
local DiffBuffers = require('gitsigns.diff_buffers')
local FileTree = require('gitsigns.file_tree')
local file_entry = FileTree.entry

local FileMode = git.FileMode
local Repo = git.Repo
local api = vim.api
local fn = vim.fn
local uv = vim.uv

--- @alias Gitsigns.DiffAction 'diff'|'navigate'|'target'|'base'|'stage'|'unstage'|'toggle'|'refresh'

--- @class (exact) Gitsigns.DiffRequest
--- @field how Gitsigns.DiffAction
--- @field keep_focus? boolean
--- @field node Gitsigns.DiffNode

--- @class (exact) Gitsigns.DiffPreview
--- @field right_buf integer
--- @field base_buf? integer Base used by the diff or by the initial hunk jump.
--- @field unified? Gitsigns.UnifiedView
--- @field node? Gitsigns.DiffNode File row used to open this comparison.
--- @field base? string Base revision when the comparison opened.
--- @field index_path? string Path of the split's private index buffer.

--- @class Gitsigns.DiffPanelContext
--- @field repo Gitsigns.Repo
--- @field revision? string
--- @field paths? string[]
--- @field cwd? string
--- @field show_commit? boolean
--- @field diff Gitsigns.DiffMode
--- @field on_close? fun() Release resources owned by the per-file panel.

--- Repository review panel.
--- @class Gitsigns.DiffPanel : Gitsigns.DiffPanelContext
--- @field base? string
--- @field target? string
--- @field tab integer
--- @field right_win integer
--- @field left_win? integer
--- @field preview? Gitsigns.DiffPreview Comparison last opened by the panel.
--- @field file? boolean Whether the displayed view is a file comparison.
--- @field tree Gitsigns.FileTree
--- @field scratch table<string, integer>
--- @field retained table<integer, Gitsigns.BufferHandle>
--- @field active_action? Gitsigns.DiffAction|'diff_keep_focus'
--- @field pending_refresh? boolean
--- @field pending_action? Gitsigns.DiffRequest
--- @field pending_preview? Gitsigns.DiffRequest Latest file selection or motion during a refresh.
local DiffPanel = {}
DiffPanel.__index = DiffPanel

--- @param entry Gitsigns.DiffEntry
--- @return string
local function target_mode(entry)
  return entry.worktree_mode or entry.after.mode
end

--- @param mode string
--- @return boolean
local function has_blob(mode)
  return mode ~= FileMode.missing and mode ~= FileMode.gitlink
end

--- Get one side of a file diff, reusing working buffers to preserve unsaved edits.
--- Missing files, gitlinks, and working-tree symlinks use scratch buffers.
--- @private
--- @async
--- @param entry Gitsigns.DiffEntry
--- @param side 'base'|'target'
--- @param section? Gitsigns.DiffSectionKind
--- @return Gitsigns.BufferHandle?
function DiffPanel:file_buffer(entry, side, section)
  local repo = self.repo
  local is_base = side == 'base'
  local from_index = is_base and section == 'unstaged'
  local revision = from_index and entry.before.oid or self[side]
  local mode = is_base and entry.before.mode or target_mode(entry)
  local path = is_base and entry.before.path or entry.path
  local file = repo.toplevel .. '/' .. path
  local worktree = not is_base and not revision
  local symlink = worktree and mode == FileMode.symlink

  -- Ordinary files use named buffers so edits and native cursor state survive revisits.
  if has_blob(mode) and not symlink then
    if worktree then
      local buf = fn.bufadd(file)
      local loaded = api.nvim_buf_is_loaded(buf)

      fn.bufload(buf)
      vim.bo[buf].buflisted = true
      return DiffBuffers.hold(buf, false, loaded)
    end

    if from_index then
      return DiffBuffers.blob(repo, entry.before.oid, path)
    end

    return DiffBuffers.revision(repo, assert(revision), path)
  end

  -- Special file types need synthetic contents, retained for the same review lifetime.
  local key = table.concat({ revision or '', mode, path }, '\0')
  local bufnr = self.scratch[key] --- @type integer?
  if bufnr and api.nvim_buf_is_loaded(bufnr) and not worktree then
    return DiffBuffers.hold(bufnr, false, true)
  end

  local text = {} --- @type string[]

  -- Submodules appear in Git's file list as gitlinks (mode 160000). Represent
  -- each side as a "Subproject commit <oid>" line so Neovim's file diff shows
  -- which commit the submodule moved from and to.
  if mode == FileMode.gitlink then
    local oid = is_base and entry.before.oid
      or (entry.after.mode == FileMode.gitlink and entry.after.oid or '(unknown)')
    if worktree then
      local subrepo = Repo.get(file)
      if subrepo then
        if subrepo.toplevel == file then
          local head, _, code = subrepo:command(
            { 'rev-parse', '--verify', 'HEAD' },
            { ignore_error = true }
          )
          oid = code == 0 and assert(head[1]) or '(unborn)'
        end
        subrepo:unref()
      end
    end

    text = { 'Subproject commit ' .. oid }
  elseif symlink then
    -- Git compares the link target, not the contents of the file it points to.
    local link = uv.fs_readlink(file)
    if not link then
      return
    end
    text = vim.split(link, '\n', { plain = true })
  end

  local created = not bufnr or not api.nvim_buf_is_valid(bufnr)
  local loaded = not created and api.nvim_buf_is_loaded(assert(bufnr))
  if created then
    bufnr = api.nvim_create_buf(false, true)
    self.scratch[key] = bufnr
    vim.bo[bufnr].bufhidden = 'wipe'
    vim.bo[bufnr].endofline = false
  end

  -- Working-tree symlinks and gitlinks can change while their buffers stay loaded.
  -- Leave unchanged text alone so revisits preserve the buffer's cursor state.
  assert(bufnr)
  if not loaded or not vim.deep_equal(api.nvim_buf_get_lines(bufnr, 0, -1, false), text) then
    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, text)
    vim.bo[bufnr].modifiable = false
    vim.bo[bufnr].modified = false
  end

  return DiffBuffers.hold(bufnr, created, loaded)
end

--- Show a commit message or file diff beside the panel, recreating closed splits.
--- Disable the previous diff before switching buffers and update window IDs in place.
--- @private
--- @async
--- @param preview Gitsigns.DiffPreview
--- @param jump? boolean Jump to the first hunk in a split diff.
--- @param keep_focus? boolean
--- @return boolean? shown
function DiffPanel:show_buffers(preview, jump, keep_focus)
  local base_buf = self.diff ~= 'none' and preview.base_buf or nil
  local split = base_buf ~= nil and self.diff == 'split'
  Unified.close(self.right_win, base_buf)
  self.file = base_buf ~= nil
  -- Stop cursor/scroll binding before either window switches buffers, so the
  -- previous file cannot move the next file's restored cursor.
  for _, win in ipairs({ self.right_win, self.left_win }) do
    if api.nvim_win_is_valid(win) then
      api.nvim_win_call(win, function()
        vim.cmd.diffoff()
      end)
    end
  end

  -- Messages and single-buffer views use only the right pane.
  if not split then
    if self.left_win and api.nvim_win_is_valid(self.left_win) then
      api.nvim_win_close(self.left_win, false)
    end
    self.left_win = nil
  end

  -- Switch recreated windows from the panel buffer to trigger deferred updates.
  if not api.nvim_win_is_valid(self.right_win) then
    self.right_win = api.nvim_open_win(self.tree.buf, false, { split = 'right', win = -1 })
  end

  if split and (not self.left_win or not api.nvim_win_is_valid(self.left_win)) then
    self.left_win =
      api.nvim_open_win(self.tree.buf, false, { split = 'left', win = self.right_win })
  end

  if not keep_focus then
    api.nvim_set_current_win(self.right_win)
  end
  api.nvim_win_set_buf(self.right_win, preview.right_buf)

  if split then
    -- Re-enable diff binding only after both windows show the new buffers.
    assert(self.left_win and base_buf)
    api.nvim_win_set_buf(self.left_win, base_buf)
    for _, win in ipairs({ self.left_win, self.right_win }) do
      api.nvim_win_call(win, function()
        vim.cmd.diffthis()
      end)
    end

    api.nvim_win_call(self.right_win, function()
      vim.cmd.diffupdate()
      if jump then
        vim.cmd('normal! gg')
        -- Do not skip a change or deletion at the first line.
        if fn.diff_hlID(1, 1) == 0 and fn.diff_filler(1) == 0 then
          vim.cmd('silent! normal! ]c')
        end
      end
    end)
  elseif base_buf then
    preview.unified = Unified.show(self.right_win, base_buf)
  end

  if not api.nvim_win_is_valid(self.tree.win) or not api.nvim_win_is_valid(self.right_win) then
    return
  end

  local previous = self.preview
  self.preview = preview
  local old_row = previous and previous.node
  if previous and old_row then
    if old_row.section == 'unstaged' then
      self:release_preview_buffer(previous.base_buf, preview)
    end
  end
  return true
end

--- Keep one reference per buffer for the lifetime of this panel.
--- @private
--- @param ref Gitsigns.BufferHandle
function DiffPanel:retain(ref)
  if self.retained[ref.buf] then
    ref:release()
  else
    self.retained[ref.buf] = ref
  end
end

--- Release a previous preview buffer when neither side still uses it.
--- @private
--- @param buf?    integer
--- @param preview Gitsigns.DiffPreview
function DiffPanel:release_preview_buffer(buf, preview)
  if buf and buf ~= preview.base_buf and buf ~= preview.right_buf then
    local ref = self.retained[buf]
    if ref then
      self.retained[buf] = nil
      ref:release()
    end
  end
end

--- @package
function DiffPanel:release()
  for _, ref in pairs(self.retained) do
    ref:release()
  end
  self.retained = {}
end

--- Compare the file data that determines which buffers the diff displays.
--- @param prev Gitsigns.DiffEntry
--- @param current Gitsigns.DiffEntry
--- @return boolean
local function file_versions_changed(prev, current)
  local mode = target_mode(current)
  return prev.before.oid ~= current.before.oid
    or prev.before.mode ~= current.before.mode
    or target_mode(prev) ~= mode
    or prev.before.path ~= current.before.path
    or (mode == FileMode.gitlink and prev.after.oid ~= current.after.oid)
end

--- Check whether the preview we opened is still active in its panes.
--- @private
--- @return Gitsigns.DiffPreview?
function DiffPanel:active_preview()
  local preview = self.preview
  local tree = self.tree
  local left, right = self.left_win, self.right_win
  if
    not preview
    or not api.nvim_win_is_valid(tree.win)
    or api.nvim_win_get_buf(tree.win) ~= tree.buf
    or not api.nvim_win_is_valid(right)
    or api.nvim_win_get_buf(right) ~= preview.right_buf
    or Unified.get_view(right) ~= preview.unified
    or vim.wo[right].diff ~= (left ~= nil)
  then
    return
  end

  if
    left
    and (
      not api.nvim_win_is_valid(left)
      or api.nvim_win_get_buf(left) ~= preview.base_buf
      or not vim.wo[left].diff
    )
  then
    return
  end
  return preview
end

--- Return the index path for a split that can be refreshed in place.
--- @private
--- @param node Gitsigns.DiffNode
--- @return string?
function DiffPanel:index_path(node)
  local entry = file_entry(node)
  local mode = target_mode(entry)
  if
    self.diff == 'split'
    and node.section == 'unstaged'
    and has_blob(entry.before.mode)
    and has_blob(mode)
    and mode ~= FileMode.symlink
  then
    return entry.oldpath or entry.path
  end
end

--- @private
--- @param oid string
--- @param path string
--- @return integer? buf
function DiffPanel:find_index_preview_buf(oid, path)
  local preview = self.preview
  if
    preview
    and preview.index_path == path
    and preview.node
    and file_entry(preview.node).before.oid == oid
    and preview.base_buf
    and api.nvim_buf_is_loaded(preview.base_buf)
  then
    return preview.base_buf
  end
end

--- @param buf integer
--- @return boolean
local function can_update_index(buf)
  local bo = vim.bo[buf]
  return not bo.modifiable and not bo.modified and #fn.win_findbuf(buf) == 1
end

--- @private
--- @async
--- @param preview Gitsigns.DiffPreview
--- @param current Gitsigns.DiffNode
function DiffPanel:refresh_file(preview, current)
  local prev = assert(preview.node)
  local old_entry, entry = file_entry(prev), file_entry(current)
  local path = self:index_path(current)
  local buf = preview.base_buf
  if
    not path
    or preview.index_path ~= path
    or not buf
    or prev.key ~= current.key
    or old_entry.before.mode ~= entry.before.mode
    or target_mode(old_entry) ~= target_mode(entry)
  then
    self:open_file('diff', current, true, true)
    return
  end

  local blob = diffthis.read_index_blob(self.repo, entry.before.oid, path)
  if not blob or self:active_preview() ~= preview then
    return
  end
  if not can_update_index(buf) then
    local replacement = diffthis.create_index_preview(blob)
    if not replacement then
      return
    end
    if self:active_preview() ~= preview then
      replacement:release()
      return
    end

    self:retain(replacement)
    self:show_buffers({
      right_buf = preview.right_buf,
      base_buf = replacement.buf,
      node = current,
      base = self.base,
      index_path = blob.path,
    }, nil, true)
    return
  end

  diffthis.update_index_preview(buf, blob)
  preview.node = current
  if self:active_preview() == preview then
    api.nvim_win_call(self.right_win, vim.cmd.diffupdate)
  end
end

--- Reload the tree, restoring the displayed file, selected node, and closed folds.
--- @private
--- @async
function DiffPanel:refresh()
  self.pending_refresh = nil
  local comparison = git_diff.read(self.repo, self.revision, self.paths, self.cwd, self.show_commit)
  local base, target = comparison.base, comparison.target
  local sections, commit = comparison.sections, comparison.commit
  if not api.nvim_win_is_valid(self.tree.win) then
    return
  end

  local preview = self:active_preview()
  local prev = preview and preview.node

  self.base, self.target = base, target
  local current = self.tree:update(sections, commit, prev)

  if not preview or not prev or self:active_preview() ~= preview then
    return
  end

  if not current then
    local empty = api.nvim_create_buf(false, true)
    vim.bo[empty].bufhidden = 'wipe'
    vim.bo[empty].modifiable = false
    self:show_buffers({ right_buf = empty }, nil, true)
    return
  end

  local prev_section = prev.section
  local entry = file_entry(current)
  if
    (prev_section ~= 'unstaged' and preview.base ~= base)
    or prev_section ~= current.section
    or file_versions_changed(file_entry(prev), entry)
  then
    self:refresh_file(preview, current)
    return
  end

  if target_mode(entry) == FileMode.symlink then
    -- Git can report the same zero OID after the working link target changes.
    local ref = self:file_buffer(entry, 'target')
    if ref then
      ref:release()
    end
  end
  preview.node = current
end

--- Stage or unstage the selected file or directory, then refresh the panel.
--- @private
--- @async
--- @param how 'stage'|'unstage'|'toggle'
--- @param node? Gitsigns.DiffNode
function DiffPanel:stage_files(how, node)
  if not node or self.target or #node.entries == 0 then
    return
  end

  -- Pass only listed descendants so directory actions respect panel filters.
  local files = git.stage_files(self.repo, node.entries, how, node.section)
  if not files then
    return
  end

  -- Refresh attached buffers even when the Git watcher is disabled. Read the new
  -- object ID before invalidating the cached index text used to calculate hunks.
  -- Match Git object paths because native buffer paths can use backslashes.
  for bufnr, bcache in pairs(cache) do
    local git_obj = bcache.git_obj
    if git_obj.repo == self.repo and vim.tbl_contains(files, git_obj.file) then
      git_obj:refresh()
      if bcache:schedule() then
        bcache:invalidate(true)
        require('gitsigns.manager').update(bufnr)
      end
    end
  end
end

--- Check the destination after a file read yields.
--- A refresh updates an existing pane. A file open acts in the panel's tab.
--- @private
--- @param refresh? boolean
--- @return boolean
function DiffPanel:can_open_file(refresh)
  local tree = self.tree
  if not api.nvim_win_is_valid(tree.win) or api.nvim_win_get_buf(tree.win) ~= tree.buf then
    return false
  end

  if refresh then
    return self:active_preview() ~= nil
  end

  return api.nvim_get_current_tabpage() == self.tab
end

--- Open the selected commit message, file diff, or one side in a new tab.
--- @private
--- @async
--- @param how 'diff'|'navigate'|'target'|'base'
--- @param node? Gitsigns.DiffNode
--- @param keep_focus? boolean
--- @param refresh? boolean Update an existing comparison without jumping to a hunk.
function DiffPanel:open_file(how, node, keep_focus, refresh)
  local compare = how == 'diff' or how == 'navigate'
  local tree = self.tree
  if how == 'diff' and tree.commit and api.nvim_win_get_cursor(tree.win)[1] <= 2 then
    local buf, created, loaded = require('gitsigns.actions.show_commit').create_buf(
      self.repo,
      assert(self.target),
      tree.commit
    )

    self:retain(DiffBuffers.hold(buf, created, loaded))
    if self:show_buffers({ right_buf = buf }, nil, keep_focus) then
      tree:mark()
    end
    return
  end

  if not node or node.directory then
    return
  end

  local entry = file_entry(node)
  local section = node.section

  -- Read the requested sides before changing windows; either read may yield to the user.
  local show_diff = compare and self.diff ~= 'none'
  local ref = self:file_buffer(entry, how == 'base' and 'base' or 'target', section)
  local buf, loaded = ref and ref.buf, ref and ref.loaded
  local old_ref, old_buf

  local index_path = compare and self:index_path(node) or nil

  -- After staging the last hunk, resume review at the first change even
  -- when the next unstaged file has a saved cursor.
  local current = tree.current_file
  local resume = how == 'navigate' and current and current.just_staged and section == 'unstaged'
  local jump = not refresh and (not loaded or resume)
  local read_base = compare and (show_diff or jump)
  if buf and read_base then
    local ok, result = pcall(function()
      if not index_path then
        return self:file_buffer(entry, 'base', section)
      end
      old_buf = self:find_index_preview_buf(entry.before.oid, index_path)
      if not old_buf then
        local blob = diffthis.read_index_blob(self.repo, entry.before.oid, index_path)
        if blob and api.nvim_buf_is_valid(buf) and self:can_open_file(refresh) then
          return diffthis.create_index_preview(blob)
        end
      end
    end)
    if not ok then
      assert(ref):release()
      error(result, 0)
    end
    old_ref = result
    old_buf = old_ref and old_ref.buf or old_buf
  end

  -- Discard newly created buffers when a read or its destination is invalid.
  if
    not buf
    or not api.nvim_buf_is_valid(buf)
    or (read_base and (not old_buf or not api.nvim_buf_is_valid(old_buf)))
    or not self:can_open_file(refresh)
  then
    if ref then
      ref:release()
    end
    if old_ref then
      old_ref:release()
    end
    return
  end

  self:retain(assert(ref))
  if not compare then
    vim.cmd.tabnew()
    api.nvim_win_set_buf(0, buf)
    return
  end

  if old_ref then
    self:retain(old_ref)
  end

  local first_hunk
  if jump and self.diff ~= 'split' and old_buf then
    local buf_lines = require('gitsigns.util').buf_lines
    first_hunk = require('gitsigns.diff')(buf_lines(old_buf), buf_lines(buf), false)[1]
    async.schedule()
    if not self:can_open_file(refresh) then
      return
    end
  end

  --- @type Gitsigns.DiffPreview
  local preview = {
    right_buf = buf,
    base_buf = old_buf,
    node = node,
    base = self.base,
    index_path = index_path,
  }

  if not self:show_buffers(preview, jump, keep_focus) then
    return
  end

  if first_hunk then
    local line = math.max(1, math.min(first_hunk.added.start, api.nvim_buf_line_count(buf)))
    api.nvim_win_set_cursor(self.right_win, { line, 0 })
    api.nvim_win_call(self.right_win, function()
      vim.cmd('normal! zv')
    end)
    Unified.reveal(self.right_win)
  end

  if current and current.just_staged and current.key ~= node.key then
    -- Drop the temporary row only after the new comparison has opened.
    preview.node = tree:redraw(node)
  else
    tree:mark(node)
  end
end

--- Serialize panel actions, retaining the repository until each action finishes.
--- @package
--- @async
--- @param how Gitsigns.DiffAction
--- @param keep_focus? boolean
--- @param selected? Gitsigns.DiffNode Destination of a file motion or queued action.
function DiffPanel:run_action(how, keep_focus, selected)
  if how == 'refresh' then
    self.pending_refresh = true
  end
  if not api.nvim_win_is_valid(self.tree.win) then
    return
  end

  local node = selected or self.tree.rows[api.nvim_win_get_cursor(self.tree.win)[1]]
  local compare = how == 'diff' or how == 'navigate'
  if self.active_action then
    -- Background refreshes must not swallow a file selection or staging command.
    if self.active_action ~= 'refresh' or how == 'refresh' or not node then
      return
    end
    local request = { how = how, keep_focus = keep_focus, node = node }
    if compare then
      self.pending_preview = request
    else
      self.pending_action = request
    end
    return
  end

  self.active_action = compare and keep_focus and 'diff_keep_focus' or how
  local focus_win = api.nvim_get_current_win()

  -- Keep the repository alive if the panel is closed while Git is reading a file.
  self.repo:ref()
  local opened, open_err = pcall(function()
    if how == 'refresh' then
      self:refresh()
      return
    end

    if selected then
      -- A temporary row keeps its key but now acts on Staged. Do not let a
      -- toggle queued on the Unstaged row undo the change that just completed.
      node = self.tree.nodes[selected.key]
      if not node or node.section ~= selected.section then
        return
      end
    end

    if how == 'stage' or how == 'unstage' or how == 'toggle' then
      --- @cast how 'stage'|'unstage'|'toggle'
      self:stage_files(how, node)
    else
      self:open_file(how, node, keep_focus)
    end
  end)

  -- Release action state even when a read or index update failed.
  self.repo:unref()
  self.active_action = nil

  if
    keep_focus
    and api.nvim_win_is_valid(focus_win)
    and api.nvim_get_current_tabpage() == self.tab
  then
    api.nvim_set_current_win(focus_win)
  end

  if not opened then
    message.error(open_err)
  end

  -- Run queued actions and refreshes before opening a preview so it uses
  -- the comparison left after any staging commands.
  local pending = self.pending_action
  self.pending_action = nil
  if pending then
    self:run_action(pending.how, pending.keep_focus, pending.node)
  elseif self.pending_refresh then
    self:run_action('refresh')
  elseif self.pending_preview then
    local request = self.pending_preview
    self.pending_preview = nil
    self:run_action(request.how, request.keep_focus, request.node)
  end
end

--- Bind file navigation while a diff window is current, restoring mappings on leave.
--- Shared buffers then use their normal mappings in every other window or panel.
--- @package
--- @param group integer
--- @return fun() cleanup
function DiffPanel:setup_navigation(group)
  local restore = {} --- @type fun()[]
  local mapped_win --- @type integer?
  local mappings = {
    [']f'] = { direction = 1, desc = 'Next file' },
    ['[f'] = { direction = -1, desc = 'Previous file' },
    [']c'] = { direction = 1, desc = 'Next change', unified = true },
    ['[c'] = { direction = -1, desc = 'Previous change', unified = true },
  }

  --- Restore mappings, keeping the window while its buffer changes.
  --- @param keep_window? boolean
  local function unmap(keep_window)
    for _, undo in ipairs(restore) do
      undo()
    end

    restore = {}
    if not keep_window then
      mapped_win = nil
    end
  end

  api.nvim_create_autocmd({ 'BufLeave', 'WinLeave' }, {
    group = group,
    callback = function(args)
      local win = api.nvim_get_current_win()
      -- Buffer operations in another window must not remove the current mappings.
      if win == mapped_win then
        unmap(args.event == 'BufLeave' and self.active_action == 'diff_keep_focus')
      end
    end,
  })

  -- BufEnter can run in a non-current window when its buffer is replaced.
  api.nvim_create_autocmd({ 'BufEnter', 'WinEnter' }, {
    group = group,
    callback = function(args)
      local win = api.nvim_get_current_win()
      if
        #restore > 0
        or (args.event == 'BufEnter' and self.active_action == 'diff_keep_focus' and win ~= mapped_win)
        or (self.diff == 'split' and (not self.left_win or not api.nvim_win_is_valid(self.left_win)))
        or (win ~= self.left_win and win ~= self.right_win)
      then
        return
      end

      mapped_win = win
      for key, mapping in pairs(mappings) do
        if not mapping.unified or (self.diff == 'unified' and self.file) then
          local callback = function()
            if mapping.unified then
              require('gitsigns').nav_hunk(mapping.direction == 1 and 'next' or 'prev')
            else
              self.tree:navigate(mapping.direction * vim.v.count1)
            end
          end

          restore[#restore + 1] =
            require('gitsigns.util').temporary_normal_mapping(key, callback, mapping.desc)
        end
      end
    end,
  })

  return unmap
end

--- @param panel Gitsigns.DiffPanel
--- @param group integer
--- @param unmap fun()
local function close_panel(panel, group, unmap)
  api.nvim_del_augroup_by_id(group)
  if panel.on_close then
    panel.on_close()
  end
  unmap()
  Unified.close(panel.right_win)
  panel.repo:unref()
  vim.schedule(function()
    panel:release()
  end)
end

--- @param panel Gitsigns.DiffPanel
local function toggle_unified(panel)
  local tree = panel.tree
  local file = tree.current_file
  if panel.active_action or not file then
    return
  end
  panel.diff = panel.diff == 'unified' and 'split' or 'unified'
  tree.changes = true
  api.nvim_win_set_cursor(tree.win, { file.lnum, 0 })
  async.run(panel.run_action, panel, 'diff', true):raise_on_error()
end

--- Create a per-file controller. It owns repo, watchers, previews, and buffers.
--- The file tree owns only its UI resources.
--- @param context Gitsigns.DiffPanelContext
--- @param comparison Gitsigns.DiffComparison
--- @return Gitsigns.DiffPanel, integer
local function create_panel(context, comparison)
  local tab = api.nvim_get_current_tabpage()
  local right_win = api.nvim_get_current_win()
  vim.bo.bufhidden = 'wipe'
  local self = setmetatable({
    repo = context.repo,
    revision = context.revision,
    paths = context.paths,
    cwd = context.cwd,
    show_commit = context.show_commit,
    diff = context.diff,
    base = comparison.base,
    target = comparison.target,
    on_close = context.on_close,
    tab = tab,
    right_win = right_win,
    scratch = {},
    retained = {},
  }, DiffPanel) --[[@as Gitsigns.DiffPanel]]
  self.tree = FileTree.open({
    name = ('gitsigns-diff://%s//%d'):format(context.repo.gitdir, tab),
    revision = context.revision,
    sections = comparison.sections,
    commit = comparison.commit,
    changes = context.diff ~= 'none',
    open_desc = 'Open file, show commit message, or toggle directory fold',
    can_navigate = function()
      return not self.active_action or self.active_action == 'refresh'
    end,
    on_select = function(node, keep_focus, navigate)
      local how = navigate and 'navigate' or 'diff'
      async.run(self.run_action, self, how, keep_focus, node):raise_on_error()
    end,
  })
  local tree = self.tree
  local group = api.nvim_create_augroup('gitsigns_diff_' .. tree.buf, {})
  local unmap = self:setup_navigation(group)
  api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = tree.buf,
    once = true,
    callback = function()
      close_panel(self, group, unmap)
    end,
  })
  tree:map('o', 'View target file (tab)', function()
    async.run(self.run_action, self, 'target'):raise_on_error()
  end)
  tree:map('O', 'View base file (tab)', function()
    async.run(self.run_action, self, 'base'):raise_on_error()
  end)
  tree:map('gu', 'Toggle unified diff', function()
    toggle_unified(self)
  end)
  if not self.target then
    local descriptions = {
      stage = 'Stage file or directory',
      unstage = 'Unstage file or directory',
      toggle = 'Toggle file or directory staging',
    }
    for key, action in pairs({ s = 'stage', u = 'unstage', ['<Space>'] = 'toggle' }) do
      tree:map(key, descriptions[action], function()
        async.run(self.run_action, self, action, true):raise_on_error()
      end)
    end
  end
  return self, group
end

--- Find the current buffer's repository, falling back to its directory or cwd.
--- The caller owns the returned reference and must release it with unref().
--- @async
--- @return Gitsigns.Repo? repo
--- @return string? err
local function get_repo()
  local bcache = cache[api.nvim_get_current_buf()]
  if bcache then
    return bcache.git_obj.repo:ref()
  end

  local name = api.nvim_buf_get_name(0)
  local dir = vim.bo.buftype == '' and name ~= '' and vim.fs.dirname(name) or nil
  return Repo.get(dir)
end

--- Open a repository diff panel.
--- @async
--- @param revision? string Commit or revision range; nil shows staged and unstaged changes.
--- @param paths? string[] Git pathspecs, relative to the current directory in the repository.
--- @param show_commit? boolean Compare a commit with its first parent.
--- @param opts? Gitsigns.DiffPanelOpts
return function(revision, paths, show_commit, opts)
  local diff = opts and (opts.diff or (opts.unified and 'unified')) or 'split'
  if diff ~= 'none' and diff ~= 'split' and diff ~= 'unified' then
    message.error('Invalid diff mode: %s (expected none, split, or unified)', tostring(diff))
    return
  end

  local source_win = api.nvim_get_current_win()
  local cwd = fn.getcwd()
  local repo, err = get_repo()
  if not repo then
    message.error(err or 'Not in a Git repository')
    return
  end

  local ready_panel --- @type Gitsigns.DiffPanel?
  local refresh_on_open = false
  local function refresh()
    if ready_panel then
      async.run(ready_panel.run_action, ready_panel, 'refresh'):raise_on_error()
    else
      refresh_on_open = true
    end
  end

  -- Queue updates that arrive while the initial comparison is being read.
  local deregister_watcher = repo:has_watcher() and repo:on_update(refresh) or nil
  local function stop_watching()
    if deregister_watcher then
      deregister_watcher()
      deregister_watcher = nil
    end
  end

  -- Read the comparison before creating any review windows.
  local ok, comparison = pcall(git_diff.read, repo, revision, paths, cwd, show_commit)

  if not ok or api.nvim_get_current_win() ~= source_win then
    stop_watching()
    repo:unref()
    if not ok then
      message.error('%s', tostring(comparison or 'Unable to read revision'))
    end
    return
  end

  --- @cast comparison Gitsigns.DiffComparison
  local target = comparison.target

  if target then
    stop_watching()
  end

  -- Reuse only a pristine startup window; existing work keeps its own tab.
  if
    #api.nvim_list_tabpages() > 1
    or fn.winlayout()[1] ~= 'leaf' -- Floating UI does not count as an existing split.
    or api.nvim_buf_get_name(0) ~= ''
    or vim.bo.buftype ~= ''
    or vim.bo.modified
    or api.nvim_buf_line_count(0) > 1
    or fn.getline(1) ~= ''
  then
    vim.cmd.tabnew()
  end

  local self, group = create_panel({
    repo = repo,
    revision = revision,
    paths = paths,
    cwd = cwd,
    show_commit = show_commit,
    diff = diff,

    on_close = stop_watching,
  }, comparison)

  if not self.target then
    local prefix = self.repo.toplevel:gsub('/$', '') .. '/'

    api.nvim_create_autocmd('BufWritePost', {
      group = group,
      callback = function(args)
        local file = vim.fs.normalize(api.nvim_buf_get_name(args.buf))
        if vim.bo[args.buf].buftype == '' and vim.startswith(file, prefix) then
          refresh()
        end
      end,
    })

    api.nvim_create_autocmd('User', {
      group = group,
      pattern = 'GitSignsChanged',
      callback = function(args)
        local file = args.data and args.data.file
        if file and vim.startswith(file, prefix) then
          refresh()
        end
      end,
    })
  end
  if not self.target then
    ready_panel = self
    if refresh_on_open then
      self:run_action('refresh')
    end
  end

  if not self.tree.current_file and #self.tree.files > 0 then
    self:run_action('diff', true)
  end
end
