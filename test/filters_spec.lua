local helpers = require('test.gs_helpers')
local api = helpers.api
local eq = helpers.eq
local exec_lua = helpers.exec_lua
local command = api.nvim_command

helpers.env()

-- Use binary pipes so the filters produce the same checkout bytes on Windows.
-- The clean filter trims trailing spaces only on CRLF lines.
local filter = [[
binmode STDIN, ":raw";
binmode STDOUT, ":raw";

my $smudge = shift(@ARGV) eq "smudge";
print "header\r\n" if $smudge;
while (<STDIN>) {
  if ($smudge) {
    s/^stored:/work:/;
    s/\r?\n$/\r\n/;
  } else {
    s/[ \t]*\r\n$/\n/;
    next if /^header$/;
    s/^work:/stored:/;
  }
  print;
}
]]
local clean = 'perl filter.pl clean'
local smudge = 'perl filter.pl smudge'
local original = { 'header', 'work:one', 'work:two' }

--- @return string
local function index_text()
  return helpers.index_text('dummy.txt')
end

local function messages()
  return exec_lua('return _G.filter_messages')
end

describe('Git filters', function()
  before_each(function()
    helpers.clear()
    exec_lua('vim.g.editorconfig = false')
    helpers.chdir_tmp()
    helpers.setup_test_repo({ no_add = true })
    helpers.write_to_file(helpers.test_file, original, { newline = '\r\n' })
    helpers.write_to_file(helpers.scratch .. '/filter.pl', vim.split(filter, '\n'))
    helpers.write_to_file(
      helpers.scratch .. '/.gitattributes',
      { '*.txt filter=demo text eol=crlf' }
    )
    helpers.git('config', 'filter.demo.clean', clean)
    helpers.git('config', 'filter.demo.smudge', smudge)
    helpers.git('add', '.')
    helpers.git('commit', '-m', 'Add filtered file')
    local checkout = exec_lua(function(dir)
      local result = vim
        .system({
          'git',
          '-C',
          dir,
          '-c',
          'filter.demo.required=true',
          'cat-file',
          '--filters',
          ':dummy.txt',
        }, { text = false })
        :wait()
      assert(result.code == 0, result.stderr)
      return result.stdout
    end, helpers.scratch)
    eq(table.concat(original, '\r\n') .. '\r\n', checkout)

    helpers.setup_gitsigns(helpers.test_config)
    exec_lua(function()
      _G.filter_messages = {}
      vim.notify = function(msg)
        table.insert(_G.filter_messages, msg)
      end
    end)
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()
  end)

  it('shows and resets changes at checkout line numbers', function()
    helpers.check({ signs = {} })
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    command('write')
    helpers.check({ signs = { changed = 1 } })

    command('Gitsigns setqflist all --open=false')
    helpers.expectf(function()
      local items = helpers.fn.getqflist()
      eq(1, #items)
      eq(3, items[1].lnum)
    end)

    api.nvim_win_set_cursor(0, { 3, 0 })
    command('Gitsigns reset_hunk')
    helpers.check({ signs = {} })
    eq(original, api.nvim_buf_get_lines(0, 0, -1, false))
  end)

  it('stages and unstages filtered hunks from the patch review', function()
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    command('write')
    command('Gitsigns diff --patch --diff=split')
    helpers.expectf(function()
      eq('gitsigns-patch', exec_lua('return vim.bo.filetype'))
    end)
    helpers.feed(']c')
    eq('work:three', api.nvim_get_current_line())

    command('Gitsigns stage_hunk')
    helpers.expectf(function()
      eq('stored:one\nstored:three\n', index_text())
    end)
    command('Gitsigns stage_hunk')
    helpers.expectf(function()
      eq('stored:one\nstored:two\n', index_text())
    end)
  end)

  it('stages a selected line and then the rest of the filtered buffer', function()
    command('setlocal noendofline nofixendofline')
    api.nvim_buf_set_lines(0, 1, 3, false, { 'work:ONE', 'work:TWO' })
    helpers.check({ signs = { changed = 2 } })

    helpers.stage_hunk({ 2, 2 })
    eq('stored:ONE\nstored:two\n', index_text())
    helpers.check({ signs = { changed = 1 } })

    command('Gitsigns stage_buffer')
    helpers.expectf(function()
      eq('stored:ONE\nstored:TWO', index_text())
    end)
    helpers.check({ signs = {} })

    command('setlocal endofline')
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three   ' })
    helpers.check({ signs = { changed = 1 } })
    helpers.stage_hunk({ 3, 3 })
    eq('stored:ONE\nstored:three\n', index_text())
    eq(original, helpers.fn.readfile(helpers.test_file))
  end)

  it('stages a filtered intent-to-add file from an attached buffer', function()
    local path = helpers.scratch .. '/new.txt'
    helpers.write_to_file(path, { 'header', 'work:new' }, { newline = '\r\n' })
    helpers.git('add', '--intent-to-add', '--', 'new.txt')
    helpers.edit(path)
    helpers.wait_for_attach()
    api.nvim_win_set_cursor(0, { 2, 0 })

    command('Gitsigns stage_hunk')
    helpers.expectf(function()
      eq('stored:new\n', helpers.index_text('new.txt'))
    end)
  end)

  it('holds the Git index lock while staging a filtered hunk', function()
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    helpers.check({ signs = { changed = 1 } })
    exec_lua(function()
      local Repo = require('gitsigns.git.repo')
      local update_index = Repo.update_index
      Repo.update_index = function(self, ...)
        Repo.update_index = update_index
        _G.concurrent_add =
          vim.system({ 'git', '-C', self.toplevel, 'add', '--', 'dummy.txt' }):wait()
        return update_index(self, ...)
      end
    end)

    helpers.stage_hunk({ 3, 3 })
    eq('stored:one\nstored:three\n', index_text())
    local attempted = exec_lua('return _G.concurrent_add')
    eq(true, attempted.code ~= 0)
    eq(true, attempted.stderr:find('index.lock', 1, true) ~= nil, attempted.stderr)
  end)

  it('stages the deletion when selecting the only row of an empty filtered buffer', function()
    command('normal! ggdG')
    helpers.check({ signs = { topdelete = 1 } })

    helpers.stage_hunk({ 1, 1 })
    eq('', index_text())
  end)

  it('rejects a hunk prepared before another hunk was staged', function()
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:TWO' })
    api.nvim_buf_set_lines(0, 1, 1, false, { 'work:new' })
    helpers.check({ signs = { added = 1, changed = 1 } })

    exec_lua(function()
      local async = require('gitsigns.async')
      require('gitsigns.config').config.diff_opts.linematch = 60

      -- Pause the next greedy diff after it captures the comparison.
      local resume = async.event()
      local diff = require('gitsigns.diff')
      package.loaded['gitsigns.diff'] = function(...)
        package.loaded['gitsigns.diff'] = diff
        resume:wait()
        return diff(...)
      end
      require('gitsigns').stage_hunk({ 4, 4 })
      assert(package.loaded['gitsigns.diff'] == diff)
      _G.resume_stage = function()
        resume:set()
      end
    end)

    helpers.stage_hunk({ 2, 2 })
    helpers.check({ signs = { changed = 1 } })
    exec_lua('_G.resume_stage()')
    helpers.expectf(function()
      eq('Comparison changed while preparing hunks. Retry staging.', messages()[1])
    end)
    eq('stored:new\nstored:one\nstored:two\n', index_text())
  end)

  it('shows filtered revisions and preserves index view edits after a failed write', function()
    local source = api.nvim_get_current_buf()
    command('Gitsigns show HEAD:% --open=split')
    helpers.expectf(function()
      eq(original, api.nvim_buf_get_lines(0, 0, -1, false))
      eq('nowrite', exec_lua('return vim.bo.buftype'))
    end)
    helpers.wait_for_attach()

    command('Gitsigns show :%')
    helpers.expectf(function()
      eq('acwrite', exec_lua('return vim.bo.buftype'))
    end)
    helpers.wait_for_attach()
    eq(original, api.nvim_buf_get_lines(0, 0, -1, false))

    -- Keep the buffer modified if the clean filter fails, then retry the write.
    exec_lua('require("gitsigns.config").config.debug_mode = false')
    helpers.git('config', 'filter.demo.clean', 'false')
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    command('write')
    helpers.expectf(function()
      eq(1, #messages())
    end)
    helpers.matches('clean filter', messages()[1])
    eq('stored:one\nstored:two\n', index_text())
    eq(true, exec_lua('return vim.bo.modified'))

    helpers.git('config', 'filter.demo.clean', clean)
    command('write')
    helpers.expectf(function()
      eq('stored:one\nstored:three\n', index_text())
      eq(false, exec_lua('return vim.bo.modified'))
    end)
    helpers.check({ signs = { changed = 1 } }, source)
    eq(original, helpers.fn.readfile(helpers.test_file))
  end)

  it('shows checkout text in a patch review and its full file diff', function()
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    command('write')
    command('Gitsigns diff --patch')

    helpers.expectf(function()
      eq('gitsigns-patch', exec_lua('return vim.bo.filetype'))
      eq(
        { '', 'header', 'work:one', 'work:two', 'work:three' },
        api.nvim_buf_get_lines(0, 0, -1, false)
      )
    end)

    helpers.feed(']c<CR>')
    helpers.expectf(function()
      local sides = exec_lua(function()
        local result = {}
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          if vim.wo[win].diff then
            local buf = vim.api.nvim_win_get_buf(win)
            result[#result + 1] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
          end
        end
        return result
      end)
      eq({ original, { 'header', 'work:one', 'work:three' } }, sides)
    end)
  end)

  it('reports that blame is unavailable for a filtered file', function()
    command('Gitsigns blame_line')
    helpers.expectf(function()
      eq(1, #messages())
    end)
    helpers.matches('not supported.*Git filters', messages()[1])
  end)

  it('clears signs after a smudge failure and restores them after refresh', function()
    api.nvim_buf_set_lines(0, 2, 3, false, { 'work:three' })
    helpers.check({ signs = { changed = 1 } })

    helpers.git('config', 'filter.demo.smudge', 'false')
    command('Gitsigns refresh')
    helpers.check({ signs = {} })
    helpers.expectf(function()
      eq(1, #messages())
    end)
    helpers.matches('smudge filter', messages()[1])

    helpers.git('config', 'filter.demo.smudge', smudge)
    command('Gitsigns refresh')
    helpers.check({ signs = { changed = 1 } })
  end)
end)
