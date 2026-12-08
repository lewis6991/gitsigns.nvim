local helpers = require('test.gs_helpers')

local check = helpers.check
local clear = helpers.clear
local edit = helpers.edit
local enable_lua_treesitter_on_filetype = helpers.enable_lua_treesitter_on_filetype
local eq = helpers.eq
local exec_lua = helpers.exec_lua
local expectf = helpers.expectf
local feed = helpers.feed
local git = helpers.git
local require_source_hls = helpers.require_source_hls
local setup_gitsigns = helpers.setup_gitsigns
local setup_test_repo = helpers.setup_test_repo
local test_config = helpers.test_config
local wait_for_attach = helpers.wait_for_attach
local write_to_file = helpers.write_to_file
local scratch --- @type string
local test_file --- @type string

helpers.env()

local function open_blame_panel()
  eq(
    'gitsigns-blame',
    exec_lua(function()
      local async = require('gitsigns.async')
      async.run(require('gitsigns.actions.blame').blame):wait(5000)
      return vim.bo.filetype
    end)
  )
end

local function get_blame_panel_state()
  return exec_lua(function()
    local bufnr = vim.api.nvim_get_current_buf()
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local ns = assert(vim.api.nvim_get_namespaces().gitsigns_blame_win)
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
    local row_hls = {} --- @type table<integer, string[]>
    local line_widths = {} --- @type integer[]

    for _, mark in ipairs(marks) do
      local row = mark[2] + 1
      local details = assert(mark[4])
      if details.virt_text_win_col == nil and type(details.hl_group) == 'string' then
        row_hls[row] = row_hls[row] or {}
        row_hls[row][#row_hls[row] + 1] = details.hl_group
      end
    end

    for i, line in ipairs(lines) do
      line_widths[i] = vim.fn.strdisplaywidth(line)
    end

    return {
      date = os.date('%Y-%m-%d'),
      line_widths = line_widths,
      lines = lines,
      row_hls = row_hls,
      win_width = vim.api.nvim_win_get_width(0),
      year = os.date('%Y'),
    }
  end)
end

local function has_hl(row_hls, row, name)
  for _, hl in ipairs(row_hls[row] or {}) do
    if hl == name then
      return true
    end
  end
  return false
end

local function has_hl_match(row_hls, row, pattern)
  for _, hl in ipairs(row_hls[row] or {}) do
    if hl:match(pattern) then
      return true
    end
  end
  return false
end

describe('blame', function()
  before_each(function()
    clear()
    scratch = helpers.scratch
    test_file = helpers.test_file
    helpers.chdir_tmp()
    helpers.setup_path()
  end)

  it('displays a literal % in the blame window title', function()
    setup_gitsigns(test_config)
    setup_test_repo()
    helpers.api.nvim_set_current_dir(scratch)
    local name = 'report%l.txt'
    local file = scratch .. '/' .. name
    write_to_file(file, { 'one' })
    git('add', file)
    git('commit', '-m', 'Add report')
    edit(file)
    wait_for_attach()

    exec_lua(function()
      vim.wo.winbar = 'Source'
      vim.api.nvim_create_autocmd('FileType', {
        pattern = 'gitsigns-blame',
        callback = function()
          vim.wo.winbar = ''
        end,
      })
    end)
    open_blame_panel()

    eq(
      name,
      exec_lua(function()
        return vim.api.nvim_eval_statusline(vim.wo.winbar, { use_winbar = true }).str
      end)
    )
  end)

  it('stops blame when comparison loading times out and recovers when it completes', function()
    setup_gitsigns(test_config)
    setup_test_repo({ test_file_text = { 'one', 'two' } })
    edit(test_file)
    wait_for_attach()

    exec_lua(function()
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      local get_compare_text = bcache.git_obj.get_compare_text

      -- Hold one comparison read until the test releases it.
      bcache.git_obj.get_compare_text = function(self, ...)
        self.get_compare_text = get_compare_text
        require('gitsigns.async').await(1, function(cb)
          _G.complete_comparison = cb
        end)
        return get_compare_text(self, ...)
      end

      _G.blame_messages = {}
      vim.notify = function(msg)
        table.insert(_G.blame_messages, msg)
      end
    end)

    helpers.api.nvim_command('Gitsigns refresh')
    expectf(function()
      eq(true, exec_lua('return _G.complete_comparison ~= nil'))
    end)

    helpers.api.nvim_command('Gitsigns blame')
    expectf(function()
      eq({ 'Timed out waiting for hunks' }, exec_lua('return _G.blame_messages'))
    end)
    eq(false, exec_lua("return vim.bo.filetype == 'gitsigns-blame'"))

    exec_lua('_G.complete_comparison()')
    check({ signs = {} })
    open_blame_panel()
  end)

  it('stops blame if the buffer is detached while waiting for hunks', function()
    setup_gitsigns(test_config)
    setup_test_repo({ test_file_text = { 'one', 'two' } })
    edit(test_file)
    wait_for_attach()

    local result = exec_lua(function()
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])

      -- Discard hunks so blame must wait, then detach with the request pending.
      bcache:invalidate()

      local request = require('gitsigns.async').run(function()
        return bcache:get_blame(1)
      end)
      require('gitsigns').detach()

      local info, err = request:wait(5000)
      return { available = info ~= nil, err = err }
    end)

    eq({ available = false, err = 'Buffer is no longer attached' }, result)
  end)

  it('replaces pending current-line blame when its options change', function()
    setup_gitsigns(test_config)
    setup_test_repo()
    edit(test_file)
    wait_for_attach()

    local positions = exec_lua(function()
      local async = require('gitsigns.async')
      local config = require('gitsigns.config').config
      local api = vim.api
      local bufnr = api.nvim_get_current_buf()
      local bcache = assert(require('gitsigns.cache').cache[bufnr])
      local get_blame = bcache.get_blame
      local release = async.event()
      local blame_pending = false

      bcache.get_blame = function(self, ...)
        self.get_blame = get_blame
        local blame, err = get_blame(self, ...)
        blame_pending = true
        release:wait()
        return blame, err
      end

      local function blame_position()
        local ns = api.nvim_get_namespaces().gitsigns_blame
        local marks = api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
        return marks[1] and marks[1][4].virt_text_pos or false
      end

      config.current_line_blame_opts = { delay = 0, virt_text_pos = 'eol', use_focus = false }
      config.current_line_blame = true
      assert(
        vim.wait(2000, function()
          return blame_pending
        end),
        'The first blame read did not start'
      )

      config.current_line_blame_opts = { delay = 0, virt_text_pos = 'overlay', use_focus = false }

      -- The replacement must render while the old read is still held.
      vim.wait(2000, function()
        return blame_position() == 'overlay'
      end)
      local before_release = blame_position()
      release:set()
      return { before_release, blame_position() }
    end)

    eq('overlay', positions[1], 'Refresh did not replace the pending blame')
    eq('overlay', positions[2], 'The old read overwrote the replacement')
  end)

  it('clears automatic blame quietly when the cache cannot provide blame', function()
    setup_gitsigns(vim.tbl_deep_extend('force', test_config, {
      current_line_blame = true,
      current_line_blame_opts = { delay = 1 },
    }))
    setup_test_repo({ test_file_text = { 'one', 'two' } })
    edit(test_file)
    wait_for_attach()
    expectf(function()
      eq(true, exec_lua('return vim.b.gitsigns_blame_line_dict ~= nil'))
    end)

    exec_lua(function()
      _G.blame_requests = 0
      _G.blame_messages = {}
      vim.notify = function(msg)
        table.insert(_G.blame_messages, msg)
      end

      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      bcache.get_blame = function()
        _G.blame_requests = _G.blame_requests + 1
        return nil, 'Blame is unavailable'
      end
      require('gitsigns.current_line_blame').update(bcache.bufnr)
    end)
    expectf(function()
      eq(true, exec_lua('return _G.blame_requests > 0'))
    end)

    eq(true, exec_lua('return vim.b.gitsigns_blame_line_dict == nil'))
    eq({}, exec_lua('return _G.blame_messages'))
  end)

  it('keeps cursor line on reblame', function()
    setup_gitsigns(test_config)
    setup_test_repo({
      test_file_text = { 'one', 'two', 'three', 'four', 'five' },
    })
    helpers.write_to_file(test_file, { 'ONE', 'two', 'three', 'four', 'five' })
    helpers.git('add', test_file)
    helpers.git('commit', '-m', 'second commit')

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })
    open_blame_panel()

    local initial_blame_bufname = exec_lua('return vim.api.nvim_buf_get_name(0)')

    feed('3G')
    feed('r')

    expectf(function()
      return exec_lua(function(initial_name)
        return vim.bo.filetype == 'gitsigns-blame' and vim.api.nvim_buf_get_name(0) ~= initial_name
      end, initial_blame_bufname)
    end)

    eq({ 3, 0 }, helpers.api.nvim_win_get_cursor(0))
    eq('gitsigns-blame', exec_lua('return vim.bo.filetype'))
  end)

  --- @param file string
  --- @return string[]
  local function reblame_first_line(file)
    setup_gitsigns(test_config)
    edit(file)
    wait_for_attach()

    local source_win = helpers.api.nvim_get_current_win()
    open_blame_panel()
    local blame_buf = helpers.api.nvim_get_current_buf()

    feed('gg')
    feed('r')

    expectf(function()
      local reopened = exec_lua(function(previous_buf)
        return vim.bo.filetype == 'gitsigns-blame'
          and vim.api.nvim_get_current_buf() ~= previous_buf
      end, blame_buf)
      eq(true, reopened, 'blame panel did not reopen')
    end)

    local source_buf = helpers.api.nvim_win_get_buf(source_win)
    return helpers.api.nvim_buf_get_lines(source_buf, 0, -1, false)
  end

  it('reblames a commit before a rename and later rewrite', function()
    local original_lines = { 'first line', 'second line' }
    setup_test_repo({ test_file_text = original_lines })

    local renamed_file = scratch .. '/renamed.txt'
    git('mv', test_file, renamed_file)
    git('commit', '-m', 'rename file')

    -- Keep the first line for blame, but rewrite enough that the index diff
    -- sees an addition and a deletion.
    write_to_file(renamed_file, { 'first line', 'replacement content', 'another new line' })
    git('add', renamed_file)
    git('commit', '-m', 'rewrite renamed file')

    eq(original_lines, reblame_first_line(renamed_file))
  end)

  it('reblames the original file when the destination name was used before', function()
    helpers.git_init_scratch()
    local original_lines = { 'first line', 'second line' }
    local renamed_file = scratch .. '/renamed.txt'
    write_to_file(test_file, original_lines)
    write_to_file(renamed_file, { 'unrelated file' })
    git('add', test_file, renamed_file)
    git('commit', '-m', 'add both files')

    git('rm', renamed_file)
    git('commit', '-m', 'delete unrelated file')
    git('mv', test_file, renamed_file)
    git('commit', '-m', 'rename file')

    eq(original_lines, reblame_first_line(renamed_file))
  end)

  it('renders the default side-panel layout', function()
    setup_gitsigns(test_config)
    setup_test_repo({
      test_file_text = { 'one', 'two' },
    })

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    open_blame_panel()

    local result = get_blame_panel_state()
    local date_pat = result.date:gsub('%-', '%%-')

    assert(result.lines[1]:match('^┍ %x%x%x%x%x%x%x%x tester ' .. date_pat .. '$'))
    eq('┕ init commit', result.lines[2])
    eq(true, has_hl_match(result.row_hls, 1, '^GitSignsBlameColor%.'))
    eq(true, has_hl(result.row_hls, 2, 'Comment'))
  end)

  it('supports string side-panel formatters', function()
    local config = vim.deepcopy(test_config)
    config.blame_formatter = '<author_time:%Y> <abbrev_sha> <summary>'
    setup_gitsigns(config)
    setup_test_repo({
      test_file_text = { 'one', 'two' },
    })

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    open_blame_panel()

    local result = get_blame_panel_state()

    assert(result.lines[1]:match('^┍ ' .. result.year .. ' %x%x%x%x%x%x%x%x init commit$'))
    eq('┕', result.lines[2])
    eq(true, has_hl_match(result.row_hls, 1, '^GitSignsBlameColor%.'))
    eq(false, has_hl(result.row_hls, 2, 'Comment'))
  end)

  it('does not let repeated summary lines widen the side panel', function()
    setup_gitsigns(test_config)
    setup_test_repo({
      test_file_text = { 'one', 'two' },
    })

    local summary = table.concat({
      'this is a deliberately long commit summary',
      'that should not widen the blame side panel',
    }, ' ')

    helpers.write_to_file(test_file, { 'ONE', 'TWO' })
    helpers.git('add', test_file)
    helpers.git('commit', '-m', summary)

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    open_blame_panel()

    local result = get_blame_panel_state()

    eq(true, result.line_widths[2] > result.line_widths[1])
    eq(result.line_widths[1] + 1, result.win_width)
  end)

  it('supports function side-panel formatters with highlights', function()
    setup_gitsigns(test_config)
    exec_lua(function()
      require('gitsigns.config').config.blame_formatter = function(_name, info, context)
        return {
          { info.abbrev_sha, context.hash_hl_group },
          { ' ' },
          { info.author, 'ErrorMsg' },
          { ' ' },
          { os.date('%Y', info.author_time), 'WarningMsg' },
        },
          false
      end
    end)

    setup_test_repo({
      test_file_text = { 'one', 'two' },
    })

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    open_blame_panel()

    local result = get_blame_panel_state()

    assert(result.lines[1]:match('^┍ %x%x%x%x%x%x%x%x tester ' .. result.year .. '$'))
    eq('┕', result.lines[2])
    eq(true, has_hl_match(result.row_hls, 1, '^GitSignsBlameColor%.'))
    eq(true, has_hl(result.row_hls, 1, 'ErrorMsg'))
    eq(true, has_hl(result.row_hls, 1, 'WarningMsg'))
    eq(false, has_hl(result.row_hls, 2, 'Comment'))
  end)

  it('falls back when function side-panel formatters return strings', function()
    setup_gitsigns(test_config)
    exec_lua(function()
      require('gitsigns.config').config.blame_formatter = function()
        return 'not chunks'
      end
    end)

    setup_test_repo({
      test_file_text = { 'one', 'two' },
    })

    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    open_blame_panel()

    local result = get_blame_panel_state()
    local date_pat = result.date:gsub('%-', '%%-')

    assert(result.lines[1]:match('^┍ %x%x%x%x%x%x%x%x tester ' .. date_pat .. '$'))
    eq('┕ init commit', result.lines[2])
    eq(true, has_hl_match(result.row_hls, 1, '^GitSignsBlameColor%.'))
    eq(true, has_hl(result.row_hls, 2, 'Comment'))
  end)

  it('uses a repo-relative path when running blame', function()
    local args = exec_lua(function()
      local blame = require('gitsigns.git.blame')

      local captured_args
      local obj = {
        file = 'C:/msys64/home/User/.dotfiles/.config/nvim/lua/mappings.lua',
        relpath = '.config/nvim/lua/mappings.lua',
        object_name = ('a'):rep(40),
        repo = {
          abbrev_head = 'main',
          toplevel = 'C:/msys64/home/User/.dotfiles',
          command = function(_, argv, spec)
            captured_args = vim.deepcopy(argv)
            spec.stdout(
              nil,
              table.concat({
                ('a'):rep(40) .. ' 1 1 1',
                'author tester',
                'author-mail <tester@example.com>',
                'author-time 0',
                'author-tz +0000',
                'committer tester',
                'committer-mail <tester@example.com>',
                'committer-time 0',
                'committer-tz +0000',
                'summary init',
                'filename .config/nvim/lua/mappings.lua',
                '',
              }, '\n')
            )
            return {}, nil, 0
          end,
        },
      }

      blame.run_blame(obj, { 'line' }, 1, nil, {})

      return captured_args
    end)

    eq('--', args[#args - 1])
    eq('.config/nvim/lua/mappings.lua', args[#args])
  end)

  it('blames a tracked file in a nested path', function()
    helpers.git_init_scratch()
    setup_gitsigns(test_config)

    local relpath = '.config/nvim/lua/mappings.lua'
    local file = scratch .. '/' .. relpath

    write_to_file(file, { 'hello', 'world' })
    git('add', file)
    git('commit', '-m', 'add nested mappings')

    edit(file)

    wait_for_attach()

    local result = exec_lua(function(file0)
      local async = require('gitsigns.async')
      return async
        .run(function()
          local Git = require('gitsigns.git')
          local encoding = vim.bo.fileencoding
          if encoding == '' then
            encoding = 'utf-8'
          end

          local obj = assert(Git.Obj.new(file0, nil, encoding))
          local blame_entries = obj:run_blame(nil, 1, nil, {})
          local blame_info = blame_entries and blame_entries[1]
          obj:close()

          return {
            relpath = obj.relpath,
            file = obj.file,
            filename = blame_info and blame_info.filename or '',
            sha = blame_info and blame_info.commit and blame_info.commit.sha or '',
          }
        end)
        :wait(5000)
    end, file)

    eq(relpath, result.relpath)
    eq(false, result.file == result.relpath)
    eq(relpath, result.filename)
    eq(false, result.sha == '')
  end)

  it('reuses source highlight stacks in the full blame popup hunk', function()
    require_source_hls()

    setup_test_repo({
      test_file_text = {
        'local foo = 1',
      },
    })

    helpers.write_to_file(test_file, {
      'local bar = 1',
    })
    helpers.git('add', test_file)
    helpers.git('commit', '-m', 'rename foo')

    local config = vim.deepcopy(test_config)
    config.gh = true
    setup_gitsigns(config)
    edit(test_file)
    enable_lua_treesitter_on_filetype('gitsigns_blame_treesitter')

    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    exec_lua(function()
      local async = require('gitsigns.async')

      package.loaded['gitsigns.gh'] = {
        commit_url = function()
          return 'https://example.test/commit'
        end,
        create_pr_linespec = function()
          return { { '#1 ', 'Title', 'https://example.test/pr/1' } }
        end,
      }

      async.run(require('gitsigns.actions.blame_line'), { full = true }):wait()
    end)

    expectf(function()
      local result = exec_lua(function()
        local function expected_line_hls(line, line_hl, inline_hl, region)
          local preview_buf = vim.api.nvim_create_buf(false, true)
          vim.api.nvim_buf_set_lines(preview_buf, 0, -1, false, { line })
          vim.bo[preview_buf].filetype = vim.bo.filetype
          vim.bo[preview_buf].tabstop = vim.bo.tabstop
          if vim.bo.syntax ~= '' then
            vim.bo[preview_buf].syntax = vim.bo.syntax
          end
          local ok, parser = pcall(vim.treesitter.get_parser, preview_buf, 'lua')
          assert(ok and parser)
          pcall(parser.parse, parser, true)

          local ns_preview = vim.api.nvim_create_namespace('gitsigns_test_blame_expected')
          vim.api.nvim_buf_set_extmark(preview_buf, ns_preview, 0, 0, {
            hl_group = line_hl,
            hl_eol = true,
            end_row = 1,
            priority = 1000,
          })
          vim.api.nvim_buf_set_extmark(preview_buf, ns_preview, 0, region[3] - 1, {
            hl_group = inline_hl,
            end_col = region[4] - 1,
            end_row = 0,
            priority = 1001,
          })

          local diff_col = region[3] - 1
          local inspected = require('gitsigns.inspect').inspect_range(preview_buf, 0, 0, #line)
          local keyword = require('gitsigns.inspect').hl_stack_at(inspected, 0)
          local diff = require('gitsigns.inspect').hl_stack_at(inspected, diff_col)

          vim.api.nvim_buf_delete(preview_buf, { force = true })

          return keyword, diff, diff_col
        end

        local popup_win = require('gitsigns.popup').is_open('blame')
        if not popup_win then
          return
        end

        local popup_buf = vim.api.nvim_win_get_buf(popup_win)
        local lines = vim.api.nvim_buf_get_lines(popup_buf, 0, -1, false)
        local deleted_row, added_row

        for i, line in ipairs(lines) do
          if line == '-local foo = 1' then
            deleted_row = i - 1
          elseif line == '+local bar = 1' then
            added_row = i - 1
          end
        end

        if deleted_row == nil or added_row == nil then
          return
        end

        local Inspect = require('gitsigns.inspect')
        local removed_regions, added_regions = require('gitsigns.diff_int').run_word_diff(
          { 'local foo = 1' },
          { 'local bar = 1' }
        )
        local expected_deleted_keyword, expected_deleted_diff, deleted_diff_col = expected_line_hls(
          'local foo = 1',
          'GitSignsDeletePreview',
          'GitSignsDeleteInline',
          removed_regions[1]
        )
        local expected_added_keyword, expected_added_diff, added_diff_col = expected_line_hls(
          'local bar = 1',
          'GitSignsAddPreview',
          added_regions[1][2] == 'add' and 'GitSignsAddInline'
            or added_regions[1][2] == 'change' and 'GitSignsChangeInline'
            or 'GitSignsDeleteInline',
          added_regions[1]
        )
        local deleted = Inspect.inspect_range(popup_buf, deleted_row, 0, #'-local foo = 1')
        local added = Inspect.inspect_range(popup_buf, added_row, 0, #'+local bar = 1')

        return {
          title = lines[1],
          expected_deleted_keyword = expected_deleted_keyword,
          actual_deleted_keyword = Inspect.hl_stack_at(deleted, 1),
          expected_deleted_diff = expected_deleted_diff,
          actual_deleted_diff = Inspect.hl_stack_at(deleted, deleted_diff_col + 1),
          expected_added_keyword = expected_added_keyword,
          actual_added_keyword = Inspect.hl_stack_at(added, 1),
          expected_added_diff = expected_added_diff,
          actual_added_diff = Inspect.hl_stack_at(added, added_diff_col + 1),
        }
      end)

      assert(result)
      eq(result.expected_deleted_keyword, result.actual_deleted_keyword)
      eq(result.expected_deleted_diff, result.actual_deleted_diff)
      eq(result.expected_added_keyword, result.actual_added_keyword)
      eq(result.expected_added_diff, result.actual_added_diff)
      assert(result.title:find('#1', 1, true))
    end)
  end)

  it('extends full blame popup line highlights to the end of the line', function()
    setup_test_repo({
      test_file_text = {
        'local foo = 1',
      },
    })

    helpers.write_to_file(test_file, {
      'local bar = 1',
    })
    helpers.git('add', test_file)
    helpers.git('commit', '-m', 'rename foo')

    local config = vim.deepcopy(test_config)
    config.gh = true
    setup_gitsigns(config)
    edit(test_file)
    check({
      status = { head = 'main', added = 0, changed = 0, removed = 0 },
      signs = {},
    })

    exec_lua(function()
      local async = require('gitsigns.async')

      package.loaded['gitsigns.gh'] = {
        commit_url = function()
          return 'https://example.test/commit'
        end,
        create_pr_linespec = function()
          return { { '#1 ', 'Title', 'https://example.test/pr/1' } }
        end,
      }

      async.run(require('gitsigns.actions.blame_line'), { full = true }):wait()
    end)

    local result
    expectf(function()
      result = exec_lua(function()
        local popup_win = require('gitsigns.popup').is_open('blame')
        if not popup_win then
          return
        end
        local popup_buf = vim.api.nvim_win_get_buf(popup_win)
        local lines = vim.api.nvim_buf_get_lines(popup_buf, 0, -1, false)
        local ns = assert(vim.api.nvim_get_namespaces().gitsigns_popup)
        local marks = vim.api.nvim_buf_get_extmarks(popup_buf, ns, 0, -1, { details = true })

        local deleted_row, added_row
        for i, line in ipairs(lines) do
          if line == '-local foo = 1' then
            deleted_row = i - 1
          elseif line == '+local bar = 1' then
            added_row = i - 1
          end
        end

        if deleted_row == nil or added_row == nil then
          return
        end

        local deleted_eol0, added_eol0 = false, false
        for _, mark in ipairs(marks) do
          local row = mark[2]
          local col = mark[3]
          local details = assert(mark[4])
          if
            details.hl_group == 'GitSignsDeletePreview'
            and row == deleted_row
            and col == 0
            and details.end_row == deleted_row + 1
            and details.end_col == 0
          then
            deleted_eol0 = true
          elseif
            details.hl_group == 'GitSignsAddPreview'
            and row == added_row
            and col == 0
            and details.end_row == added_row + 1
            and details.end_col == 0
          then
            added_eol0 = true
          end
        end

        return {
          deleted_eol = deleted_eol0,
          added_eol = added_eol0,
        }
      end)

      assert(result and result.deleted_eol and result.added_eol)
    end)
  end)
end)
