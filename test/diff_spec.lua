local helpers = require('test.gs_helpers')
local api = helpers.api
local eq = helpers.eq
local exec_lua = helpers.exec_lua
local git = helpers.git

helpers.env()

--- @param revision? string
--- @param paths? string[]
--- @param opts? Gitsigns.DiffPanelOpts
local function open_diff(revision, paths, opts)
  exec_lua(function(args)
    local done = false
    local function on_open(err)
      assert(not err, err)
      done = true
    end

    local gs = require('gitsigns')
    if args.opts then
      gs.diff(args.revision, args.paths, args.opts, on_open)
    else
      gs.diff(args.revision, args.paths, on_open)
    end

    assert(vim.wait(5000, function()
      return done
    end))
  end, { revision = revision, paths = paths, opts = opts })
  eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
end

--- @param revision? string
local function open_commit(revision)
  open_diff(revision, nil, { commit = true })
end

--- @param args string
local function open_diff_command(args)
  api.nvim_command('Gitsigns diff ' .. args)
  helpers.expectf(function()
    eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
    -- The panel exists before its initial asynchronous file open finishes.
    local selection = api.nvim_get_namespaces().gitsigns_diff_selection
    eq(1, #api.nvim_buf_get_extmarks(0, selection, 0, -1, {}))
    if args:find('^%-%-unified') or args:find('^%-%-diff=unified') then
      eq(
        true,
        exec_lua(function()
          for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            local view = require('gitsigns.unified').get_view(win)
            if view and view.hunks then
              return true
            end
          end
          return false
        end)
      )
    end
  end)
end

--- @param ... string
--- @return string[]
local function git_output(...)
  return helpers.fn.systemlist(vim.list_extend({ 'git', '-C', helpers.scratch }, { ... }))
end

--- Pause one blob read until the test resumes it.
--- @param object string
local function pause_blob_read(object)
  exec_lua(function(oid)
    local Repo = require('gitsigns.git.repo')
    local read = Repo.get_file_text
    Repo.get_file_text = function(self, blob, path, encoding)
      if blob == oid then
        Repo.get_file_text = read
        require('gitsigns.async').await(1, function(resume)
          _G.resume_read = resume
        end)
      end
      return read(self, blob, path, encoding)
    end
  end, git_output('rev-parse', object)[1])
end

--- @return table
local function diff_state()
  return exec_lua(function()
    local wins = vim.api.nvim_tabpage_list_wins(0)
    table.sort(wins, function(a, b)
      return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
    end)
    local result = {}
    for _, win in ipairs(wins) do
      if vim.wo[win].diff then
        local buf = vim.api.nvim_win_get_buf(win)
        result[#result + 1] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        if vim.bo[buf].buftype ~= '' then
          assert(not vim.bo[buf].modifiable)
        end
      end
    end
    return result
  end)
end

--- Wait for the diff windows to show the expected buffer contents.
--- @param ... string[]
local function expect_diff(...)
  local expected = { ... }
  helpers.expectf(function()
    eq(expected, diff_state(), api.nvim_exec2('messages', { output = true }).output)
  end)
end

--- @param panel integer
--- @return string[]
local function panel_rows(panel)
  return api.nvim_buf_get_lines(panel, 1, -3, false)
end

--- Read displayed file diffstats in panel order.
--- @param panel? integer
--- @return string[]
local function diffstat(panel)
  return exec_lua(function(buf)
    local stats = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      local opts = mark[4]
      if opts.virt_text_pos == 'right_align' then
        local text = ''
        for _, chunk in ipairs(opts.virt_text) do
          text = text .. chunk[1]
        end
        stats[#stats + 1] = text
      end
    end
    return stats
  end, panel or 0)
end

--- @param pattern string Lua pattern matching the panel line.
--- @param key? string
--- @param section? 'Staged'|'Unstaged'
local function select_line(pattern, key, section)
  exec_lua(function(args)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == 'gitsigns-diff' then
        vim.api.nvim_set_current_win(win)
        local heading
        for i, value in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
          if value == 'Staged' or value == 'Unstaged' then
            heading = value
          end
          if (not args.section or heading == args.section) and value:match(args.pattern) then
            vim.api.nvim_win_set_cursor(win, { i, 0 })
            return
          end
        end
      end
    end
    error('No entry matching: ' .. args.pattern)
  end, { pattern = pattern, section = section })
  helpers.feed(key or '<CR>')
end

--- Select a filename at the end of its row, ignoring status and rename origins.
--- @param name string
--- @param key? string
--- @param section? 'Staged'|'Unstaged'
local function select_file(name, key, section)
  select_line('^%s+.- ' .. vim.pesc(name) .. '$', key, section)
end

--- Read the deleted lines displayed in the current unified file window.
--- @return string[]
local function unified_removed()
  return exec_lua(function()
    local view = assert(require('gitsigns.unified').get_view(), 'No unified view')
    assert(view.hunks, 'Unified diff is still updating')
    local ns = vim.api.nvim_get_namespaces()['gitsigns_unified_' .. vim.api.nvim_get_current_win()]
    assert(ns, 'No unified view')
    local lines = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
      for _, line in ipairs(mark[4].virt_lines or {}) do
        lines[#lines + 1] = vim.trim(table.concat(vim.tbl_map(function(chunk)
          return chunk[1]
        end, line)))
      end
    end
    return lines
  end)
end

--- Pause one read after Git returns, before the panel uses the result.
--- @param read_number integer
local function pause_diff_read(read_number)
  exec_lua(function(pause_at)
    local git_diff = require('gitsigns.git.diff')
    local read, calls = git_diff.read, 0
    git_diff.read = function(repo, ...)
      local comparison = read(repo, ...)
      calls = calls + 1
      if calls == pause_at then
        require('gitsigns.async').await(1, function(resume)
          _G.paused_diff_read = { repo = repo, resume = resume }
        end)
      end
      return comparison
    end
  end, read_number)
end

local function wait_for_diff_read()
  helpers.expectf(function()
    eq(true, exec_lua('return _G.paused_diff_read ~= nil'))
  end)
end

local function resume_diff_read()
  exec_lua(function()
    local paused = _G.paused_diff_read
    _G.paused_diff_read = nil
    paused.resume()
  end)
end

describe('diff panel', function()
  local watcher_config = vim.tbl_deep_extend('force', {}, helpers.test_config, {
    watch_gitdir = { enable = true },
  })

  before_each(function()
    helpers.clear()
    helpers.chdir_tmp()
    helpers.setup_gitsigns(helpers.test_config)
    helpers.setup_test_repo({ test_file_text = { 'original' } })
    api.nvim_set_current_dir(helpers.scratch)
  end)

  it('toggles a unified view while preserving edits, file navigation, and mappings', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_buf()
    exec_lua(function()
      vim.keymap.set('n', ']c', function()
        _G.original_change_navigation = true
      end, { buffer = true, desc = 'User change navigation' })
    end)
    exec_lua("_G.original_diff_maps = vim.api.nvim_buf_get_keymap(0, 'n')")
    open_diff()
    select_file('dummy.txt')
    helpers.expectf(function()
      eq(source, api.nvim_get_current_buf())
    end)
    helpers.feed(']c')
    eq(true, exec_lua('return _G.original_change_navigation'))
    local file_win = api.nvim_get_current_win()
    select_file('dummy.txt', 'gu')
    helpers.expectf(function()
      eq(2, #api.nvim_tabpage_list_wins(0))
      -- The split closes before the asynchronous unified update finishes.
      eq(
        true,
        exec_lua(function(win)
          local view = require('gitsigns.unified').get_view(win)
          return view and view.hunks ~= nil
        end, file_win)
      )
    end)
    select_file('dummy.txt')
    helpers.expectf(function()
      eq(2, #api.nvim_tabpage_list_wins(0))
      eq({ 'original' }, unified_removed())
    end)
    eq(source, api.nvim_get_current_buf())
    api.nvim_buf_set_lines(source, 0, -1, false, { 'unsaved' })
    helpers.feed(']f')
    helpers.expectf(function()
      eq({ 'untracked' }, api.nvim_buf_get_lines(0, 0, -1, false))
      eq({}, unified_removed())
      eq('Previous file', exec_lua("return vim.fn.maparg('[f', 'n', false, true).desc"))
    end)
    helpers.feed('[f')
    helpers.expectf(function()
      eq(source, api.nvim_get_current_buf(), api.nvim_exec2('messages', { output = true }).output)
      eq({ 'original' }, unified_removed())
    end)
    select_file('dummy.txt', 'gu')
    expect_diff({ 'original' }, { 'unsaved' })
    api.nvim_set_current_win(file_win)
    eq('User change navigation', exec_lua("return vim.fn.maparg(']c', 'n', false, true).desc"))
    select_file('dummy.txt', 'q')
    eq({ 'unsaved' }, api.nvim_buf_get_lines(source, 0, -1, false))
    eq(
      true,
      exec_lua("return vim.deep_equal(_G.original_diff_maps, vim.api.nvim_buf_get_keymap(0, 'n'))")
    )
  end)

  it(
    'uses the selected revision for unified hunk navigation without changing the Git base',
    function()
      helpers.write_to_file(helpers.test_file, { 'one', 'middle', 'three' })
      git('commit', '-am', 'Three lines')
      helpers.write_to_file(helpers.test_file, { 'first', 'middle', 'last' })
      git('commit', '-am', 'Change ends')
      open_diff_command('--unified HEAD~1')
      select_file('dummy.txt')
      helpers.expectf(function()
        eq({ 'one', 'three' }, unified_removed())
      end)
      helpers.feed(']c')
      helpers.expectf(function()
        eq(3, api.nvim_win_get_cursor(0)[1])
      end)
      helpers.feed('[c')
      helpers.expectf(function()
        eq(1, api.nvim_win_get_cursor(0)[1])
      end)
      helpers.wait_for_attach()
      helpers.expectf(function()
        eq({}, exec_lua('return require("gitsigns").get_hunks()'))
      end)
      api.nvim_command('Gitsigns preview_hunk')
      helpers.expectf(function()
        eq(
          true,
          exec_lua(function()
            local win = require('gitsigns.popup').is_open('hunk')
            if not win then
              return false
            end
            local text = table.concat(
              vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false),
              '\n'
            )
            return text:find('-one', 1, true) ~= nil and text:find('+first', 1, true) ~= nil
          end)
        )
      end)
    end
  )

  it('accepts diff layout options after the revision', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    git('commit', '-am', 'Change the file')
    helpers.write_to_file(helpers.test_file, { 'working tree' })

    for _, option in ipairs({
      '--unified',
      '--diff=unified -- dummy.txt',
      '--diff=none -- dummy.txt',
      '--diff=split -- dummy.txt',
    }) do
      open_diff_command('HEAD~ ' .. option)
      eq({ '  M dummy.txt' }, api.nvim_buf_get_lines(0, 1, -3, false), option)
      select_file('dummy.txt')
      helpers.expectf(function()
        eq({ 'working tree' }, api.nvim_buf_get_lines(0, 0, -1, false), option)
        if option:find('unified', 1, true) then
          eq(2, #api.nvim_tabpage_list_wins(0))
          eq({ 'original' }, unified_removed())
        elseif option:find('none', 1, true) then
          eq(2, #api.nvim_tabpage_list_wins(0))
          eq({}, diff_state())
        else
          eq({ { 'original' }, { 'working tree' } }, diff_state())
        end
      end)
      select_file('dummy.txt', 'q')
    end
  end)

  it('shows deleted and renamed historical files in unified mode', function()
    helpers.write_to_file(helpers.scratch .. '/old.txt', { 'unchanged', 'old' })
    git('add', '.')
    git('commit', '-m', 'Add old file')
    git('mv', 'old.txt', 'new.txt')
    helpers.write_to_file(helpers.scratch .. '/new.txt', { 'unchanged', 'new' })
    git('rm', 'dummy.txt')
    git('commit', '-am', 'Rename and delete')
    open_diff_command('--diff=unified HEAD~1..HEAD')
    select_file('dummy.txt')
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
    end)
    select_file('new.txt')
    helpers.expectf(function()
      eq({ 'old' }, unified_removed())
      eq({ 'unchanged', 'new' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)
    eq(false, exec_lua('return vim.bo.modifiable'))
  end)

  it('updates a unified diffthis after editing, staging, and closing the view', function()
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
    api.nvim_command('Gitsigns diffthis unified=true')
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
    end)
    eq(1, #api.nvim_tabpage_list_wins(0))
    api.nvim_buf_set_lines(0, 0, -1, false, { 'original' })
    helpers.expectf(function()
      eq({}, unified_removed())
    end)
    api.nvim_buf_set_lines(0, 0, -1, false, { 'staged' })
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
      eq('staged', exec_lua('return require("gitsigns").get_hunks()[1].added.lines[1]'))
    end)
    api.nvim_command('Gitsigns stage_buffer')
    helpers.expectf(function()
      eq({}, unified_removed())
    end)

    api.nvim_command('vsplit')
    exec_lua(function()
      local done = false
      require('gitsigns').show(':%', nil, function(err)
        assert(not err, err)
        done = true
      end)
      assert(vim.wait(5000, function()
        return done
      end))
    end)
    api.nvim_command('close')
    api.nvim_buf_set_lines(0, 0, -1, false, { 'edited after staging' })
    helpers.expectf(function()
      eq({ 'staged' }, unified_removed())
    end)
    api.nvim_command('Gitsigns diffthis unified=true')
    helpers.expectf(function()
      eq(true, exec_lua('return require("gitsigns.unified").get_view() == nil'))
    end)
    eq({ 'edited after staging' }, api.nvim_buf_get_lines(0, 0, -1, false))
    eq(true, exec_lua('return vim.bo.modified'))
  end)

  it('renders unified deleted lines at the top and bottom of a file', function()
    local screen = require('nvim-test.screen').new(40, 10)
    screen:attach()
    helpers.write_to_file(helpers.test_file, { 'top deleted', 'kept', 'bottom deleted' })
    git('commit', '-am', 'Lines around the content')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    api.nvim_buf_set_lines(0, 0, -1, false, { 'kept' })
    api.nvim_command('Gitsigns diffthis unified=true')
    screen:expect({ any = 'top deleted' })
    screen:expect({ any = 'bottom deleted', unchanged = true })
    api.nvim_command('vsplit')
    screen:expect(function()
      local _, count = table.concat(screen:render(false, {}), '\n'):gsub('top deleted', '')
      eq(1, count)
    end)
    screen:detach()
  end)

  it('keeps unified deleted text aligned when signs arrive after the view', function()
    local screen = require('nvim-test.screen').new(40, 10)
    screen:attach()
    helpers.write_to_file(helpers.test_file, { 'alpha', 'local foo = 1', 'omega' })
    git('commit', '-am', 'Content to compare')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    exec_lua('require("gitsigns").toggle_signs(false)')
    api.nvim_command('set number relativenumber signcolumn=auto:3 nowrap')
    api.nvim_buf_set_lines(0, 1, 2, false, { 'local bar = 1' })
    api.nvim_command('Gitsigns diffthis unified=true')

    --- @param col integer
    local function expect_aligned(col)
      screen:expect(function()
        local rows = screen:render(false, {})
        eq(col, rows[2]:find('local foo', 1, true), vim.inspect(rows))
        eq(col, rows[3]:find('local bar', 1, true), vim.inspect(rows))
      end)
    end

    expect_aligned(5)
    exec_lua('require("gitsigns").toggle_signs(true)')
    expect_aligned(7)
    exec_lua('require("gitsigns").toggle_signs(false)')
    expect_aligned(5)
    api.nvim_command('set signcolumn=yes:3')
    expect_aligned(11)
    api.nvim_command('set signcolumn=no')
    expect_aligned(5)
    screen:detach()
  end)

  for _, statuscolumn in ipairs({ '', '%s%=%{v:relnum ? v:relnum : v:lnum} ' }) do
    local suffix = statuscolumn == '' and '' or ' with a custom statuscolumn'
    it('shows base revision line numbers on unified deletions' .. suffix, function()
      local screen = require('nvim-test.screen').new(40, 12)
      screen:attach()
      helpers.write_to_file(helpers.test_file, {
        'alpha',
        'old two',
        'old three',
        'beta',
        'old five',
        'omega',
      })
      git('commit', '-am', 'Content to compare')
      helpers.edit(helpers.test_file)
      helpers.wait_for_attach()
      api.nvim_command('set number relativenumber signcolumn=yes nowrap')
      exec_lua(function(value)
        vim.wo.statuscolumn = value
      end, statuscolumn)
      api.nvim_buf_set_lines(0, 0, -1, false, { 'alpha', 'beta', 'new five', 'omega' })
      api.nvim_win_set_cursor(0, { 4, 0 })
      api.nvim_command('Gitsigns diffthis unified=true')

      --- @param relative string
      local function expect_numbers(relative)
        screen:expect(function()
          local rows = screen:render(false, {})
          eq('2', rows[2]:match('(%d+)%s+old two'), vim.inspect(rows))
          eq('3', rows[3]:match('(%d+)%s+old three'), vim.inspect(rows))
          eq(relative, rows[4]:match('(%d+)%s+beta'), vim.inspect(rows))
          eq('5', rows[5]:match('(%d+)%s+old five'), vim.inspect(rows))
        end)
      end

      expect_numbers('2')
      api.nvim_win_set_cursor(0, { 1, 0 })
      expect_numbers('1')
      screen:detach()
    end)
  end

  it('preserves the cursor and gutter alignment after large unified deletions', function()
    local screen = require('nvim-test.screen').new(40, 10)
    screen:attach()
    local lines = {}
    for i = 1, 1000 do
      lines[i] = 'line ' .. i
    end
    helpers.write_to_file(helpers.test_file, lines)
    git('commit', '-am', 'Long base')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    api.nvim_command('set number numberwidth=4 signcolumn=no nowrap')
    api.nvim_buf_set_lines(0, 0, -1, false, { 'line 999', 'replacement' })
    api.nvim_win_set_cursor(0, { 2, 0 })
    api.nvim_command('Gitsigns diffthis unified=true')
    screen:expect(function()
      local rows = screen:render(false, {})
      eq(6, rows[2]:find('line 1000', 1, true), vim.inspect(rows))
      eq(6, rows[3]:find('^replacement', 1, true), vim.inspect(rows))
    end)
    eq({ 2, 0 }, api.nvim_win_get_cursor(0))
    api.nvim_command('Gitsigns diffthis unified=true')
    helpers.expectf(function()
      eq(4, exec_lua('return vim.wo.numberwidth'))
    end)
    screen:detach()
  end)

  it('keeps unified comparisons alive when another panel sharing the base closes', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    git('commit', '-am', 'Change the file')
    open_diff('HEAD~1..HEAD', nil, { unified = true })
    select_file('dummy.txt')
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
    end)
    local first_tab = api.nvim_get_current_tabpage()
    local first_win = api.nvim_get_current_win()
    open_diff('HEAD~1..HEAD', nil, { unified = true })
    select_file('dummy.txt', 'q')
    eq(first_tab, api.nvim_get_current_tabpage())
    api.nvim_set_current_win(first_win)
    eq({ 'original' }, unified_removed())
    select_file('dummy.txt', 'gu')
    expect_diff({ 'original' }, { 'changed' })
  end)

  it('keeps a unified preview when the panel reading its index snapshot closes', function()
    helpers.write_to_file(helpers.test_file, { 'working' })
    local oid = assert(git_output('rev-parse', ':dummy.txt')[1])

    exec_lua(function(snapshot_oid)
      local Repo = require('gitsigns.git.repo')
      local read = Repo.get_file_text
      Repo.get_file_text = function(self, object, relpath, ...)
        -- Pause the panel's blob read. Sign updates also read the blob with an encoding.
        if object == snapshot_oid and select('#', ...) == 0 then
          Repo.get_file_text = read
          require('gitsigns.async').await(1, function(resume)
            _G.resume_snapshot = resume
          end)
        end
        return read(self, object, relpath, ...)
      end
    end, oid)

    api.nvim_command('Gitsigns diff --unified')
    helpers.expectf(function()
      eq(true, exec_lua('return _G.resume_snapshot ~= nil'))
    end)
    local first_tab = api.nvim_get_current_tabpage()

    -- The second panel can finish while the first read is still paused.
    open_diff_command('--unified')
    eq(2, #api.nvim_list_tabpages())
    eq({ 'Unstaged', ' M dummy.txt' }, panel_rows(0))
    api.nvim_command('wincmd l')
    eq({ 'original' }, unified_removed())
    api.nvim_command(api.nvim_tabpage_get_number(first_tab) .. 'tabclose')
    exec_lua('_G.resume_snapshot()')

    local snapshot = exec_lua('return require("gitsigns.unified").get_view().base')
    select_file('dummy.txt', 'q')
    helpers.expectf(function()
      eq(false, api.nvim_buf_is_valid(snapshot))
    end)
  end)

  it('keeps a standalone unified comparison alive after closing its panel', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source_win = api.nvim_get_current_win()
    open_diff(nil, nil, { diff = 'unified' })
    local panel_win = api.nvim_get_current_win()
    api.nvim_set_current_win(source_win)
    api.nvim_command('Gitsigns diffthis ' .. git_output('rev-parse', 'HEAD')[1] .. ' unified=true')
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
    end)
    local base = exec_lua('return require("gitsigns.unified").get_view().base')
    api.nvim_set_current_win(panel_win)
    helpers.feed('q')
    eq(source_win, api.nvim_get_current_win())

    -- Panel cleanup must retain the base even while no window displays it.
    api.nvim_command('vsplit')
    api.nvim_win_set_buf(0, base)
    api.nvim_command('close')
    api.nvim_buf_set_lines(0, 0, -1, false, { 'edited after closing the panel' })
    helpers.expectf(function()
      eq({ 'original' }, unified_removed())
      eq(
        { 'edited after closing the panel' },
        exec_lua('return require("gitsigns.unified").get_view().hunks[1].added.lines')
      )
    end)
  end)

  it('compares explicit revisions with the editable working tree', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    git('commit', '-am', 'Change the file')

    helpers.write_to_file(helpers.test_file, { 'working tree' })

    for _, case in ipairs({ { 'HEAD', 'committed' }, { 'HEAD~1', 'original' } }) do
      open_diff_command('--diff=split ' .. case[1] .. ' -- dummy.txt')
      expect_diff({ case[2] }, { 'working tree' })

      select_file('dummy.txt')
      helpers.eq_path(helpers.test_file, api.nvim_buf_get_name(0))
      eq(true, exec_lua('return vim.bo.modifiable'))

      select_file('dummy.txt', 'q')
    end
  end)

  it('shows working buffers with signs and file navigation without diff mode', function()
    helpers.write_to_file(helpers.test_file, { 'top', 'original', 'bottom' })
    git('commit', '-am', 'Add lines')
    helpers.write_to_file(helpers.test_file, { 'top', 'working', 'bottom' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_buf()
    local unsaved = { 'top', 'unsaved', 'bottom' }
    api.nvim_buf_set_lines(source, 0, -1, false, unsaved)

    open_diff_command('--diff=none -- dummy.txt z.txt')
    eq(2, #api.nvim_tabpage_list_wins(0))
    eq({}, diff_state())
    select_file('dummy.txt')
    eq(source, api.nvim_get_current_buf())
    eq(unsaved, api.nvim_buf_get_lines(0, 0, -1, false))
    helpers.check({ signs = { changed = 1 } })
    api.nvim_win_set_cursor(0, { 3, 0 })

    helpers.feed(']f')
    helpers.expectf(function()
      helpers.eq_path(helpers.scratch .. '/z.txt', api.nvim_buf_get_name(0))
    end)
    helpers.check({ signs = { untracked = 1 } })
    helpers.feed('[f')
    helpers.expectf(function()
      eq(source, api.nvim_get_current_buf())
      eq({ 3, 0 }, api.nvim_win_get_cursor(0))
    end)

    select_file('dummy.txt', 'q')
    eq(source, api.nvim_get_current_buf())
    eq(unsaved, api.nvim_buf_get_lines(0, 0, -1, false))
  end)

  it('shows a historical buffer with existing staged signs without diff mode', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    git('commit', '-am', 'Change the file')

    open_diff('HEAD~1..HEAD', { 'dummy.txt' }, { diff = 'none' })
    eq(2, #api.nvim_tabpage_list_wins(0))
    eq({}, diff_state())
    select_file('dummy.txt')
    eq({ 'changed' }, api.nvim_buf_get_lines(0, 0, -1, false))
    eq(false, exec_lua('return vim.bo.modifiable'))
    helpers.wait_for_attach()
    helpers.expectf(function()
      local signs = {}
      for _, mark in ipairs(api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
        signs[#signs + 1] = mark[4].sign_hl_group
      end
      eq({ 'GitSignsStagedChange' }, signs)
    end)
  end)

  for _, mode in ipairs({ 'worktree', 'staged', 'commit' }) do
    it('opens the first hunk with Shift-Enter without diff mode: ' .. mode, function()
      api.nvim_command('set nostartofline')
      helpers.write_to_file(helpers.test_file, { 'one', 'two', 'three' })
      git('commit', '-am', 'Add lines')
      helpers.write_to_file(helpers.test_file, { 'one', 'changed', 'three' })
      helpers.write_to_file(helpers.scratch .. '/a.txt', { 'opened first' })
      if mode ~= 'worktree' then
        git('add', '.')
      end
      if mode == 'commit' then
        git('commit', '-m', 'Change files')
      end

      open_diff(mode == 'commit' and 'HEAD~1..HEAD' or nil, nil, { diff = 'none' })
      local panel = api.nvim_get_current_win()
      local right = helpers.fn.win_getid(helpers.fn.winnr('l'))
      select_file('dummy.txt', '$')
      local cursor = api.nvim_win_get_cursor(panel)
      helpers.feed('<S-CR>')
      helpers.expectf(function()
        eq(
          { 'one', 'changed', 'three' },
          api.nvim_buf_get_lines(api.nvim_win_get_buf(right), 0, -1, false)
        )
        eq({ 2, 0 }, api.nvim_win_get_cursor(right))
        eq(panel, api.nvim_get_current_win())
        eq(cursor, api.nvim_win_get_cursor(panel))
      end)
    end)
  end

  for _, mode in ipairs({ 'worktree', 'commit' }) do
    it('preserves cursors until unloaded: ' .. mode, function()
      api.nvim_command('set nostartofline')
      local lines = { 'one', 'two', 'three', 'four' }
      for _, name in ipairs({ 'a.txt', 'b.txt' }) do
        helpers.write_to_file(helpers.scratch .. '/' .. name, lines)
      end
      git('add', '.')
      git('commit', '-m', 'Add files')

      helpers.write_to_file(helpers.scratch .. '/a.txt', { 'one', 'changed', 'three', 'four' })
      helpers.write_to_file(helpers.scratch .. '/b.txt', { 'changed', 'two', 'three', 'changed' })
      if mode == 'commit' then
        git('commit', '-am', 'Change files')
        open_commit()
      else
        open_diff()
      end

      -- A first visit starts at the hunk, including changes at line one.
      select_file('a.txt')
      local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      eq({ 2, 0 }, api.nvim_win_get_cursor(win))

      api.nvim_win_set_cursor(win, { 4, 1 })
      select_file('b.txt')
      expect_diff(lines, { 'changed', 'two', 'three', 'changed' })
      eq({ 1, 0 }, api.nvim_win_get_cursor(win)) -- Do not skip a first-line hunk.
      eq(true, api.nvim_buf_is_loaded(buf))

      -- Returning to a loaded buffer preserves the position chosen above.
      select_file('a.txt')
      helpers.expectf(function()
        eq({ 4, 1 }, api.nvim_win_get_cursor(win))
      end)

      -- Explicit unloading makes the next visit start at the hunk again.
      select_file('b.txt')
      expect_diff(lines, { 'changed', 'two', 'three', 'changed' })
      api.nvim_buf_delete(buf, { unload = true })
      select_file('a.txt')
      helpers.expectf(function()
        eq({ 2, 0 }, api.nvim_win_get_cursor(win))
      end)
    end)
  end

  it('does not jump to a hunk for a file loaded before opening the panel', function()
    helpers.write_to_file(helpers.test_file, { 'first', 'middle', 'last' })
    git('commit', '-am', 'Add lines')
    helpers.write_to_file(helpers.test_file, { 'first', 'changed', 'last' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    api.nvim_win_set_cursor(0, { 3, 0 })

    open_diff('HEAD')
    select_file('dummy.txt')

    -- The new window starts at line 1; do not jump it to the hunk on line 2.
    eq({ 1, 0 }, api.nvim_win_get_cursor(0))
  end)

  it('filters tracked and untracked paths relative to the current directory', function()
    helpers.write_to_file(helpers.scratch .. '/src/a.lua', { 'before' })
    git('add', '.')
    git('commit', '-m', 'Add files')
    helpers.write_to_file(helpers.scratch .. '/src/a.lua', { 'after' })
    for _, name in ipairs({ 'src/new.lua', 'src/skip.lua', 'src/c.txt', 'outside.lua' }) do
      helpers.write_to_file(helpers.scratch .. '/' .. name, { 'untracked' })
    end
    git('config', 'diff.relative', 'true')
    api.nvim_set_current_dir(helpers.scratch .. '/src')

    open_diff_command('-- *.lua :(exclude)skip.lua')
    eq({ 'Unstaged', ' src/', '   M a.lua', '   ? new.lua' }, panel_rows(0))
    expect_diff({ 'before' }, { 'after' })
    select_file('new.lua')
    expect_diff({ '' }, { 'untracked' })
  end)

  it('preserves spaces, assignments, flags, and numeric path names', function()
    local names = {
      '--commit',
      '--diff=none',
      '--flag',
      '--unified',
      '001',
      'a=b',
      'nil',
      'with space.txt',
      '{one,two}.txt',
    }
    for _, name in ipairs(names) do
      helpers.write_to_file(helpers.scratch .. '/' .. name, { name })
    end
    helpers.write_to_file(helpers.scratch .. '/not-selected', { 'outside' })
    open_diff_command(
      '-- --commit --diff=none --flag --unified 001 a=b nil with\\ space.txt {one,two}.txt'
    )
    eq({
      'Unstaged',
      ' ? --commit',
      ' ? --diff=none',
      ' ? --flag',
      ' ? --unified',
      ' ? 001',
      ' ? a=b',
      ' ? nil',
      ' ? with space.txt',
      ' ? {one,two}.txt',
    }, api.nvim_buf_get_lines(0, 1, -3, false))
    select_file('with space.txt')
    expect_diff({ '' }, { 'with space.txt' })
  end)

  it('filters ranges by historical paths missing from the working tree', function()
    helpers.write_to_file(helpers.test_file, { 'after' })
    helpers.write_to_file(helpers.scratch .. '/noise.txt', { 'noise' })
    git('add', '.')
    git('commit', '-am', 'Change historical files')
    git('rm', 'dummy.txt')
    git('commit', '-m', 'Remove historical file')

    for _, revision in ipairs({ 'HEAD~2..HEAD~1', 'HEAD~2...HEAD~1' }) do
      for _, separator in ipairs({ ' ', ' -- ' }) do
        open_diff_command(revision .. separator .. 'dummy.txt missing.txt')
        eq({ ' M dummy.txt' }, api.nvim_buf_get_lines(0, 1, -3, false))
        expect_diff({ 'original' }, { 'after' })
        helpers.feed('q')
      end
    end
  end)

  it('accepts Lua pathspecs and shows an empty panel when no paths match', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/other.txt', { 'untracked' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    helpers.chdir_tmp()
    open_diff(nil, { 'dummy.txt' })
    eq({ 'Unstaged', ' M dummy.txt' }, panel_rows(0))
    eq({ { 'original' }, { 'changed' } }, diff_state())
    helpers.feed('q')
    open_diff(nil, { 'missing.txt' })
    eq({ 'No changes' }, api.nvim_buf_get_lines(0, 1, -3, false))
    eq({}, diff_state())
  end)

  it('shows staged, unstaged, and untracked files while excluding ignored files', function()
    git('config', 'status.showUntrackedFiles', 'no')

    -- Establish the tracked paths before mixing index and worktree changes.
    helpers.write_to_file(helpers.scratch .. '/deleted.txt', { 'deleted' })
    helpers.write_to_file(helpers.scratch .. '/old.txt', { 'renamed' })
    helpers.write_to_file(helpers.scratch .. '/recreated.txt', { 'tracked' })
    git('add', '.')
    git('commit', '-m', 'Add files')

    git('rm', 'deleted.txt')
    git('mv', 'old.txt', 'renamed.txt')
    git('rm', '--cached', 'recreated.txt')
    helpers.write_to_file(helpers.scratch .. '/recreated.txt', { 'replacement' })

    helpers.write_to_file(helpers.test_file, { 'staged' })
    helpers.write_to_file(helpers.scratch .. '/staged.txt', { 'added' })
    git('add', 'dummy.txt', 'staged.txt')
    helpers.write_to_file(helpers.test_file, { 'unstaged' })

    helpers.write_to_file(helpers.scratch .. '/new dir/new file.txt', { 'untracked' })
    helpers.write_to_file(helpers.scratch .. '/.git/info/exclude', { 'ignored.txt' })
    helpers.write_to_file(helpers.scratch .. '/ignored.txt', { 'ignored' })

    open_diff('HEAD')
    eq('Diff: HEAD', api.nvim_buf_get_lines(0, 0, 1, false)[1])
    eq({
      ' new dir/',
      '   ?? new file.txt',
      ' D  deleted.txt',
      ' MM dummy.txt',
      ' D? recreated.txt',
      ' R  old.txt -> renamed.txt',
      ' A  staged.txt',
    }, api.nvim_buf_get_lines(0, 1, -3, false))
    eq({ '+1', '-1', '+1 -1', '+1 -1', '+1' }, diffstat())
    eq({ { '' }, { 'untracked' } }, diff_state())

    -- Every status still opens the full comparison against HEAD.
    select_file('dummy.txt')
    expect_diff({ 'original' }, { 'unstaged' })

    select_file('recreated.txt')
    expect_diff({ 'tracked' }, { 'replacement' })

    select_file('renamed.txt')
    expect_diff({ 'renamed' }, { 'renamed' })

    select_file('staged.txt')
    expect_diff({ '' }, { 'added' })

    select_file('new file.txt')
    expect_diff({ '' }, { 'untracked' })
    helpers.eq_path(helpers.scratch .. '/new dir/new file.txt', api.nvim_buf_get_name(0))
    eq(true, exec_lua('return vim.bo.modifiable'))
    helpers.wait_for_attach()

    select_file('new file.txt', 'q')
    -- Move a staged file in the working tree. Its staged row still uses its
    -- original path, which now has no working file.
    helpers.write_to_file(helpers.test_file, { 'staged' })
    assert(vim.uv.fs_rename(helpers.test_file, helpers.scratch .. '/moved.txt'))
    git('add', '-N', 'moved.txt')
    helpers.write_to_file(
      helpers.scratch .. '/.git/info/exclude',
      { 'ignored.txt', 'recreated.txt' }
    )
    open_diff()
    eq(true, vim.tbl_contains(panel_rows(0), ' R dummy.txt -> moved.txt'))
    eq(false, vim.tbl_contains(panel_rows(0), ' ? recreated.txt'))
    select_file('dummy.txt', nil, 'Staged')
    expect_diff({ 'original' }, { '' })

    -- A staged deletion still previews the working file when Git ignores it.
    select_file('recreated.txt', nil, 'Staged')
    expect_diff({ 'tracked' }, { 'replacement' })
  end)

  it('counts saved changes against the selected revision despite unsaved edits', function()
    helpers.write_to_file(helpers.test_file, { 'committed', 'second line' })
    git('commit', '-am', 'Change the file')
    local staged = { 'staged', 'second line', 'third line' }
    helpers.write_to_file(helpers.test_file, staged)
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, { 'saved working tree' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    api.nvim_buf_set_lines(0, 0, -1, false, { 'original', 'unsaved' })

    open_diff('HEAD~')
    local panel = api.nvim_get_current_buf()
    eq({ '+1 -1' }, diffstat(panel))
    eq({ ' MM dummy.txt' }, api.nvim_buf_get_lines(panel, 1, -3, false))
    expect_diff({ 'original' }, { 'original', 'unsaved' })
    select_file('dummy.txt')
    api.nvim_command('Gitsigns reset_buffer')
    eq(staged, api.nvim_buf_get_lines(0, 0, -1, false))
    eq({ '+1 -1' }, diffstat(panel))
    api.nvim_command('write')
    helpers.expectf(function()
      eq({ '+3 -1' }, diffstat(panel))
      eq({ ' M  dummy.txt' }, api.nvim_buf_get_lines(panel, 1, -3, false))
    end)

    -- Commit comparisons retain their own counts.
    open_commit('HEAD')
    eq({ '+2 -1' }, diffstat())
  end)

  for _, diff in ipairs({ 'split', 'none', 'unified' }) do
    it('refreshes saved counts after writing reset hunks: diff=' .. diff, function()
      local original = { 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight' }
      helpers.write_to_file(helpers.test_file, original)
      git('commit', '-am', 'Add lines')
      local changed = vim.deepcopy(original)
      changed[2], changed[8] = 'changed', 'also changed'
      helpers.write_to_file(helpers.test_file, changed)
      helpers.edit(helpers.test_file)
      helpers.wait_for_attach()
      local source_win = api.nvim_get_current_win()

      open_diff(nil, nil, { diff = diff })
      local panel = api.nvim_get_current_buf()
      eq({ '+2 -2' }, diffstat(panel))
      select_file('dummy.txt')
      local right = api.nvim_get_current_win()
      api.nvim_win_set_cursor(right, { 2, 0 })
      api.nvim_command('Gitsigns reset_hunk')
      eq('two', api.nvim_buf_get_lines(0, 1, 2, false)[1])
      eq({ '+2 -2' }, diffstat(panel))
      eq(changed, helpers.fn.readfile(helpers.test_file))
      api.nvim_command('write')
      helpers.expectf(function()
        eq({ '+1 -1' }, diffstat(panel))
        eq(right, api.nvim_get_current_win())
      end)

      -- Saving from another tab refreshes the panel without taking focus.
      api.nvim_set_current_win(source_win)
      api.nvim_command('Gitsigns reset_buffer')
      eq(original, api.nvim_buf_get_lines(0, 0, -1, false))
      eq({ '+1 -1' }, diffstat(panel))
      eq({ 'Unstaged', ' M dummy.txt' }, panel_rows(panel))

      api.nvim_command('write')
      helpers.expectf(function()
        eq({ 'No changes' }, api.nvim_buf_get_lines(panel, 1, -3, false))
        eq(source_win, api.nvim_get_current_win())
      end)
    end)
  end

  it('refreshes saved directory counts on write without moving the panel', function()
    for _, name in ipairs({ 'one', 'two' }) do
      helpers.write_to_file(helpers.scratch .. '/src/' .. name .. '.txt', { 'original' })
    end
    git('add', '.')
    git('commit', '-m', 'Add files')
    for _, name in ipairs({ 'one', 'two' }) do
      local file = helpers.scratch .. '/src/' .. name .. '.txt'
      helpers.write_to_file(file, { 'saved change' })
      helpers.edit(file)
      helpers.wait_for_attach()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved change', 'extra line' })
    end
    local other = api.nvim_get_current_buf()
    helpers.write_to_file(helpers.scratch .. '/a/extra.txt', { 'untracked' })

    open_diff(nil, { 'a/', 'src/' })
    local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    eq({ '+1', '+1 -1', '+1 -1' }, diffstat(panel))
    select_file('one.txt')
    expect_diff({ 'original' }, { 'unsaved change', 'extra line' })
    local right = api.nvim_get_current_win()
    select_line('^ src/$')
    local view = exec_lua(function(win)
      return vim.api.nvim_win_call(win, function()
        vim.cmd('normal! zt')
        return vim.fn.winsaveview()
      end)
    end, panel_win)
    eq(5, view.topline)
    local selection = api.nvim_get_namespaces().gitsigns_diff_selection
    local selected = api.nvim_buf_get_extmarks(panel, selection, 0, -1, {})
    local lines = api.nvim_buf_get_lines(panel, 0, -1, false)

    api.nvim_set_current_win(right)
    api.nvim_command('write')
    helpers.expectf(function()
      eq({ '+1', '+2 -1', '+1 -1' }, diffstat(panel))
      eq(true, api.nvim_get_option_value('modified', { buf = other }))
      eq(lines, api.nvim_buf_get_lines(panel, 0, -1, false))
      eq(selected, api.nvim_buf_get_extmarks(panel, selection, 0, -1, {}))
      eq(
        view,
        exec_lua(function(win)
          return vim.api.nvim_win_call(win, vim.fn.winsaveview)
        end, panel_win)
      )
      eq(right, api.nvim_get_current_win())
      exec_lua(function(win)
        vim.api.nvim_win_call(win, function()
          assert(vim.fn.foldclosed(5) == 5)
          assert(vim.fn.foldtextresult(5):find('+3 -2', 1, true))
        end)
      end, panel_win)
    end)
  end)

  it('refreshes the panel after external index changes for an unopened file', function()
    helpers.setup_gitsigns(watcher_config)

    -- Open a clean panel so there are no file buffers attached to the repository.
    open_diff()
    local panel = api.nvim_get_current_buf()
    eq({ 'No changes' }, panel_rows(panel))

    local path = helpers.scratch .. '/new.txt'
    helpers.write_to_file(path, { 'new file' })
    git('add', 'new.txt')
    helpers.expectf(function()
      eq({ 'Staged', ' A new.txt' }, panel_rows(panel))
    end)

    git('reset', '-q', '--', 'new.txt')
    helpers.expectf(function()
      eq({ 'Unstaged', ' ? new.txt' }, panel_rows(panel))
    end)

    eq(-1, helpers.fn.bufnr(path))
  end)

  for _, case in ipairs({
    { name = 'an edited right pane', command = 'enew', edited = true },
    { name = 'an edited left pane', command = 'wincmd h | enew', edited = true },
    { name = 'a closed base pane', command = 'wincmd h | close' },
    { name = 'a disabled split preview', command = 'diffoff!' },
    {
      name = 'a disabled unified preview',
      command = 'Gitsigns diffthis unified=true',
      diff = 'unified',
    },
  }) do
    it('preserves ' .. case.name .. ' on an index update', function()
      helpers.setup_gitsigns(watcher_config)
      helpers.write_to_file(helpers.test_file, { 'staged' })
      git('add', 'dummy.txt')

      -- Staging the original contents clears the preview in the edited-pane cases.
      local working = { case.edited and 'original' or 'working' }
      helpers.write_to_file(helpers.test_file, working)
      open_diff(nil, nil, { diff = case.diff or 'split' })
      local panel = api.nvim_get_current_buf()

      local function expect_preview(base)
        if case.diff == 'unified' then
          helpers.expectf(function()
            eq(base, unified_removed())
          end)
        else
          expect_diff(base, working)
        end
      end

      if not case.edited then
        -- Load the HEAD buffer so a refresh would switch comparisons immediately.
        select_file('dummy.txt', nil, 'Staged')
        expect_preview({ 'original' })
      end
      select_file('dummy.txt', nil, 'Unstaged')
      expect_preview({ 'staged' })

      local function layout()
        return exec_lua(function()
          local unified = require('gitsigns.unified')
          local state = { focus = vim.api.nvim_get_current_win(), panes = {} }
          for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            state.panes[#state.panes + 1] = {
              win,
              vim.api.nvim_win_get_buf(win),
              vim.wo[win].diff,
              unified.get_view(win) ~= nil,
            }
          end
          return state
        end)
      end

      local before = layout()
      api.nvim_command(case.command)
      if case.edited then
        api.nvim_set_current_line('unsaved edit')
      end
      local layout_after_command = layout()
      eq(false, vim.deep_equal(before, layout_after_command))

      local rows = case.edited and { 'No changes' } or { 'Staged', ' M dummy.txt' }
      git('add', 'dummy.txt')
      helpers.expectf(function()
        eq(rows, panel_rows(panel))
        eq(layout_after_command, layout())
      end)

      if case.edited then
        eq('unsaved edit', api.nvim_get_current_line())
        eq(true, exec_lua('return vim.bo.modified'))
      else
        -- An explicit preview can resume the comparison.
        select_file('dummy.txt', nil, 'Staged')
        expect_preview({ 'original' })
      end
    end)
  end

  it('refreshes after a Git update changes the base of the displayed diff', function()
    helpers.setup_gitsigns(watcher_config)

    local staged = { 'original', 'staged line' }
    local working = { 'original', 'staged line', 'working line' }
    helpers.write_to_file(helpers.test_file, staged)
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, working)

    open_diff('HEAD')
    local panel = api.nvim_get_current_buf()
    expect_diff({ 'original' }, working)

    git('commit', '-m', 'Commit the staged line')
    expect_diff(staged, working)
    eq(panel, api.nvim_get_current_buf())
    eq({ '  M dummy.txt' }, panel_rows(panel))
  end)

  it('retries a failed preview read on the next refresh', function()
    local staged, working = { 'staged' }, { 'working' }
    helpers.write_to_file(helpers.test_file, working)
    open_diff()
    local panel = api.nvim_get_current_buf()
    expect_diff({ 'original' }, working)

    helpers.write_to_file(helpers.test_file, staged)
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, working)
    exec_lua(function(oid)
      local Repo = require('gitsigns.git.repo')
      local read = Repo.get_file_text
      Repo.get_file_text = function(self, object, relpath, ...)
        if object == oid and select('#', ...) == 0 then
          Repo.get_file_text = read
          return {}, 'Index snapshot read failed'
        end
        return read(self, object, relpath, ...)
      end
    end, git_output('rev-parse', ':dummy.txt')[1])

    api.nvim_command('wincmd l | wincmd l')
    api.nvim_command('write!')
    helpers.expectf(function()
      eq({ 'Unstaged', ' M dummy.txt', '', 'Staged', ' M dummy.txt' }, panel_rows(panel))
      assert(
        api.nvim_exec2('messages', { output = true }).output:find('Index snapshot read failed')
      )
    end)
    expect_diff({ 'original' }, working)

    api.nvim_command('write!')
    expect_diff(staged, working)
  end)

  it('refreshes the explicit diff preview when intent-to-add reveals a rename', function()
    helpers.setup_gitsigns(watcher_config)

    assert(vim.uv.fs_rename(helpers.test_file, helpers.scratch .. '/a-new.txt'))
    open_diff('HEAD')
    local panel = api.nvim_get_current_buf()
    eq({ ' ?? a-new.txt', '  D dummy.txt' }, panel_rows(panel))
    expect_diff({ '' }, { 'original' })

    -- Only the index changes. The new path now compares against the old path in HEAD.
    git('add', '-N', 'a-new.txt')
    expect_diff({ 'original' }, { 'original' })
    eq(panel, api.nvim_get_current_buf())
    eq({ '  R dummy.txt -> a-new.txt' }, panel_rows(panel))
  end)

  it('refreshes after a Git update during the initial read', function()
    helpers.setup_gitsigns(watcher_config)

    pause_diff_read(1)
    api.nvim_command('Gitsigns diff')
    wait_for_diff_read()
    exec_lua(function()
      -- Observe the repository watcher before letting the panel finish opening.
      _G.stop_watching_initial_diff = _G.paused_diff_read.repo:on_update(function()
        local paths = vim.fn.systemlist({ 'git', 'ls-files', '--', 'new.txt' })
        vim.g.initial_diff_updated = paths[1] == 'new.txt'
      end)
    end)

    helpers.write_to_file(helpers.scratch .. '/new.txt', { 'new file' })
    git('add', 'new.txt')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.g.initial_diff_updated'))
    end)
    exec_lua('_G.stop_watching_initial_diff()')
    resume_diff_read()

    expect_diff({ '' }, { 'new file' })
    eq({ 'Staged', ' A new.txt' }, panel_rows(0))
  end)

  for _, diff in ipairs({ 'split', 'none', 'unified' }) do
    it('refreshes the comparison after staging from a buffer: diff=' .. diff, function()
      local original = { 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight' }
      local lines = vim.deepcopy(original)
      helpers.write_to_file(helpers.test_file, lines)
      git('commit', '-am', 'Add lines')
      lines[2], lines[8] = 'changed', 'also changed'
      helpers.write_to_file(helpers.test_file, lines)
      helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })
      helpers.edit(helpers.test_file)
      helpers.wait_for_attach()
      local source_win = api.nvim_get_current_win()

      open_diff(nil, nil, { diff = diff })
      local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
      select_file('dummy.txt')
      local right, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      local left = diff == 'split' and helpers.fn.win_getid(helpers.fn.winnr('h'))
      local index_buf = left and api.nvim_win_get_buf(left)
      api.nvim_win_set_cursor(right, { 8, 1 })
      select_file('z.txt', '$')
      api.nvim_set_current_win(right)

      --- @param rows string[]
      --- @param win integer
      local function expect_review(rows, win)
        helpers.expectf(function()
          eq(rows, panel_rows(panel))
          eq(win, api.nvim_get_current_win())
          local cursor = api.nvim_win_get_cursor(panel_win)
          eq(' ? z.txt', api.nvim_buf_get_lines(panel, cursor[1] - 1, cursor[1], false)[1])
          eq(buf, api.nvim_win_get_buf(right))
          eq(true, api.nvim_get_option_value('modifiable', { buf = buf }))
          eq(lines, api.nvim_buf_get_lines(buf, 0, -1, false))
          eq({ 8, 1 }, api.nvim_win_get_cursor(right))
        end)
      end

      -- The unstaged comparison must drop the staged hunk and keep its working buffer.
      helpers.stage_hunk({ 2, 2 })
      expect_review({ 'Unstaged', ' M dummy.txt', ' ? z.txt', '', 'Staged', ' M dummy.txt' }, right)
      if diff == 'split' then
        local partial = vim.deepcopy(original)
        partial[2] = lines[2]
        expect_diff(partial, lines)
        eq(index_buf, api.nvim_win_get_buf(assert(left)))
      elseif diff == 'unified' then
        helpers.expectf(function()
          eq({ 'eight' }, unified_removed())
        end)
      end

      -- Updates from another tab must refresh the panel without taking focus.
      api.nvim_set_current_win(source_win)
      api.nvim_command('Gitsigns stage_buffer')
      expect_review(
        { 'Unstaged', ' ✓ dummy.txt', ' ? z.txt', '', 'Staged', ' M dummy.txt' },
        source_win
      )
      if index_buf then
        helpers.expectf(function()
          local head_buf = api.nvim_win_get_buf(assert(left))
          eq(original, api.nvim_buf_get_lines(head_buf, 0, -1, false))
          eq(false, api.nvim_buf_is_valid(index_buf))
        end)
      end

      -- The Staged row still displays the normal working buffer and its staged signs.
      helpers.expectf(function()
        local signs = {}
        for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
          if mark[4].sign_hl_group == 'GitSignsStagedChange' then
            signs[#signs + 1] = mark[2] + 1
          end
        end
        eq({ 2, 8 }, signs)
      end)

      api.nvim_command('Gitsigns reset_buffer_index')
      expect_review({ 'Unstaged', ' M dummy.txt', ' ? z.txt' }, source_win)
    end)
  end

  for _, case in ipairs({
    { diff = 'split', key = ']f', target = 'y.txt' },
    { diff = 'unified', key = '[f', target = 'a.txt' },
    { diff = 'none', key = '2]f', target = 'z.txt', queued = true },
  }) do
    it('continues in Unstaged after staging the final hunk: diff=' .. case.diff, function()
      local paths = { 'a.txt', 'dummy.txt', 'y.txt', 'z.txt' }
      for _, name in ipairs(paths) do
        helpers.write_to_file(helpers.scratch .. '/' .. name, { 'one', 'two', 'three' })
      end
      git('add', '.')
      git('commit', '-m', 'Add files')
      for _, name in ipairs(paths) do
        helpers.write_to_file(helpers.scratch .. '/' .. name, { 'one', 'changed', 'three' })
      end

      if case.queued then
        pause_diff_read(2)
      end
      open_diff(nil, nil, { diff = case.diff })
      local panel = api.nvim_get_current_buf()

      --- @param name string
      local function open_file(name)
        select_file(name)
        helpers.expectf(function()
          eq(name, helpers.fn.expand('%:t'))
          if case.diff == 'unified' then
            eq({ 'two' }, unified_removed())
          end
        end)
      end

      -- Save a cursor away from the first hunk in the destination buffer.
      open_file(case.target)
      api.nvim_win_set_cursor(0, { 3, 1 })
      open_file('dummy.txt')
      helpers.wait_for_attach()
      local right = api.nvim_get_current_win()

      -- Hold a refresh that still sees the file as unstaged.
      if case.queued then
        api.nvim_command('write')
        wait_for_diff_read()
      end
      api.nvim_win_set_cursor(right, { 2, 1 })
      helpers.stage_hunk()
      eq({ 2, 1 }, api.nvim_win_get_cursor(right))

      if case.queued then
        helpers.feed(case.key)
        resume_diff_read()
      else
        helpers.expectf(function()
          eq(' ✓ dummy.txt', panel_rows(panel)[3])
          eq({ 2, 1 }, api.nvim_win_get_cursor(right))
        end)
        helpers.feed(case.key)
      end

      helpers.expectf(function()
        eq(
          { 'Unstaged', ' M a.txt', ' M y.txt', ' M z.txt', '', 'Staged', ' M dummy.txt' },
          panel_rows(panel)
        )
        eq(case.target, helpers.fn.expand('%:t'))
        eq({ 2, 0 }, api.nvim_win_get_cursor(right))
        eq(right, api.nvim_get_current_win())
      end)
    end)
  end

  it('keeps the staging target when file navigation arrives during a preview read', function()
    local paths = { 'a.txt', 'dummy.txt', 'z.txt' }
    for _, name in ipairs(paths) do
      helpers.write_to_file(helpers.scratch .. '/' .. name, { 'original ' .. name })
    end
    git('add', '.')
    git('commit', '-m', 'Add files')
    for _, name in ipairs(paths) do
      helpers.write_to_file(helpers.scratch .. '/' .. name, { 'changed ' .. name })
    end

    open_diff()
    expect_diff({ 'original a.txt' }, { 'changed a.txt' })

    pause_blob_read(':0:z.txt')
    select_file('z.txt', '<S-CR>')
    helpers.expectf(function()
      eq(true, exec_lua('return _G.resume_read ~= nil'))
    end)
    helpers.feed(']f')
    exec_lua('_G.resume_read()')
    expect_diff({ 'original z.txt' }, { 'changed z.txt' })

    helpers.feed('s')
    helpers.expectf(function()
      eq({ 'z.txt' }, git_output('diff', '--cached', '--name-only'))
    end)
  end)

  it('keeps a staged file selected without counting it in unstaged directories', function()
    local screen = require('nvim-test.screen').new(96, 18)
    screen:attach()
    -- Use distinct foregrounds to catch a dim highlight hiding the selection.
    api.nvim_set_hl(0, 'GitSignsDiffStaged', { fg = 0x888888 })
    api.nvim_set_hl(0, 'QuickFixLine', { fg = 0x00ff00 })
    screen:set_default_attr_ids({
      [1] = { foreground = 0x888888 },
      [2] = { foreground = 0x00ff00 },
    })

    helpers.write_to_file(helpers.scratch .. '/src/nested/a.txt', { 'first' })
    helpers.write_to_file(helpers.scratch .. '/src/b.txt', { 'second' })
    open_diff()
    local panel = api.nvim_get_current_buf()
    local initial = panel_rows(panel)

    -- The last file in nested/ is staged. Its row still shows the open comparison.
    select_file('a.txt', 's')
    helpers.expectf(function()
      eq('     ✓ a.txt', panel_rows(panel)[4])
      eq({ 'staged', '+1', '+1' }, diffstat(panel))
    end)
    select_line('^ src/$', '0')
    screen:expect({ any = '{1:✓ }{2:a%.txt} +{1:staged}' })
    screen:detach()

    -- The temporary row acts on the real Staged file and survives a second stage.
    select_file('a.txt', 'u', 'Unstaged')
    helpers.expectf(function()
      eq(initial, panel_rows(panel))
    end)
    select_file('a.txt', 's')
    helpers.expectf(function()
      eq('     ✓ a.txt', panel_rows(panel)[4])
    end)

    select_line('^ src/$', nil, 'Unstaged')
    local label = helpers.fn.foldtextresult(3)
    eq('(1)', label:match('%(%d+%)'))
    eq('+1', label:match('%+%d+'))

    -- Opening the next file drops the now empty Unstaged directory.
    helpers.feed(']f')
    helpers.expectf(function()
      eq('   ? b.txt', api.nvim_get_current_line())
      eq(
        { 'Unstaged', ' src/', '   ? b.txt', '', 'Staged', ' src/', '   nested/', '     A a.txt' },
        panel_rows(panel)
      )
    end)
  end)

  for _, key in ipairs({ 's', '<CR>' }) do
    it('applies ' .. key .. ' to the next file during a write refresh', function()
      helpers.write_to_file(helpers.test_file, { 'changed' })
      helpers.write_to_file(helpers.scratch .. '/z.txt', { 'next file' })
      pause_diff_read(2)
      open_diff(nil, nil, { diff = 'none' })
      local panel = api.nvim_get_current_win()
      select_file('dummy.txt')
      helpers.expectf(function()
        eq('dummy.txt', helpers.fn.expand('%:t'))
      end)

      api.nvim_command('write')
      wait_for_diff_read()
      api.nvim_set_current_win(panel)
      helpers.feed(']f' .. key)
      resume_diff_read()

      helpers.expectf(function()
        if key == 's' then
          eq({ 'z.txt' }, git_output('diff', '--cached', '--name-only'))
        else
          eq('z.txt', helpers.fn.expand('%:t'))
        end
      end)
    end)
  end

  it('keeps the cursor on the staged file after replacing the preview', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'next file' })
    open_diff(nil, nil, { diff = 'none' })
    local panel = api.nvim_get_current_buf()
    local panel_win = api.nvim_get_current_win()
    select_file('dummy.txt', 's')
    helpers.expectf(function()
      eq(true, vim.tbl_contains(panel_rows(panel), 'Staged'))
    end)

    api.nvim_command('wincmd l')
    api.nvim_command('edit y.txt')
    api.nvim_set_current_line('new file')
    api.nvim_command('write')
    helpers.expectf(function()
      eq({ 'Unstaged', ' ? y.txt', ' ? z.txt', '', 'Staged', ' M dummy.txt' }, panel_rows(panel))
      local lnum = api.nvim_win_get_cursor(panel_win)[1]
      eq(' M dummy.txt', api.nvim_buf_get_lines(panel, lnum - 1, lnum, false)[1])
    end)
  end)

  it('keeps a queued next-file destination when staging removes the displayed row', function()
    helpers.write_to_file(helpers.test_file, { 'staged' })
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, { 'original' })
    helpers.write_to_file(helpers.scratch .. '/a.txt', { 'earlier' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'later' })

    pause_diff_read(2)
    open_diff(nil, nil, { diff = 'none' })
    local panel = api.nvim_get_current_buf()
    select_file('dummy.txt', nil, 'Unstaged')
    helpers.expectf(function()
      eq('dummy.txt', helpers.fn.expand('%:t'))
    end)
    helpers.wait_for_attach()

    -- Staging the working change cancels the staged change for dummy.txt.
    helpers.stage_hunk()
    wait_for_diff_read()
    helpers.feed(']f')
    resume_diff_read()

    helpers.expectf(function()
      eq({ 'Unstaged', ' ? a.txt', ' ? z.txt' }, panel_rows(panel))
      eq('z.txt', helpers.fn.expand('%:t'))
    end)
  end)

  it('does not apply a queued toggle to the newly staged file', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'next file' })
    pause_diff_read(2)
    open_diff()
    local panel = api.nvim_get_current_buf()

    -- Both commands target the Unstaged row while it still shows M.
    select_file('dummy.txt', 's')
    wait_for_diff_read()
    select_file('dummy.txt', '<Space>')
    helpers.feed(']f')
    resume_diff_read()

    helpers.expectf(function()
      eq(' ? z.txt', api.nvim_get_current_line())
      eq({ 'Unstaged', ' ? z.txt', '', 'Staged', ' M dummy.txt' }, panel_rows(panel))
      eq({ 'dummy.txt' }, git_output('diff', '--cached', '--name-only'))
    end)
  end)

  it('keeps a queued stage when next-file has no destination', function()
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })

    pause_diff_read(2)
    open_diff(nil, nil, { diff = 'none' })
    local panel = api.nvim_get_current_buf()
    select_file('z.txt')
    helpers.expectf(function()
      eq('z.txt', helpers.fn.expand('%:t'))
    end)

    api.nvim_command('write')
    wait_for_diff_read()
    select_file('z.txt', 's')
    helpers.feed(']f')
    resume_diff_read()

    helpers.expectf(function()
      eq({ 'Unstaged', ' ✓ z.txt', '', 'Staged', ' A z.txt' }, panel_rows(panel))
      eq({ 'z.txt' }, git_output('diff', '--cached', '--name-only'))
    end)

    -- The real Staged row is now the next entry in the tree.
    helpers.feed(']f')
    helpers.expectf(function()
      eq({ 'Staged', ' A z.txt' }, panel_rows(panel))
      eq(' A z.txt', api.nvim_get_current_line())
    end)
  end)

  for _, case in ipairs({
    { first = '<S-CR>', destination = 'b.txt' },
    { first = ']f', destination = 'z.txt' },
  }) do
    it(
      'opens the last requested file when ' .. case.first .. ' comes first during a refresh',
      function()
        for _, name in ipairs({ 'a.txt', 'b.txt', 'z.txt' }) do
          helpers.write_to_file(helpers.scratch .. '/' .. name, { name })
        end

        pause_diff_read(2)
        open_diff(nil, nil, { diff = 'none' })
        local panel = api.nvim_get_current_win()
        local right = helpers.fn.win_getid(helpers.fn.winnr('l'))
        eq({ 'a.txt' }, api.nvim_buf_get_lines(api.nvim_win_get_buf(right), 0, -1, false))

        api.nvim_set_current_win(right)
        api.nvim_command('write')
        wait_for_diff_read()
        api.nvim_set_current_win(panel)

        -- ]f requests b.txt from the open preview of a.txt.
        if case.first == '<S-CR>' then
          select_file('z.txt', '<S-CR>')
          helpers.feed(']f')
        else
          helpers.feed(']f')
          select_file('z.txt', '<S-CR>')
        end
        resume_diff_read()

        helpers.expectf(function()
          eq(panel, api.nvim_get_current_win())
          eq(' ? ' .. case.destination, api.nvim_get_current_line())
          eq(
            { case.destination },
            api.nvim_buf_get_lines(api.nvim_win_get_buf(right), 0, -1, false)
          )
        end)
      end
    )
  end

  it('keeps open diff folds when staging other hunks in the same file', function()
    api.nvim_command('set diffopt=internal,filler,context:3')
    local original = {}
    for i = 1, 120 do
      original[i] = ('line %03d'):format(i)
    end
    helpers.write_to_file(helpers.test_file, original)
    git('commit', '-am', 'Add lines')

    local working = vim.deepcopy(original)
    working[50], working[80] = 'second change', 'third change'
    table.insert(working, 20, 'first change')
    helpers.write_to_file(helpers.test_file, working)
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()

    open_diff_command('')
    api.nvim_command('wincmd l | wincmd l')
    expect_diff(original, working)
    local right = api.nvim_get_current_win()
    local left = helpers.fn.win_getid(helpers.fn.winnr('h'))
    local index_buf = api.nvim_win_get_buf(left)
    local ns = api.nvim_create_namespace('index_preview_anchor')
    local anchor = api.nvim_buf_set_extmark(index_buf, ns, 99, 0, {})

    exec_lua(function()
      _G.index_preview_updates = {}
      vim.api.nvim_create_autocmd('User', {
        pattern = 'GitSignsUpdate',
        callback = function(args)
          local buf = args.data.buffer
          if vim.bo[buf].buftype == 'nowrite' then
            _G.index_preview_updates[#_G.index_preview_updates + 1] = buf
          end
        end,
      })
    end)

    --- @param left_line integer
    --- @param right_line integer
    local function folds(left_line, right_line)
      return exec_lua(function(wins, lines)
        local closed = {}
        for i, win in ipairs(wins) do
          closed[i] = vim.api.nvim_win_call(win, function()
            return vim.fn.foldclosed(lines[i])
          end)
        end
        return closed
      end, { left, right }, { left_line, right_line })
    end

    -- Open the fold at the end of the file in both panes.
    helpers.feed('Gzo')
    helpers.expectf(function()
      eq({ -1, -1 }, folds(120, 121))
    end)
    eq({ 1, 1 }, folds(1, 1))

    helpers.feed('20G')
    helpers.stage_hunk()
    table.insert(original, 20, working[20])
    expect_diff(original, working)
    eq({ -1, -1 }, folds(121, 121))
    eq({ 1, 1 }, folds(1, 1))
    eq({ 100, 0 }, api.nvim_buf_get_extmark_by_id(index_buf, ns, anchor, {}))
    eq({ index_buf }, exec_lua('return _G.index_preview_updates'))

    helpers.feed('zR')
    helpers.expectf(function()
      eq({ -1, -1 }, folds(1, 1))
    end)
    helpers.feed('51G')
    helpers.stage_hunk()
    original[51] = working[51]
    expect_diff(original, working)
    eq({ -1, -1 }, folds(1, 1))
    eq({ -1, -1 }, folds(121, 121))
    eq({ 100, 0 }, api.nvim_buf_get_extmark_by_id(index_buf, ns, anchor, {}))
    eq({ index_buf, index_buf }, exec_lua('return _G.index_preview_updates'))
  end)

  --- @param path string
  local function pause_index_read(path)
    exec_lua(function(filename)
      local Repo = require('gitsigns.git.repo')
      local read = Repo.get_file_text
      _G.index_reads = 0
      Repo.get_file_text = function(self, oid, relpath, ...)
        if relpath == filename and select('#', ...) == 0 then
          _G.index_reads = _G.index_reads + 1
          if _G.index_reads == 1 then
            _G.index_read = coroutine.running()
            require('gitsigns.async').await(1, function(resume)
              _G.resume_index_read = resume
            end)
          end
        end
        return read(self, oid, relpath, ...)
      end
    end, path)
  end

  local function resume_index_read()
    exec_lua(function()
      _G.resume_index_read()
      assert(vim.wait(5000, function()
        return coroutine.status(_G.index_read) == 'dead'
      end))
    end)
  end

  for _, action in ipairs({ 'closes the panel', 'shares the index buffer' }) do
    it('finishes a pending index read after the user ' .. action, function()
      local original = { 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight' }
      helpers.write_to_file(helpers.test_file, original)
      git('commit', '-am', 'Add lines')
      local working = vim.deepcopy(original)
      working[2], working[8] = 'first change', 'second change'
      helpers.write_to_file(helpers.test_file, working)
      helpers.edit(helpers.test_file)
      helpers.wait_for_attach()

      open_diff_command('')
      local panel = api.nvim_get_current_win()
      api.nvim_command('wincmd l | wincmd l')
      expect_diff(original, working)
      local left = helpers.fn.win_getid(helpers.fn.winnr('h'))
      local index_buf = api.nvim_win_get_buf(left)

      pause_index_read('dummy.txt')

      helpers.stage_hunk({ 2, 2 })
      helpers.expectf(function()
        eq(true, exec_lua('return _G.resume_index_read ~= nil'))
      end)
      local other
      if action == 'closes the panel' then
        api.nvim_win_close(panel, false)
      else
        other = api.nvim_open_win(index_buf, false, { split = 'below', win = left })
      end

      resume_index_read()
      if other then
        local staged = vim.deepcopy(original)
        staged[2] = working[2]
        eq(staged, api.nvim_buf_get_lines(api.nvim_win_get_buf(left), 0, -1, false))
        eq(index_buf, api.nvim_win_get_buf(other))
        eq(original, api.nvim_buf_get_lines(index_buf, 0, -1, false))
      else
        expect_diff(original, working)
      end
      eq(1, exec_lua('return _G.index_reads'))
    end)
  end

  it('does not publish an index preview after leaving the tab during its read', function()
    local path = helpers.scratch .. '/z.lua'
    helpers.write_to_file(path, { 'return false' })
    git('add', 'z.lua')
    git('commit', '-m', 'Add a second file')
    helpers.write_to_file(path, { 'return true' })
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_win()

    open_diff_command('')
    local panel = api.nvim_get_current_win()
    expect_diff({ 'original' }, { 'changed' })
    pause_index_read('z.lua')
    exec_lua(function()
      _G.preview_events = {}
      local function record(buf, event)
        if
          vim.bo[buf].buftype == 'nowrite' and vim.endswith(vim.api.nvim_buf_get_name(buf), 'z.lua')
        then
          _G.preview_events[#_G.preview_events + 1] = event
        end
      end
      vim.api.nvim_create_autocmd('FileType', {
        callback = function(args)
          record(args.buf, 'FileType')
        end,
      })
      vim.api.nvim_create_autocmd('User', {
        pattern = 'GitSignsUpdate',
        callback = function(args)
          record(args.data.buffer, 'GitSignsUpdate')
        end,
      })
    end)

    select_file('z.lua')
    helpers.expectf(function()
      eq(true, exec_lua('return _G.resume_index_read ~= nil'))
    end)
    api.nvim_set_current_win(source)
    resume_index_read()
    eq({}, exec_lua('return _G.preview_events'))
    eq(source, api.nvim_get_current_win())

    api.nvim_set_current_win(panel)
    expect_diff({ 'original' }, { 'changed' })
  end)

  it('retains buffer updates and the queued staging target during a refresh', function()
    local lines = { 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight' }
    helpers.write_to_file(helpers.test_file, lines)
    git('commit', '-am', 'Add lines')
    lines[2], lines[8] = 'changed', 'changed too'
    helpers.write_to_file(helpers.test_file, lines)
    helpers.write_to_file(helpers.scratch .. '/a.txt', { 'already staged' })
    git('add', 'a.txt')
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'leave this file unstaged' })

    -- Hold the first refresh after reading the partially staged status.
    pause_diff_read(2)
    open_diff()
    local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    select_file('dummy.txt')
    helpers.wait_for_attach()
    helpers.stage_hunk({ 2, 2 })
    wait_for_diff_read()

    helpers.stage_hunk({ 8, 8 })
    -- This no-op must not stage z.txt or lose the pending buffer refresh.
    select_file('a.txt', 's')
    select_file('z.txt', '$')
    resume_diff_read()
    helpers.expectf(function()
      eq(
        { 'Unstaged', ' ✓ dummy.txt', ' ? z.txt', '', 'Staged', ' A a.txt', ' M dummy.txt' },
        panel_rows(panel)
      )
      eq({ 'a.txt', 'dummy.txt' }, git_output('diff', '--cached', '--name-only'))
      eq(panel_win, api.nvim_get_current_win())
      eq(' ? z.txt', api.nvim_get_current_line())
    end)
  end)

  it('preserves closed directories when buffer staging refreshes the panel', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    for _, path in ipairs({ 'closed/nested/file.txt', 'closed/sibling.txt', 'other/file.txt' }) do
      helpers.write_to_file(helpers.scratch .. '/' .. path, { 'untracked' })
    end
    open_diff()
    local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    select_line('^   nested/$')
    select_line('^ closed/$')
    select_line('^ other/$')
    select_file('dummy.txt')
    helpers.wait_for_attach()
    local right = api.nvim_get_current_win()

    helpers.stage_hunk()
    helpers.expectf(function()
      eq({ 'Staged', ' M dummy.txt' }, api.nvim_buf_get_lines(panel, -5, -3, false))
      eq(right, api.nvim_get_current_win())
      eq(
        { 3, 7 },
        exec_lua(function(win)
          return vim.api.nvim_win_call(win, function()
            return { vim.fn.foldclosed(3), vim.fn.foldclosed(7) }
          end)
        end, panel_win)
      )
    end)

    -- Reopening the parent must leave its previously closed child folded.
    select_line('^ closed/$')
    eq(4, helpers.fn.foldclosed(4))
    eq(7, helpers.fn.foldclosed(7))
  end)

  it('stages saved changes without changing the diff or unsaved edits', function()
    helpers.write_to_file(helpers.test_file, { 'top', 'original', 'bottom' })
    git('commit', '-am', 'Add lines')

    -- Give the index, disk, and editor buffer distinct contents.
    helpers.write_to_file(helpers.test_file, { 'top', 'staged', 'bottom' })
    git('add', 'dummy.txt')

    local disk = { 'top', 'working', 'bottom' }
    helpers.write_to_file(helpers.test_file, disk)

    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_buf()
    local unsaved = { 'top', 'unsaved', 'bottom' }
    api.nvim_buf_set_lines(source, 0, -1, false, unsaved)

    open_diff('HEAD')
    local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    select_file('dummy.txt')
    local right = api.nvim_get_current_win()
    api.nvim_win_set_cursor(right, { 3, 0 })

    exec_lua(function()
      _G.diff_changed_files = {}
      vim.api.nvim_create_autocmd('User', {
        pattern = 'GitSignsChanged',
        callback = function(args)
          table.insert(_G.diff_changed_files, args.data.file)
        end,
      })
    end)

    -- Staging changes the index without reopening the diff or replacing unsaved text.
    for i, action in ipairs({
      { '<Space>', ' M ', disk },
      { 'u', '  M', { 'top', 'original', 'bottom' } },
    }) do
      select_file('dummy.txt', action[1])
      helpers.expectf(function()
        eq({ action[2] .. ' dummy.txt' }, api.nvim_buf_get_lines(panel, 1, -3, false))

        -- The test config disables the watcher: the action must refresh hunks itself.
        eq(
          { '-' .. action[3][2], '+unsaved' },
          exec_lua(function(buf)
            return assert(require('gitsigns').get_hunks(buf))[1].lines
          end, source)
        )
        local changed_files = exec_lua('return _G.diff_changed_files')
        eq(i, #changed_files)
        helpers.eq_path(helpers.test_file, changed_files[i])
      end)

      eq(action[3], git_output('show', ':dummy.txt'))
      eq(panel_win, api.nvim_get_current_win())
      eq({ 3, 0 }, api.nvim_win_get_cursor(right))
      expect_diff({ 'top', 'original', 'bottom' }, unsaved)
    end

    eq(true, api.nvim_get_option_value('modified', { buf = source }))
    eq(disk, helpers.fn.readfile(helpers.test_file))
  end)

  it('stages and unstages listed directory descendants without opening files', function()
    local paths = {
      'src/changed.txt',
      'src/nested/partial.txt',
      'src/excluded.txt',
      'src-other/changed.txt',
    }
    for _, path in ipairs(paths) do
      helpers.write_to_file(helpers.scratch .. '/' .. path, { 'original' })
    end
    git('add', '.')
    git('commit', '-m', 'Add directories')

    -- Mix partial staging with excluded files and a similarly named sibling directory.
    for _, path in ipairs(paths) do
      helpers.write_to_file(helpers.scratch .. '/' .. path, { 'changed' })
    end
    git('add', 'src/nested/partial.txt')
    helpers.write_to_file(helpers.scratch .. '/src/nested/partial.txt', { 'remaining' })
    helpers.write_to_file(helpers.scratch .. '/src/new.txt', { 'new' })

    open_diff(nil, { 'src/', 'src-other/', ':(exclude)src/excluded.txt' })
    local panel = api.nvim_get_current_buf()
    select_line('^ src/$', nil, 'Unstaged')
    select_line('^ src/$', nil, 'Staged')

    -- Unstage the staged directory while its unstaged counterpart stays folded.
    select_line('^ src/$', 'u', 'Staged')
    helpers.expectf(function()
      eq({}, git_output('diff', '--cached', '--name-only'))
      eq('     M partial.txt', api.nvim_buf_get_lines(panel, 4, 5, false)[1])
      eq(3, helpers.fn.foldclosed(3))
    end)
    expect_diff({ 'original' }, { 'remaining' })

    -- Stage only the listed descendants, leaving excluded and sibling files alone.
    local staged = { 'src/changed.txt', 'src/nested/partial.txt', 'src/new.txt' }
    for _, action in ipairs({
      { 's', 'Unstaged', staged },
      { '<Space>', 'Staged', {} },
    }) do
      select_line('^ src/$', action[1], action[2])
      helpers.expectf(function()
        eq(action[3], git_output('diff', '--cached', '--name-only'))
        eq(#action[3] > 0, vim.tbl_contains(panel_rows(panel), 'Staged'))
      end)
      eq(-1, helpers.fn.bufnr(helpers.scratch .. '/src/changed.txt'))
    end
  end)

  it('stages and unstages both sides of a rename using literal paths', function()
    git('config', 'status.renames', 'false')

    -- The destination looks like a pathspec that could also match the unrelated file.
    local name = 'new[1].txt'
    assert(vim.uv.fs_rename(helpers.test_file, helpers.scratch .. '/' .. name))
    git('add', '-N', '--', name)
    helpers.write_to_file(helpers.scratch .. '/new1.txt', { 'unrelated' })

    open_diff()
    local panel = api.nvim_get_current_buf()

    select_file(name, '<Space>')
    helpers.expectf(function()
      eq(
        { 'Unstaged', ' ? new1.txt', '', 'Staged', ' R dummy.txt -> ' .. name },
        api.nvim_buf_get_lines(panel, 1, -3, false)
      )
    end)
    eq({ 'original' }, git_output('show', ':' .. name))

    select_file(name, '<Space>')
    helpers.expectf(function()
      eq(
        { 'Unstaged', ' D dummy.txt', ' ? new1.txt', ' ? ' .. name },
        api.nvim_buf_get_lines(panel, 1, -3, false)
      )
    end)

    eq({ 'dummy.txt' }, git_output('ls-files'))
    eq({ 'original' }, helpers.fn.readfile(helpers.scratch .. '/' .. name))
    eq({ 'unrelated' }, helpers.fn.readfile(helpers.scratch .. '/new1.txt'))
  end)

  it('shows unresolved merge conflicts under Unstaged', function()
    git('checkout', '-b', 'other')
    helpers.write_to_file(helpers.test_file, { 'theirs' })
    git('commit', '-am', 'Other change')

    git('checkout', '-b', 'review', 'HEAD~1')
    helpers.write_to_file(helpers.test_file, { 'ours' })
    git('commit', '-am', 'Our change')
    git('merge', 'other')

    open_diff()
    eq({ 'Unstaged', ' U dummy.txt' }, panel_rows(0))
    expect_diff({ 'ours' }, helpers.fn.readfile(helpers.test_file))
  end)

  it('shows and stages changes that cancel out between the index and worktree', function()
    helpers.write_to_file(helpers.test_file, { 'staged' })
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, { 'original' })
    helpers.edit(helpers.test_file)
    local working = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(working, 0, -1, false, { 'unsaved' })

    open_diff()
    local panel = api.nvim_get_current_buf()
    eq({ 'Unstaged', ' M dummy.txt', '', 'Staged', ' M dummy.txt' }, panel_rows(panel))
    eq({ '+1 -1', '+1 -1' }, diffstat(panel))
    expect_diff({ 'staged' }, { 'unsaved' })

    -- Both rows use the same working buffer, including its unsaved edits.
    helpers.feed(']f')
    expect_diff({ 'original' }, { 'unsaved' })
    select_file('dummy.txt', '<Space>', 'Unstaged')
    helpers.expectf(function()
      eq({ 'No changes' }, api.nvim_buf_get_lines(panel, 1, -3, false))
      eq({}, diff_state())
    end)
    eq({}, git_output('diff', '--cached'))
    eq({ 'unsaved' }, api.nvim_buf_get_lines(working, 0, -1, false))
    eq(true, api.nvim_get_option_value('modified', { buf = working }))
  end)

  it('keeps file actions aligned when leaving the tab during a staging refresh', function()
    helpers.write_to_file(helpers.test_file, { 'staged' })
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, { 'original' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })

    pause_diff_read(2)
    open_diff()
    local tab = api.nvim_get_current_tabpage()
    select_file('dummy.txt', '<Space>')
    wait_for_diff_read()

    -- The abandoned refresh must leave old rows aligned with their file actions.
    api.nvim_command('tabnew')
    resume_diff_read()
    api.nvim_set_current_tabpage(tab)
    select_file('z.txt')
    expect_diff({ '' }, { 'untracked' })
  end)

  it('shows diffstat for renamed, binary, and untracked files', function()
    helpers.write_to_file(helpers.test_file, { 'one', 'two', 'three', 'four', 'five' })
    git('commit', '-am', 'Add lines')
    git('mv', 'dummy.txt', 'renamed file.txt')
    helpers.write_to_file(
      helpers.scratch .. '/renamed file.txt',
      { 'one', 'two', 'three', 'four', 'new' }
    )
    helpers.write_to_file(helpers.scratch .. '/binary', { 'a\0b' })
    git('add', '.')
    git('commit', '-m', 'Rename and add binary')
    open_commit('HEAD')
    eq({ 'Bin', '+1 -1' }, diffstat())
    helpers.feed('q')

    helpers.write_to_file(helpers.scratch .. '/binary', { 'c\0d' })
    helpers.write_to_file(helpers.scratch .. '/new-binary', { 'a\0b' })
    helpers.write_to_file(helpers.scratch .. '/-', { 'first', 'second' })
    helpers.write_to_file(helpers.scratch .. '/empty', {})
    open_diff()
    eq({ '+2', 'Bin', 'Bin' }, diffstat())
  end)

  it('highlights only the selected file changes when switching working buffers', function()
    for _, file in ipairs({ 'a', 'b' }) do
      helpers.write_to_file(
        helpers.scratch .. '/' .. file .. '.txt',
        { file, 'before', file .. ' end' }
      )
    end
    git('add', '.')
    git('commit', '-m', 'Add two files')
    for _, file in ipairs({ 'a', 'b' }) do
      helpers.write_to_file(
        helpers.scratch .. '/' .. file .. '.txt',
        { file, 'after', file .. ' end' }
      )
    end
    open_diff()

    for _, file in ipairs({ 'a', 'b', 'a' }) do
      select_file(file .. '.txt')
      helpers.expectf(function()
        eq({ { file, 'before', file .. ' end' }, { file, 'after', file .. ' end' } }, diff_state())
        eq(
          { { false, true, false }, { false, true, false } },
          exec_lua(function()
            local result = {}
            for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
              if vim.wo[win].diff then
                result[#result + 1] = vim.api.nvim_win_call(win, function()
                  return vim.tbl_map(function(lnum)
                    return vim.fn.diff_hlID(lnum, 1) ~= 0
                  end, { 1, 2, 3 })
                end)
              end
            end
            return result
          end)
        )
      end)
    end
  end)

  it('preserves working buffers and restores their mappings when the panel closes', function()
    helpers.write_to_file(helpers.test_file, { 'disk' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })
    helpers.edit(helpers.scratch .. '/z.txt')
    helpers.wait_for_attach()
    local untracked = api.nvim_get_current_buf()
    local untracked_maps = api.nvim_buf_get_keymap(untracked, 'n')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(source, 0, -1, false, { 'unsaved' })

    -- Wait for the hidden buffer's update to be deferred before previewing it (#1611).
    api.nvim_buf_set_lines(untracked, 0, -1, false, { 'untracked', 'another line' })
    helpers.expectf(function()
      eq(true, exec_lua('return require("gitsigns.cache").cache[...].update_on_view', untracked))
    end)

    exec_lua(function()
      vim.keymap.set('n', ']f', function()
        _G.original_mapping = true
      end, { buffer = true, desc = 'Original mapping' })
    end)

    open_diff()
    eq({ { 'original' }, { 'unsaved' } }, diff_state())

    -- Recreate the file window while previewing the hidden buffer (#1611).
    local wins = api.nvim_tabpage_list_wins(0)
    api.nvim_win_close(wins[#wins], false)
    select_file('z.txt', '<S-CR>')

    -- The preview must refresh the diff without installing file-window mappings.
    expect_diff({ '' }, { 'untracked', 'another line' })
    eq(untracked_maps, api.nvim_buf_get_keymap(untracked, 'n'))
    helpers.expectf(function()
      eq(2, exec_lua('return require("gitsigns").get_hunks(...)[1].added.count', untracked))
    end)

    -- Shift-Enter must fire BufEnter only once when switching files.
    exec_lua(function(buf)
      vim.g.buf_enters = 0
      vim.api.nvim_create_autocmd('BufEnter', { buffer = buf, command = 'let g:buf_enters += 1' })
    end, source)
    select_file('dummy.txt')

    helpers.expectf(function()
      eq(source, api.nvim_get_current_buf())
    end)
    eq(1, exec_lua('return vim.g.buf_enters'))

    helpers.feed(']f')
    expect_diff({ '' }, { 'untracked', 'another line' })
    eq(untracked, api.nvim_get_current_buf())
    api.nvim_buf_set_lines(untracked, 0, -1, false, { 'edited' })
    helpers.feed('[f')
    expect_diff({ 'original' }, { 'unsaved' })
    select_file('dummy.txt', 'q')
    eq(source, api.nvim_get_current_buf())
    eq({ 'unsaved' }, api.nvim_buf_get_lines(source, 0, -1, false))
    eq({ 'edited' }, api.nvim_buf_get_lines(untracked, 0, -1, false))
    eq(true, exec_lua('return vim.bo.modified'))
    eq(false, exec_lua('return vim.wo.diff'))
    eq('Original mapping', exec_lua("return vim.fn.maparg(']f', 'n', false, true).desc"))
    eq(untracked_maps, api.nvim_buf_get_keymap(untracked, 'n'))
    helpers.feed(']f')
    eq(true, exec_lua('return _G.original_mapping'))
  end)

  it('decodes revision contents like working files', function()
    exec_lua("vim.o.fileencodings = 'ucs-bom,utf-8,latin1'")
    helpers.write_to_file(helpers.test_file, { 'caf\233', 'before', 'end' })
    git('add', '.')
    git('commit', '-m', 'Add Latin-1 text')
    helpers.write_to_file(helpers.test_file, { 'caf\233', 'after', 'end' })

    for _, revision in ipairs({ false, 'HEAD~1' }) do
      if revision then
        git('add', '.')
        git('commit', '-m', 'Change Latin-1 text')
        git('rm', 'dummy.txt')
        git('commit', '-m', 'Remove from the working tree')
      end
      if revision then
        open_commit(revision)
      else
        open_diff()
      end
      eq({ { 'café', 'before', 'end' }, { 'café', 'after', 'end' } }, diff_state())
      helpers.feed('q')
    end
  end)

  it('preserves mappings outside the diff windows while a panel is open', function()
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'untracked' })
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source_win = api.nvim_get_current_win()
    exec_lua(function()
      _G.mapping_calls = {}
      _G.RecordMapping = function(kind)
        table.insert(_G.mapping_calls, { kind, vim.v.count1, vim.v.register })
      end
      vim.keymap.set('n', ']f', function()
        _G.RecordMapping('local')
      end, { buffer = true })
      vim.keymap.set('n', '[f', 'RecordMapping()', { expr = true, remap = true })
      vim.cmd([[
        function! RecordMapping()
          call v:lua.RecordMapping('global')
          return 'gZ'
        endfunction
        nnoremap gZ <Cmd>let g:remapped = v:count1<CR>
      ]])
    end)
    open_diff()
    local panel_win = api.nvim_get_current_win()
    select_file('dummy.txt')
    local diff_win = api.nvim_get_current_win()

    api.nvim_set_current_win(source_win)
    helpers.feed('"a3]f"b2[f')
    eq({ { 'local', 3, 'a' }, { 'global', 2, 'b' } }, exec_lua('return _G.mapping_calls'))
    eq(2, exec_lua('return vim.g.remapped'))

    api.nvim_set_current_win(diff_win)
    api.nvim_command('split')
    helpers.feed('4]f')
    eq({ 'local', 4, '"' }, exec_lua('return _G.mapping_calls[3]'))
    api.nvim_command('close')
    helpers.feed(']f')
    expect_diff({ '' }, { 'untracked' })
    helpers.feed('[f')
    expect_diff({ 'original' }, { 'changed' })
    eq(3, exec_lua('return #_G.mapping_calls'))
    api.nvim_set_current_win(panel_win)
    helpers.feed('q')
    helpers.feed(']f')
    eq({ 'local', 1, '"' }, exec_lua('return _G.mapping_calls[4]'))
  end)

  it('shows staged and untracked files before the first commit', function()
    helpers.chdir_tmp()
    helpers.setup_test_repo({ no_add = true, test_file_text = { 'staged' } })
    git('add', 'dummy.txt')
    helpers.write_to_file(helpers.test_file, { 'working tree' })
    helpers.write_to_file(helpers.scratch .. '/new.txt', { 'untracked' })
    api.nvim_set_current_dir(helpers.scratch)
    open_diff()
    local panel = api.nvim_get_current_buf()
    eq({ 'Unstaged', ' M dummy.txt', ' ? new.txt', '', 'Staged', ' A dummy.txt' }, panel_rows(0))
    eq({ '+1 -1', '+1', '+1' }, diffstat())
    expect_diff({ 'staged' }, { 'working tree' })
    select_file('dummy.txt', nil, 'Staged')
    expect_diff({ '' }, { 'working tree' })
    select_file('new.txt')
    expect_diff({ '' }, { 'untracked' })
    for _, action in ipairs({
      { 's', ' A new.txt', { 'dummy.txt', 'new.txt' } },
      { 'u', ' ? new.txt', { 'dummy.txt' } },
    }) do
      select_file('new.txt', action[1])
      helpers.expectf(function()
        eq(true, vim.tbl_contains(panel_rows(panel), action[2]))
      end)
      eq(action[3], git_output('ls-files'))
    end
  end)

  it('shows and refreshes an untracked repository as a gitlink', function()
    helpers.mkdir(helpers.scratch .. '/nested')
    git('-C', 'nested', 'init', '-q')
    git('-C', 'nested', 'config', 'user.name', 'Test')
    git('-C', 'nested', 'config', 'user.email', 'test@example.com')
    helpers.write_to_file(helpers.scratch .. '/nested/file.txt', { 'nested' })
    git('-C', 'nested', 'add', '.')
    git('-C', 'nested', 'commit', '-qm', 'Nested commit')
    local oid = assert(git_output('-C', 'nested', 'rev-parse', 'HEAD')[1])

    open_diff()
    eq({ 'Unstaged', ' ? nested' }, panel_rows(0))
    eq({ '+1' }, diffstat())
    eq({ { '' }, { 'Subproject commit ' .. oid } }, diff_state())

    select_file('nested')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.wo.diff'))
    end)
    local buf = api.nvim_get_current_buf()

    -- Reopening the gitlink reads its current HEAD into the retained buffer.
    git('-C', 'nested', 'commit', '--allow-empty', '-qm', 'Next nested commit')
    oid = assert(git_output('-C', 'nested', 'rev-parse', 'HEAD')[1])
    select_file('nested')
    expect_diff({ '' }, { 'Subproject commit ' .. oid })
    eq(buf, api.nvim_get_current_buf())
  end)

  it('compares the targets of working-tree symlinks', function()
    if helpers.fn.has('win32') == 1 then
      helpers.pending('requires symlink support')
    end
    helpers.setup_gitsigns(watcher_config)
    local uv = vim.uv
    local path = helpers.scratch .. '/link'
    assert(uv.fs_symlink('dummy.txt', path))
    git('add', 'link')
    git('commit', '-m', 'Add a symlink')
    assert(uv.fs_unlink(path))
    assert(uv.fs_symlink('missing.txt', path))
    assert(uv.fs_symlink('dummy.txt', helpers.scratch .. '/new-link'))
    open_diff()
    local panel = api.nvim_get_current_buf()
    eq({ 'Unstaged', ' M link', ' ? new-link' }, panel_rows(0))
    eq({ '+1 -1', '+1' }, diffstat())
    eq({ { 'dummy.txt' }, { 'missing.txt' } }, diff_state())

    -- Another file's index change should refresh the visible link target.
    assert(uv.fs_unlink(path))
    assert(uv.fs_symlink('latest.txt', path))
    helpers.write_to_file(helpers.test_file, { 'changed' })
    git('add', 'dummy.txt')
    expect_diff({ 'dummy.txt' }, { 'latest.txt' })

    select_file('new-link')
    expect_diff({ '' }, { 'dummy.txt' })

    -- A staging refresh must not leave the old symlink target cached on revisit.
    assert(uv.fs_unlink(path))
    assert(uv.fs_symlink('staged-target.txt', path))
    select_file('link', 's', 'Unstaged')
    helpers.expectf(function()
      eq({ 'Unstaged', ' ? new-link', '', 'Staged', ' M dummy.txt', ' M link' }, panel_rows(panel))
    end)

    select_file('link', nil, 'Staged')
    expect_diff({ 'dummy.txt' }, { 'staged-target.txt' })

    -- Git still reports a symlink when the checkout uses a regular file.
    git('config', 'core.symlinks', 'false')
    assert(uv.fs_unlink(path))
    helpers.write_to_file(path, { 'regular file' })
    git('reset', '-q', '--', 'dummy.txt')
    expect_diff({ 'dummy.txt' }, { 'regular file' })
  end)

  it('compares a commit with its first parent in unified mode', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    git('commit', '-am', 'Change the file')
    helpers.write_to_file(helpers.test_file, { 'working tree' })

    open_diff_command('--commit --diff=unified')
    select_file('dummy.txt')
    helpers.expectf(function()
      eq(2, #api.nvim_tabpage_list_wins(0))
      eq({ 'committed' }, api.nvim_buf_get_lines(0, 0, -1, false))
      eq({ 'original' }, unified_removed())
    end)
    eq(false, exec_lua('return vim.bo.modifiable'))
  end)

  it('reuses the startup window for a root commit and closes cleanly', function()
    local source_win = api.nvim_get_current_win()
    local source_tab = api.nvim_get_current_tabpage()
    open_commit()
    eq({ source_tab }, api.nvim_list_tabpages())
    eq(3, #api.nvim_tabpage_list_wins(0))
    eq(true, exec_lua('return vim.wo[...].diff', source_win))
    eq({ { '' }, { 'original' } }, diff_state())
    local bufs =
      exec_lua('return vim.tbl_map(vim.api.nvim_win_get_buf, vim.api.nvim_tabpage_list_wins(0))')
    helpers.feed('q')
    eq(1, #api.nvim_list_tabpages())
    eq('', api.nvim_buf_get_name(0))
    eq({ '' }, api.nvim_buf_get_lines(0, 0, -1, false))
    eq(false, exec_lua('return vim.wo.winfixbuf'))
    eq(1, #api.nvim_tabpage_list_wins(0))
    helpers.expectf(function()
      for _, buf in ipairs(bufs) do
        eq(false, api.nvim_buf_is_valid(buf))
      end
    end)
  end)

  it('reuses the startup window beneath floating UI', function()
    for _, focusable in ipairs({ true, false }) do
      local source_win = api.nvim_get_current_win()
      local source_tab = api.nvim_get_current_tabpage()
      local float = exec_lua(function(focus)
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Startup UI' })
        vim.bo[buf].bufhidden = 'wipe'
        return vim.api.nvim_open_win(buf, false, {
          relative = 'editor',
          row = 0,
          col = 0,
          width = 20,
          height = 1,
          focusable = focus,
        })
      end, focusable)
      open_commit('HEAD')
      eq({ source_tab }, api.nvim_list_tabpages())
      eq(true, exec_lua('return vim.wo[...].diff', source_win))
      eq(true, api.nvim_win_is_valid(float))
      eq({ 'Startup UI' }, api.nvim_buf_get_lines(api.nvim_win_get_buf(float), 0, -1, false))
      helpers.feed('q')
    end
  end)

  it('preserves an unnamed draft in its own tab', function()
    local source = api.nvim_get_current_buf()
    local source_win = api.nvim_get_current_win()
    api.nvim_buf_set_lines(source, 0, -1, false, { 'unsaved draft' })
    open_commit('HEAD')
    eq(2, #api.nvim_list_tabpages())
    eq(source, api.nvim_win_get_buf(source_win))
    eq({ 'unsaved draft' }, api.nvim_buf_get_lines(source, 0, -1, false))
    helpers.feed('q')
    eq(source_win, api.nvim_get_current_win())
    eq(true, exec_lua('return vim.bo.modified'))
  end)

  it('preserves existing splits when the current buffer is unnamed', function()
    api.nvim_command('vsplit')
    local source_tab = api.nvim_get_current_tabpage()
    local wins = api.nvim_tabpage_list_wins(source_tab)
    open_commit('HEAD')
    eq(2, #api.nvim_list_tabpages())
    eq(wins, api.nvim_tabpage_list_wins(source_tab))
    helpers.feed('q')
    eq(source_tab, api.nvim_get_current_tabpage())
    eq(wins, api.nvim_tabpage_list_wins(0))
  end)

  it('switches between added, deleted, and renamed historical files', function()
    helpers.write_to_file(helpers.scratch .. '/deleted.txt', { 'deleted' })
    git('add', '.')
    git('commit', '-m', 'Add a file to delete')
    git('mv', helpers.test_file, 'renamed.txt')
    git('rm', 'deleted.txt')
    helpers.write_to_file(helpers.scratch .. '/added.txt', { 'added' })
    git('add', '.')
    git('commit', '-m', 'Rename, add and delete')
    git('rm', 'renamed.txt', 'added.txt')
    git('commit', '-m', 'Remove historical paths from the checkout')

    open_commit('HEAD~1')
    local wins = api.nvim_tabpage_list_wins(0)
    eq({ { '' }, { 'added' } }, diff_state())
    select_file('deleted.txt')
    expect_diff({ 'deleted' }, { '' })
    select_file('renamed.txt')
    expect_diff({ 'original' }, { 'original' })
    eq(wins, api.nvim_tabpage_list_wins(0))

    select_file('renamed.txt', 'O')
    helpers.expectf(function()
      eq(2, #api.nvim_list_tabpages())
    end)
    eq({ 'original' }, api.nvim_buf_get_lines(0, 0, -1, false))
    eq(true, api.nvim_buf_get_name(0):match(':dummy.txt$') ~= nil)
  end)

  it('preserves unsaved work and uses the attached repository outside cwd', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    git('add', '.')
    git('commit', '-m', 'Change the file')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(source, 0, -1, false, { 'unsaved' })
    helpers.chdir_tmp()
    api.nvim_command('Gitsigns diff --commit HEAD')
    expect_diff({ 'original' }, { 'committed' })
    helpers.feed('q')
    eq(source, api.nvim_get_current_buf())
    eq({ 'unsaved' }, api.nvim_buf_get_lines(source, 0, -1, false))
    eq(true, exec_lua('return vim.bo.modified'))
    eq(false, exec_lua('return vim.wo.diff'))
  end)

  it('wraps the summary above a nonselectable separator', function()
    local summary = 'Keep the commit summary readable when the file panel is narrow'
    git('commit', '--allow-empty', '-m', summary)
    open_commit()
    local panel = api.nvim_get_current_win()
    for _, case in ipairs({ { 36, 2 }, { 20, 4 } }) do
      api.nvim_win_set_width(panel, case[1])
      helpers.expectf(function()
        eq(case[2], api.nvim_win_text_height(panel, { start_row = 1, end_row = 1 }).all)
        eq(1, api.nvim_win_text_height(panel, { start_row = 2, end_row = 2 }).fill)
      end)
    end
    helpers.feed('2j')
    eq({ 3, 0 }, api.nvim_win_get_cursor(panel))
    select_line('^' .. vim.pesc(summary) .. '$')
    helpers.expectf(function()
      eq('gitcommit', exec_lua('return vim.bo.filetype'))
    end)
  end)

  it('switches between the commit message and file diffs beside the panel', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    local body = { 'Explain the change', '', 'Why this change is needed:', '' }
    for i = 1, 40 do
      body[#body + 1] = 'Detail ' .. i
    end
    git(
      '-c',
      'user.name=Panel Author',
      '-c',
      'user.email=author@example.com',
      'commit',
      '--date=2001-02-03T04:05:06+0130',
      '-am',
      table.concat(body, '\n')
    )
    local sha =
      vim.trim(helpers.fn.system({ 'git', '-C', helpers.scratch, 'rev-parse', '--short', 'HEAD' }))
    local header = sha .. ' Explain the change'

    open_commit('HEAD')
    eq(
      false,
      exec_lua(function()
        local ok = pcall(vim.cmd.enew)
        return ok
      end)
    )
    eq({ sha, 'Explain the change' }, api.nvim_buf_get_lines(0, 0, 2, false))
    eq({ { 'original' }, { 'committed' } }, diff_state())

    local panel = api.nvim_get_current_win()
    local tab = api.nvim_get_current_tabpage()
    local message = vim.list_extend({
      header,
      'Author: Panel Author <author@example.com>',
      'Date:   2001-02-03T04:05:06+01:30',
      '',
    }, body)

    -- Moving the ref must not change which commit the open panel describes.
    git('commit', '--allow-empty', '-m', 'A later commit')
    local message_buf --- @type integer?
    for _, close in ipairs({ false, 'q', ':close<CR>' }) do
      select_line('^' .. vim.pesc(sha) .. '$')
      local win = api.nvim_get_current_win()
      local buf = api.nvim_get_current_buf()
      message_buf = message_buf or buf

      eq(message_buf, buf)
      eq(1, #api.nvim_list_tabpages())
      eq(tab, api.nvim_get_current_tabpage())
      eq(2, #api.nvim_tabpage_list_wins(0))
      eq(true, api.nvim_win_get_position(panel)[2] < api.nvim_win_get_position(win)[2])
      eq('', api.nvim_win_get_config(win).relative)
      eq(true, exec_lua('return vim.bo.buflisted'))
      eq('gitcommit', exec_lua('return vim.bo.filetype'))
      eq(false, exec_lua('return vim.bo.modifiable'))
      eq(message, api.nvim_buf_get_lines(0, 0, -1, false))
      eq({}, diff_state())

      -- Closing the message pane must still allow its buffer to be reused.
      helpers.feed('G')
      eq('Detail 40', api.nvim_get_current_line())
      if close then
        helpers.feed(close)
        eq(false, api.nvim_win_is_valid(win))
        eq(panel, api.nvim_get_current_win())
        eq({ panel }, api.nvim_tabpage_list_wins(0))
      end

      eq({ 1, 0 }, api.nvim_win_get_cursor(panel))
      select_file('dummy.txt')
      expect_diff({ 'original' }, { 'committed' })
      eq(true, api.nvim_buf_is_loaded(buf))
      eq(1, #api.nvim_list_tabpages())
      eq(3, #api.nvim_tabpage_list_wins(0))
    end

    -- The retained message is released when the whole review closes.
    select_file('dummy.txt', 'q')
    helpers.expectf(function()
      eq(false, api.nvim_buf_is_valid(message_buf))
    end)
  end)

  it('opens commit buffers in a split or new tab', function()
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local sha = git_output('rev-parse', 'HEAD')[1]

    exec_lua(function()
      local done = false
      require('gitsigns').show(nil, { open = 'vsplit' }, function(err)
        assert(not err, err)
        done = true
      end)
      assert(vim.wait(5000, function()
        return done
      end))
    end)
    eq(2, #api.nvim_tabpage_list_wins(0))
    eq('git', exec_lua('return vim.bo.filetype'))
    eq('commit ' .. sha, api.nvim_buf_get_lines(0, 0, 1, false)[1])
    api.nvim_command('close')

    api.nvim_command('Gitsigns show HEAD --open=tabnew')
    helpers.expectf(function()
      eq(2, #api.nvim_list_tabpages())
      eq('commit ' .. sha, api.nvim_buf_get_lines(0, 0, 1, false)[1])
    end)
  end)

  it('keeps full commit navigation separate from the panel message', function()
    helpers.setup_gitsigns(vim.tbl_extend('force', helpers.test_config, { _commit_maps = true }))
    helpers.write_to_file(helpers.test_file, { 'changed' })
    git('commit', '-am', 'Change the file')
    local sha = vim.trim(helpers.fn.system({ 'git', '-C', helpers.scratch, 'rev-parse', 'HEAD' }))
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source = api.nvim_get_current_win()
    api.nvim_command('Gitsigns show ' .. sha .. ' --open=vsplit')
    helpers.expectf(function()
      eq('commit ' .. sha, api.nvim_buf_get_lines(0, 0, 1, false)[1])
    end)
    local full_win = api.nvim_get_current_win()
    local full_buf = api.nvim_get_current_buf()
    local full_text = api.nvim_buf_get_lines(full_buf, 0, -1, false)
    eq('git', exec_lua('return vim.bo.filetype'))
    eq(true, vim.tbl_contains(full_text, '+changed'))
    local parent = full_text[3]:match('parent (%x+)')

    api.nvim_set_current_win(source)
    open_commit(sha)
    local header = api.nvim_buf_get_lines(0, 0, 1, false)[1]
    select_line('^' .. vim.pesc(header) .. '$')
    local message_buf = api.nvim_get_current_buf()
    local message_text = api.nvim_buf_get_lines(message_buf, 0, -1, false)
    eq(false, message_buf == full_buf)
    eq('gitcommit', exec_lua('return vim.bo.filetype'))
    eq(false, vim.tbl_contains(message_text, '+changed'))

    api.nvim_set_current_win(full_win)
    helpers.feed('3G<CR>')
    helpers.expectf(function()
      eq('commit ' .. parent, api.nvim_buf_get_lines(0, 0, 1, false)[1])
    end)
    helpers.feed('<C-o>')
    helpers.expectf(function()
      eq(full_text, api.nvim_buf_get_lines(0, 0, -1, false))
    end)
    api.nvim_win_set_cursor(0, { helpers.fn.index(full_text, '+changed') + 1, 0 })
    helpers.feed('<CR>')
    helpers.expectf(function()
      eq({ 'changed' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)
    helpers.wait_for_attach(api.nvim_get_current_buf())
    eq(message_text, api.nvim_buf_get_lines(message_buf, 0, -1, false))
  end)

  it('shows the message of a commit with no changed files', function()
    git('commit', '--allow-empty', '-m', 'An empty commit')
    open_commit('HEAD')
    eq({ 1, 0 }, api.nvim_win_get_cursor(0))
    eq('No changes', api.nvim_buf_get_lines(0, 2, -3, false)[1])
    eq({}, diff_state())
    helpers.feed('<CR>')
    eq('An empty commit', api.nvim_buf_get_lines(0, 4, 5, false)[1])
    helpers.feed('q')
    eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
    helpers.feed('q')
    eq(1, #api.nvim_list_tabpages())
  end)

  it('shows available keys and returns from help without changing the view', function()
    open_commit('HEAD')
    local panel = api.nvim_get_current_win()
    local panel_buf = api.nvim_get_current_buf()
    local cursor = api.nvim_win_get_cursor(panel)
    local wins = api.nvim_tabpage_list_wins(0)
    eq(true, api.nvim_buf_get_lines(panel_buf, -2, -1, false)[1]:find('g? help', 1, true) ~= nil)

    for _, close in ipairs({ '<Esc>', 'q', 'g?' }) do
      helpers.feed('g?')
      helpers.expectf(function()
        eq(
          false,
          panel == api.nvim_get_current_win(),
          api.nvim_exec2('messages', { output = true }).output
        )
      end)
      local help = api.nvim_get_current_win()
      eq(false, panel == help)
      eq(false, api.nvim_win_get_config(help).relative == '')
      local lines = api.nvim_buf_get_lines(0, 0, -1, false)
      local text = table.concat(lines, '\n')
      for _, map in ipairs(api.nvim_buf_get_keymap(panel_buf, 'n')) do
        eq(true, text:find(map.lhs .. ' ', 1, true) ~= nil, 'Missing help for ' .. map.lhs)
      end
      for _, key in ipairs({ ']f / [f', ']c / [c' }) do
        eq(true, text:find(key, 1, true) ~= nil, 'Missing help for ' .. key)
      end
      eq(true, text:find('show commit message', 1, true) ~= nil)
      eq(#lines, api.nvim_win_get_height(help))
      helpers.feed(close)
      eq(false, api.nvim_win_is_valid(help))
      eq(panel, api.nvim_get_current_win())
      eq(cursor, api.nvim_win_get_cursor(panel))
      eq(wins, api.nvim_tabpage_list_wins(0))
      eq({ { '' }, { 'original' } }, diff_state())
    end
  end)

  it('opens a clicked file from another window', function()
    local screen = require('nvim-test.screen').new(110, 24)
    screen:attach()
    finally(function()
      screen:detach()
    end)

    exec_lua("vim.o.mouse = 'a'; vim.o.mousetime = 0")
    helpers.write_to_file(helpers.test_file, { 'changed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'new' })

    open_diff()
    local panel = api.nvim_get_current_win()
    select_file('dummy.txt')

    -- Click the panel while a diff window has focus, including both mouse events.
    api.nvim_command('redraw')
    local pos = helpers.fn.screenpos(panel, 4, 1)
    api.nvim_input_mouse('left', 'press', '', 0, pos.row - 1, pos.col - 1)
    api.nvim_input_mouse('left', 'release', '', 0, pos.row - 1, pos.col - 1)

    expect_diff({ '' }, { 'new' })
    eq(true, exec_lua('return vim.wo.diff'))
  end)

  it('opens a diff with Shift-Enter without moving the panel cursor', function()
    helpers.write_to_file(helpers.test_file, { 'committed' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'z' })
    git('add', '.')
    git('commit', '-m', 'Change two files')
    open_commit('HEAD')
    eq({ { 'original' }, { 'committed' } }, diff_state())

    select_file('z.txt', '$')
    local panel = api.nvim_get_current_win()
    local cursor = api.nvim_win_get_cursor(panel)

    -- Shift-Enter must not enter the file window, even briefly (#1611).
    exec_lua([[
      vim.g.win_enters = 0
      vim.api.nvim_create_autocmd('WinEnter', { command = 'let g:win_enters += 1' })
    ]])
    helpers.feed('<S-CR>')

    expect_diff({ '' }, { 'z' })
    eq(panel, api.nvim_get_current_win())
    eq(cursor, api.nvim_win_get_cursor(panel))
    eq(0, exec_lua('return vim.g.win_enters'))

    helpers.feed('<CR>')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.wo.diff'))
    end)
    eq(false, panel == api.nvim_get_current_win())
  end)

  it('recreates closed diff windows without taking focus on Shift-Enter', function()
    helpers.write_to_file(helpers.scratch .. '/a.txt', { 'a' })
    helpers.write_to_file(helpers.scratch .. '/b.txt', { 'b' })
    open_diff()

    local panel = api.nvim_get_current_win()
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
      if win ~= panel then
        api.nvim_win_close(win, false)
      end
    end

    select_file('b.txt', '$')
    local cursor = api.nvim_win_get_cursor(panel)

    -- Recreate closed file windows without taking focus (#1611).
    exec_lua([[
      vim.g.win_enters = 0
      vim.api.nvim_create_autocmd('WinEnter', { command = 'let g:win_enters += 1' })
    ]])
    helpers.feed('<S-CR>')

    expect_diff({ '' }, { 'b' })
    eq(panel, api.nvim_get_current_win())
    eq(cursor, api.nvim_win_get_cursor(panel))
    eq(0, exec_lua('return vim.g.win_enters'))
  end)

  for _, diff in ipairs({ 'split', 'none' }) do
    it('navigates files from the panel with winfixbuf: diff=' .. diff, function()
      for _, name in ipairs({ 'a', 'b', 'c' }) do
        helpers.write_to_file(helpers.scratch .. '/' .. name .. '.txt', { name })
      end
      open_diff(nil, nil, { diff = diff })
      local panel, panel_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
      select_file('a.txt')
      local right = api.nvim_get_current_win()
      api.nvim_set_current_win(panel_win)

      for _, case in ipairs({
        { ']f', 'b' },
        { '2]f', 'c' },
        { ']f', 'c' },
        { '[f', 'b' },
        { '2[f', 'a' },
        { '[f', 'a' },
      }) do
        helpers.feed(case[1])
        helpers.expectf(function()
          eq({ case[2] }, api.nvim_buf_get_lines(api.nvim_win_get_buf(right), 0, -1, false))
          eq(panel_win, api.nvim_get_current_win())
          eq(panel, api.nvim_get_current_buf())
          eq(true, exec_lua('return vim.wo.winfixbuf'))
        end)
      end
    end)
  end

  it('navigates files from either diff buffer and reveals folded entries', function()
    helpers.write_to_file(helpers.scratch .. '/src/a.txt', { 'a' })
    helpers.write_to_file(helpers.scratch .. '/src/nested/b.txt', { 'b' })
    helpers.write_to_file(helpers.scratch .. '/z.txt', { 'z' })
    git('add', '.')
    git('commit', '-m', 'Add nested files')
    open_commit('HEAD')
    local panel = api.nvim_get_current_win()
    --- Read highlighted filename text, independently of the cursor.
    --- @return string[]
    local function selected()
      return exec_lua(function(win)
        local buf = vim.api.nvim_win_get_buf(win)
        local lines = {}
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
          if mark[4].hl_group == 'QuickFixLine' then
            local line = vim.api.nvim_buf_get_lines(buf, mark[2], mark[2] + 1, false)[1]
            lines[#lines + 1] = line:sub(mark[3] + 1, mark[4].end_col)
          end
        end
        return lines
      end, panel)
    end
    eq({ 'b.txt' }, selected())
    select_line('^ src/$', 'zM')
    select_line('^ src/$')
    select_file('a.txt')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.wo.diff'))
    end)
    local right = api.nvim_get_current_win()
    local left = helpers.fn.win_getid(helpers.fn.winnr('h'))
    -- Browsing the panel must not change where navigation starts in the diff.
    select_file('z.txt', '0')
    eq({ 'a.txt' }, selected())

    -- Plugins may ignore window events while BufEnter still enables navigation.
    exec_lua("vim.o.eventignore = 'WinEnter,WinLeave'")
    api.nvim_set_current_win(right)
    helpers.feed('[f')

    expect_diff({ '' }, { 'b' })
    eq({ 'b.txt' }, selected())
    eq(right, api.nvim_get_current_win())
    eq({ 5, 0 }, api.nvim_win_get_cursor(panel))
    eq(
      -1,
      exec_lua(function(win)
        return vim.api.nvim_win_call(win, function()
          return vim.fn.foldclosed(5)
        end)
      end, panel)
    )

    exec_lua("vim.o.eventignore = ''")
    api.nvim_set_current_win(left)
    helpers.feed('2]f')
    expect_diff({ '' }, { 'z' })
    eq({ 'z.txt' }, selected())
    eq(left, api.nvim_get_current_win())
    helpers.feed(']f')
    eq({ { '' }, { 'z' } }, diff_state())
    helpers.feed('2[f')
    expect_diff({ '' }, { 'b' })
    eq({ 'b.txt' }, selected())
    eq(left, api.nvim_get_current_win())
    helpers.feed('[f')
    eq({ { '' }, { 'b' } }, diff_state())
    select_file('z.txt', '<S-CR>')
    expect_diff({ '' }, { 'z' })
    eq({ 'z.txt' }, selected())
    helpers.feed('gg<CR>')
    eq({}, selected())
  end)

  it('uses the current panel when revision buffers are shared between tabs', function()
    helpers.write_to_file(helpers.scratch .. '/a.txt', { 'a' })
    helpers.write_to_file(helpers.scratch .. '/b.txt', { 'b' })
    git('add', '.')
    git('commit', '-m', 'Add two files')
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    local source_tab = api.nvim_get_current_tabpage()
    open_commit('HEAD')
    local first_tab = api.nvim_get_current_tabpage()
    select_file('a.txt')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.wo.diff'))
    end)
    local first_win = api.nvim_get_current_win()
    local shared_buf = api.nvim_get_current_buf()

    api.nvim_set_current_tabpage(source_tab)
    open_commit('HEAD')
    local second_tab = api.nvim_get_current_tabpage()
    select_file('a.txt')
    helpers.expectf(function()
      eq(true, exec_lua('return vim.wo.diff'))
    end)
    local second_win = api.nvim_get_current_win()
    eq(shared_buf, api.nvim_get_current_buf())

    api.nvim_set_current_win(first_win)
    helpers.feed(']f')
    expect_diff({ '' }, { 'b' })
    eq(first_tab, api.nvim_get_current_tabpage())
    eq(shared_buf, api.nvim_win_get_buf(second_win))

    api.nvim_set_current_win(second_win)
    helpers.feed(']f')
    expect_diff({ '' }, { 'b' })
    eq(second_tab, api.nvim_get_current_tabpage())
    select_file('b.txt', 'q')
    api.nvim_set_current_win(first_win)
    helpers.feed('[f')
    expect_diff({ '' }, { 'a' })
    eq(first_win, api.nvim_get_current_win())
  end)

  it('lists directories first and folds nested and leading-space names with icons', function()
    exec_lua(function()
      package.preload['nvim-web-devicons'] = function()
        return {
          get_icon = function(name)
            assert(not name:find('/'), 'Expected a filename, not a path')
            return '', 'DevIconDefault'
          end,
        }
      end
    end)
    helpers.write_to_file(helpers.scratch .. '/  src/  a.txt', { 'a' })
    helpers.write_to_file(helpers.scratch .. '/  src/ nested/  b.txt', { 'b' })
    helpers.write_to_file(helpers.scratch .. '/  src/z.txt', { 'z' })
    helpers.write_to_file(helpers.scratch .. '/tests/t.txt', { 'test' })
    helpers.write_to_file(helpers.scratch .. '/aaa.txt', { 'root' })
    helpers.write_to_file(helpers.scratch .. '/top.txt', { 'top' })
    git('add', '.')
    git('commit', '-m', 'Add nested files')
    open_commit('HEAD')
    eq({
      ' \\  src/',
      '   \\ nested/',
      '     A   b.txt',
      '   A   a.txt',
      '   A z.txt',
      ' tests/',
      '   A t.txt',
      ' A aaa.txt',
      ' A top.txt',
    }, api.nvim_buf_get_lines(0, 2, -3, false))
    eq(
      { DevIconDefault = 6, Directory = 3 },
      exec_lua(function()
        local counts = {}
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
          local opts = mark[4]
          if opts.virt_text_pos == 'inline' then
            local icon, hl = unpack(opts.virt_text[1])
            assert(icon == (hl == 'Directory' and ' ' or ' '))
            counts[hl] = (counts[hl] or 0) + 1
          end
        end
        return counts
      end)
    )
    eq({ { '' }, { 'b' } }, diff_state())
    eq(-1, exec_lua('return vim.fn.foldclosed(3)'))

    select_line('^   \\ nested/$')
    eq({ 4, 5 }, exec_lua('return { vim.fn.foldclosed(5), vim.fn.foldclosedend(4) }'))
    select_line('^ \\  src/$')
    eq(7, exec_lua('return vim.fn.foldclosedend(3)'))
    eq(-1, exec_lua('return vim.fn.foldclosed(8)'))
    eq({ { '' }, { 'b' } }, diff_state())

    select_file('top.txt')
    expect_diff({ '' }, { 'top' })
    select_line('^ \\  src/$')
    eq(4, exec_lua('return vim.fn.foldclosed(4)'))
    select_line('^   \\ nested/$')
    select_file('  b.txt')
    expect_diff({ '' }, { 'b' })

    select_line('^ \\  src/$', 'zM')
    eq(
      { 7, 9, -1 },
      exec_lua('return { vim.fn.foldclosedend(3), vim.fn.foldclosedend(8), vim.fn.foldclosed(10) }')
    )
    helpers.feed('zR')
    eq(-1, exec_lua('return vim.fn.foldclosed(6)'))
  end)

  it('groups a rename under its destination and opens its original path', function()
    helpers.mkdir(helpers.scratch .. '/old')
    git('mv', helpers.test_file, 'old/original.txt')
    git('commit', '-m', 'Move into a directory')
    helpers.mkdir(helpers.scratch .. '/new')
    git('mv', 'old/original.txt', 'new/renamed.txt')
    git('commit', '-m', 'Rename across directories')
    open_commit('HEAD')
    eq({ ' new/', '   R old/original.txt -> renamed.txt' }, api.nvim_buf_get_lines(0, 2, -3, false))
    select_file('renamed.txt', 'O')
    helpers.expectf(function()
      eq(2, #api.nvim_list_tabpages())
    end)
    eq({ 'original' }, api.nvim_buf_get_lines(0, 0, -1, false))
    eq(true, api.nvim_buf_get_name(0):match(':old/original.txt$') ~= nil)
  end)

  it('opens commit diffs and full commits from the blame panel', function()
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
    helpers.chdir_tmp()
    exec_lua(function()
      require('gitsigns.async').run(require('gitsigns.actions.blame').blame):wait(5000)
    end)
    local blame = api.nvim_get_current_win()
    helpers.feed('D')
    helpers.expectf(function()
      eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
      eq({ { '' }, { 'original' } }, diff_state())
    end)
    helpers.feed('q')
    api.nvim_set_current_win(blame)
    helpers.feed('e')
    helpers.expectf(function()
      eq('git', exec_lua('return vim.bo.filetype'))
      eq(true, vim.tbl_contains(api.nvim_buf_get_lines(0, 0, -1, false), '+original'))
    end)
  end)

  it('cleans up when the panel closes during a file read', function()
    helpers.write_to_file(helpers.scratch .. '/a.txt', { 'a' })
    helpers.write_to_file(helpers.scratch .. '/b.txt', { 'b' })
    git('add', '.')
    git('commit', '-m', 'Add two files')
    open_commit('HEAD')
    exec_lua(function()
      local Repo = require('gitsigns.git.repo')
      local read = Repo.get_blob_text
      Repo.get_blob_text = function(self, object, encoding)
        Repo.get_blob_text = read
        require('gitsigns.async').await(1, function(resume)
          _G.resume_read = resume
        end)
        return read(self, object, encoding)
      end
    end)
    select_file('b.txt')
    helpers.expectf(function()
      eq(true, exec_lua('return _G.resume_read ~= nil'))
    end)
    select_file('b.txt', 'q')
    eq(1, #api.nvim_list_tabpages())
    exec_lua('_G.resume_read()')
    helpers.expectf(function()
      eq(
        false,
        exec_lua(function()
          for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_get_name(buf):match('^gitsigns') then
              return true
            end
          end
          return false
        end)
      )
    end)
    eq(1, #api.nvim_list_tabpages())
  end)

  it('distinguishes endpoint comparisons from merge-base comparisons', function()
    git('checkout', '-b', 'topic')
    helpers.write_to_file(helpers.test_file, { 'topic' })
    git('add', '.')
    git('commit', '-m', 'Topic change')
    git('checkout', 'main')
    helpers.write_to_file(helpers.test_file, { 'main' })
    git('add', '.')
    git('commit', '-m', 'Main change')
    open_diff('main..topic')
    eq({ { 'main' }, { 'topic' } }, diff_state())
    helpers.feed('q')
    open_diff('main...topic')
    eq({ { 'original' }, { 'topic' } }, diff_state())
  end)

  it('rejects unsupported diff modes without opening the panel', function()
    for _, case in ipairs({
      { 'invalid', 'Invalid diff mode: invalid (expected none, split, or unified)' },
    }) do
      api.nvim_command('Gitsigns diff --diff=' .. case[1])
      helpers.expectf(function()
        local messages = api.nvim_exec2('messages', { output = true }).output
        eq(true, messages:find(case[2], 1, true) ~= nil)
      end)
      eq(1, #api.nvim_list_wins())
      eq('', exec_lua('return vim.bo.filetype'))
    end
  end)

  it('handles clean worktrees, empty ranges, and invalid revisions', function()
    open_diff()
    eq('Diff: working tree', api.nvim_buf_get_lines(0, 0, 1, false)[1])
    eq('No changes', api.nvim_get_current_line())
    eq({}, diff_state())
    helpers.feed('gg<CR>')
    eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
    helpers.feed('q')
    open_diff('HEAD..HEAD')
    eq('Diff: HEAD..HEAD', api.nvim_buf_get_lines(0, 0, 1, false)[1])
    eq('No changes', api.nvim_get_current_line())
    eq({}, diff_state())
    helpers.feed('gg<CR>')
    eq('gitsigns-diff', exec_lua('return vim.bo.filetype'))
    helpers.feed('q')
    eq(1, #api.nvim_list_tabpages())
    exec_lua(function()
      require('gitsigns.async').run(require('gitsigns.actions.diff'), 'does-not-exist'):wait(5000)
    end)
    eq(1, #api.nvim_list_tabpages())
    eq(
      true,
      api.nvim_exec2('messages', { output = true }).output:find('Needed a single revision', 1, true)
        ~= nil
    )
  end)
end)
