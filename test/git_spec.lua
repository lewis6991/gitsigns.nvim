--- @diagnostic disable: access-invisible
local helpers = require('test.gs_helpers')

local clear = helpers.clear
local eq = helpers.eq
local eq_path = helpers.eq_path
local exec_lua = helpers.exec_lua
local fn = helpers.fn
local git = helpers.git
local mkdir = helpers.mkdir
local setup_test_repo = helpers.setup_test_repo
local write_to_file = helpers.write_to_file
local scratch --- @type string

helpers.env()

local function refresh_paths()
  scratch = helpers.scratch
end

--- @param cmd string[]
--- @param errmsg string
local function system_ok(cmd, errmsg)
  local output = fn.system(cmd)
  eq(0, exec_lua('return vim.v.shell_error'), ('%s\n%s'):format(errmsg, output))
end

--- @param path string
local function git_in(path, ...)
  system_ok(
    vim.list_extend({ 'git', '-C', path }, { ... }),
    ('git command failed in %s'):format(path)
  )
end

--- @param path string
local function init_repo(path)
  mkdir(path)
  git_in(path, 'init', '-b', 'main')
  git_in(path, 'config', 'user.email', 'tester@com.com')
  git_in(path, 'config', 'user.name', 'tester')
end

describe('git', function()
  before_each(function()
    clear()
    refresh_paths()
    helpers.setup_path()
  end)

  it('serializes repo operations across objects in the same repo', function()
    local result = exec_lua(function()
      local async = require('gitsigns.async')
      local Obj = require('gitsigns.git').Obj
      local Repo = require('gitsigns.git.repo')

      return async
        .run(function()
          local entered = async.event()
          local release = async.event()
          local events = {} --- @type string[]

          local repo = setmetatable({
            _lock = async.semaphore(1),
          }, { __index = Repo })

          local obj_a = setmetatable({ repo = repo }, { __index = Obj })
          local obj_b = setmetatable({ repo = repo }, { __index = Obj })

          local task_a = async.run(function()
            obj_a:lock(function()
              events[#events + 1] = 'a_enter'
              entered:set()
              release:wait()
              events[#events + 1] = 'a_exit'
            end)
          end)

          local task_b = async.run(function()
            entered:wait()
            obj_b:lock(function()
              events[#events + 1] = 'b_enter'
              events[#events + 1] = 'b_exit'
            end)
          end)

          entered:wait()
          release:set()

          async.await(task_a)
          async.await(task_b)

          return {
            events = events,
          }
        end)
        :wait(5000)
    end)

    eq({ 'a_enter', 'a_exit', 'b_enter', 'b_exit' }, result.events)
  end)

  it('discovers a repo after a directory disappears during Git startup', function()
    setup_test_repo()

    local disappearing = scratch .. '/disappearing'
    mkdir(disappearing)

    local toplevel = exec_lua(function(root, cwd)
      local async = require('gitsigns.async')
      local system = require('gitsigns.system')

      -- Remove the directory after Repo.get() checks it, just before spawning Git.
      local spawn = system.system
      system.system = function(cmd, opts, on_exit)
        if opts and opts.cwd == cwd then
          assert(vim.uv.fs_rmdir(cwd))
        end
        return spawn(cmd, opts, on_exit)
      end

      local Repo = require('gitsigns.git.repo')
      system.system = spawn

      local ok, err = async.run(Repo.get, cwd):pwait(5000)
      assert(not ok and type(err) == 'string' and err:find('ENOENT', 1, true), tostring(err))

      local repo = assert(async.run(Repo.get, root):wait(5000))
      repo:unref()
      return repo.toplevel
    end, scratch, disappearing)

    eq_path(scratch, toplevel)
  end)

  it('log_rename_status handles spaced filenames', function()
    helpers.git_init_scratch()

    local old_name = scratch .. '/old name.txt'
    local new_name = scratch .. '/new name.txt'

    write_to_file(old_name, { 'test' })
    git('add', old_name)
    git('commit', '-m', 'init commit')
    git('mv', old_name, new_name)
    git('commit', '-m', 'rename file')

    local old_relpath = exec_lua(function(repo_dir)
      local async = require('gitsigns.async')
      local Repo = require('gitsigns.git.repo')

      local repo = assert(async.run(Repo.get, repo_dir):wait(5000))
      local ret = async
        .run(function()
          return repo:log_rename_status('HEAD~1', 'new name.txt')
        end)
        :wait(5000)
      repo:unref()
      return ret
    end, scratch)

    eq('old name.txt', old_relpath)
  end)

  it('log_rename_status handles unicode filenames', function()
    helpers.git_init_scratch()

    local old_name = scratch .. '/föobær.txt'
    local new_name = scratch .. '/bår.txt'

    write_to_file(old_name, { 'test' })
    git('add', old_name)
    git('commit', '-m', 'init commit')
    git('mv', old_name, new_name)
    git('commit', '-m', 'rename file')

    local old_relpath = exec_lua(function(repo_dir)
      local async = require('gitsigns.async')
      local Repo = require('gitsigns.git.repo')

      local repo = assert(async.run(Repo.get, repo_dir):wait(5000))
      local ret = async
        .run(function()
          return repo:log_rename_status('HEAD~1', 'bår.txt')
        end)
        :wait(5000)
      repo:unref()
      return ret
    end, scratch)

    eq('föobær.txt', old_relpath)
  end)

  it('util.cygpath preserves native paths and converts unix paths', function()
    setup_test_repo()

    local supported = exec_lua(function()
      return vim.fn.has('win32') == 1 and vim.fn.executable('cygpath') == 1
    end)
    if not supported then
      return
    end

    local result = exec_lua(function(root)
      local async = require('gitsigns.async')
      local util = require('gitsigns.util')

      local unix_root = vim.trim(vim.fn.system({ 'cygpath', '--absolute', '--unix', root }))
      local mixed_root = vim.trim(vim.fn.system({ 'cygpath', '--absolute', '--mixed', root }))
      local windows_root =
        vim.trim(vim.fn.system({ 'cygpath', '--absolute', '--windows', unix_root }))

      return {
        native_mixed = async.run(util.cygpath, root, 'mixed'):wait(5000),
        unix_mixed = async.run(util.cygpath, unix_root, 'mixed'):wait(5000),
        unix_windows = async.run(util.cygpath, unix_root, 'windows'):wait(5000),
        expected_native = root,
        expected_mixed = mixed_root,
        expected_windows = windows_root,
      }
    end, scratch)

    eq(result.expected_native, result.native_mixed)
    eq(result.expected_mixed, result.unix_mixed)
    eq(result.expected_windows, result.unix_windows)
  end)

  it('infers submodule worktrees from gitdir metadata (#1513)', function()
    local superproject = scratch .. '/superproject'
    local submodule = scratch .. '/issue_submodule'
    local submodule_name = 'issue_submodule'

    init_repo(superproject)
    init_repo(submodule)

    write_to_file(superproject .. '/file', { 'superproject' })
    git_in(superproject, 'add', 'file')
    git_in(superproject, 'commit', '-m', 'superproject commit')

    write_to_file(submodule .. '/file', { 'submodule' })
    git_in(submodule, 'add', 'file')
    git_in(submodule, 'commit', '-m', 'submodule commit')

    git_in(
      superproject,
      '-c',
      'protocol.file.allow=always',
      'submodule',
      'add',
      submodule,
      submodule_name
    )

    local submodule_worktree = superproject .. '/' .. submodule_name
    local submodule_gitdir = superproject .. '/.git/modules/' .. submodule_name
    local commit_editmsg = submodule_gitdir .. '/COMMIT_EDITMSG'

    write_to_file(commit_editmsg, { '' }, { trailing_newline = false })

    local result = exec_lua(function(gitdir, file)
      local async = require('gitsigns.async')
      local Obj = require('gitsigns.git').Obj
      local Repo = require('gitsigns.git.repo')
      local config = require('gitsigns.config').config
      local log = require('gitsigns.debug.log')

      config.debug_mode = true

      local info = assert(async.run(Repo.get_info, nil, gitdir):wait(5000))

      log.clear()

      local old_gitdir = vim.env.GIT_DIR
      local old_worktree = vim.env.GIT_WORK_TREE
      vim.env.GIT_DIR = gitdir
      vim.env.GIT_WORK_TREE = nil

      local ok, obj_or_err = pcall(function()
        return async.run(Obj.new, file, nil, 'utf-8'):wait(5000)
      end)

      vim.env.GIT_DIR = old_gitdir
      vim.env.GIT_WORK_TREE = old_worktree

      local has_outside_worktree = false
      local has_outside_repo = false
      for _, line in ipairs(log.get(true) or {}) do
        if line:find('outside worktree', 1, true) then
          has_outside_worktree = true
        end
        if line:find('is outside repository at', 1, true) then
          has_outside_repo = true
        end
      end

      if ok and obj_or_err then
        obj_or_err:close()
      end

      return {
        ok = ok,
        err = ok and nil or obj_or_err,
        has_obj = ok and obj_or_err ~= nil,
        has_outside_worktree = has_outside_worktree,
        has_outside_repo = has_outside_repo,
        info = info,
      }
    end, submodule_gitdir, commit_editmsg)

    eq(true, result.ok, result.err)
    eq(false, result.has_obj)
    eq(false, result.has_outside_worktree)
    eq(false, result.has_outside_repo)
    eq_path(submodule_worktree, result.info.toplevel)
    eq_path(submodule_gitdir, result.info.gitdir)
  end)

  for _, path in ipairs({ 'main', 'worktrees/main' }) do
    it('stages changes in a worktree inside a bare repo at ' .. path .. ' (#1548)', function()
      local source = scratch .. '/source'
      local bare = scratch .. '/bare.git'
      local linked = bare .. '/' .. path

      init_repo(source)
      write_to_file(source .. '/file.txt', { 'original' })
      git_in(source, 'add', 'file.txt')
      git_in(source, 'commit', '-m', 'initial commit')
      system_ok({ 'git', 'clone', '--bare', source, bare }, 'failed to clone bare repo')
      git_in(bare, 'config', 'core.fsmonitor', 'false')

      -- worktrees/main is also where Git stores the linked worktree's metadata.
      git_in(bare, 'worktree', 'add', linked, 'main')

      helpers.setup_gitsigns(helpers.test_config)
      helpers.edit(linked .. '/file.txt')
      helpers.wait_for_attach()

      helpers.api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
      helpers.check({ signs = { changed = 1 } })

      helpers.stage_hunk({ 1, 1 })
      eq('changed\n', fn.system({ 'git', '-C', linked, 'show', ':file.txt' }))

      helpers.reset_buffer_index()
      eq('original\n', fn.system({ 'git', '-C', linked, 'show', ':file.txt' }))
      helpers.check({ signs = { changed = 1 } })
    end)
  end

  for _, relative in ipairs({ false, true }) do
    it(
      'attaches with only GIT_DIR (relative worktree links=' .. tostring(relative) .. ')',
      function()
        if
          relative
          and not exec_lua(function()
            local async = require('gitsigns.async')
            return async.run(require('gitsigns.git.version').check, 2, 48):wait(5000)
          end)
        then
          helpers.pending('requires Git 2.48+')
        end

        local main = scratch .. '/main'
        local linked = scratch .. '/linked'
        init_repo(main)
        git_in(main, 'config', 'core.fsmonitor', 'false')
        write_to_file(main .. '/file.txt', { 'original' })
        git_in(main, 'add', 'file.txt')
        git_in(main, 'commit', '-m', 'initial commit')
        local args = { 'worktree', 'add', '-b', 'linked' }
        if relative then
          args[#args + 1] = '--relative-paths'
        end
        args[#args + 1] = linked
        git_in(main, unpack(args))

        exec_lua(function(gitdir)
          vim.env.GIT_DIR = gitdir
          vim.env.GIT_WORK_TREE = nil
        end, main .. '/.git/worktrees/linked')
        helpers.setup_gitsigns(helpers.test_config)
        helpers.edit(linked .. '/file.txt')
        helpers.wait_for_attach()
        eq_path(linked, exec_lua('return vim.b.gitsigns_status_dict.root'))

        exec_lua(function()
          vim.env.GIT_DIR = nil
          vim.env.GIT_WORK_TREE = nil
        end)
      end
    )
  end

  for _, relative in ipairs({ false, true }) do
    it(
      'stages and unstages literal paths in a linked worktree with relative links='
        .. tostring(relative),
      function()
        if
          relative
          and not exec_lua(function()
            local async = require('gitsigns.async')
            return async.run(require('gitsigns.git.version').check, 2, 48):wait(5000)
          end)
        then
          helpers.pending('requires Git 2.48+')
        end

        local main = scratch .. '/main'
        local linked = scratch .. '/linked'
        init_repo(main)
        git_in(main, 'config', 'core.fsmonitor', 'false')
        write_to_file(main .. '/HEAD', { 'original' })
        git_in(main, 'add', '--', 'HEAD')
        git_in(main, 'commit', '-m', 'initial commit')
        local args = { 'worktree', 'add', '-b', 'linked' }
        if relative then
          args[#args + 1] = '--relative-paths'
        end
        args[#args + 1] = linked
        git_in(main, unpack(args))

        helpers.setup_gitsigns(helpers.test_config)
        helpers.edit(linked .. '/HEAD')
        helpers.wait_for_attach()
        eq_path(linked, exec_lua('return vim.b.gitsigns_status_dict.root'))

        helpers.api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
        helpers.check({ signs = { changed = 1 } })
        helpers.stage_hunk({ 1, 1 })
        eq('changed\n', fn.system({ 'git', '-C', linked, 'show', ':HEAD' }))
        helpers.reset_buffer_index()
        eq('original\n', fn.system({ 'git', '-C', linked, 'show', ':HEAD' }))

        local newfile = linked .. '/-new [file].txt'
        write_to_file(newfile, { 'new' })
        helpers.edit(newfile)
        helpers.wait_for_attach()
        helpers.stage_hunk({ 1, 1 })
        eq('new\n', fn.system({ 'git', '-C', linked, 'show', ':-new [file].txt' }))
        helpers.reset_buffer_index()
        eq('', fn.system({ 'git', '-C', linked, 'diff', '--cached', '--name-only' }))
      end
    )
  end

  it('blame does not crash when the git object was closed (#1557)', function()
    setup_test_repo()
    helpers.setup_gitsigns(helpers.test_config)
    helpers.edit(helpers.test_file)
    helpers.wait_for_attach()

    local result = exec_lua(function()
      local async = require('gitsigns.async')
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])

      -- Detaching closes the git object (sets repo = nil). A debounced blame
      -- that was already in flight can still reach run_blame afterwards.
      bcache.git_obj:close()

      return async
        .run(function()
          return bcache:run_blame(1)
        end)
        :wait(5000)
    end)

    eq({}, result)
  end)

  --- Configure a symmetric filter, so the stored blob differs from the working tree.
  local function setup_rot13_repo()
    helpers.git_init_scratch()
    git('config', 'filter.rot13.clean', 'tr a-zA-Z n-za-mN-ZA-M')
    git('config', 'filter.rot13.smudge', 'tr a-zA-Z n-za-mN-ZA-M')
    write_to_file(scratch .. '/.gitattributes', { '*.txt filter=rot13' })
    write_to_file(scratch .. '/file.txt', { 'hello' })
    git('add', '.')
    git('commit', '-m', 'init commit')
  end

  it('reads revision text through the smudge filter', function()
    setup_rot13_repo()
    helpers.setup_gitsigns(helpers.test_config)
    helpers.edit(scratch .. '/file.txt')
    helpers.wait_for_attach()

    local text = exec_lua(function()
      local async = require('gitsigns.async')
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      return async
        .run(function()
          return (bcache.git_obj:get_show_text('HEAD'))
        end)
        :wait(5000)
    end)

    eq({ 'hello', '' }, text)
  end)

  it('uses the smudge filtered index text as the comparison base', function()
    setup_rot13_repo()
    helpers.setup_gitsigns(helpers.test_config)
    helpers.edit(scratch .. '/file.txt')
    helpers.wait_for_attach()

    local text = exec_lua(function()
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      return bcache.compare_text
    end)

    eq({ 'hello', '' }, text)
  end)

  it('compares filtered files that also have line-ending conversion', function()
    helpers.git_init_scratch()
    git('config', 'filter.rot13.clean', 'tr a-zA-Z n-za-mN-ZA-M')
    git('config', 'filter.rot13.smudge', 'tr a-zA-Z n-za-mN-ZA-M')
    write_to_file(scratch .. '/.gitattributes', { '*.txt filter=rot13 text eol=crlf' })
    local f = assert(io.open(scratch .. '/file.txt', 'wb'))
    f:write('hello\r\nworld\r\n')
    f:close()
    git('add', '.')
    git('commit', '-m', 'init commit')

    helpers.setup_gitsigns(helpers.test_config)
    helpers.edit(scratch .. '/file.txt')
    helpers.wait_for_attach()

    local result = exec_lua(function()
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      return { compare_text = bcache.compare_text, hunks = #(bcache.hunks or {}) }
    end)

    eq({ compare_text = { 'hello', 'world', '' }, hunks = 0 }, result)
  end)

  it('reads the conflict base through the smudge filter', function()
    setup_rot13_repo()
    git('checkout', '-b', 'other')
    write_to_file(scratch .. '/file.txt', { 'THEIRS' })
    git('commit', '-am', 'theirs')
    git('checkout', '-')
    write_to_file(scratch .. '/file.txt', { 'OURS' })
    git('commit', '-am', 'ours')
    -- The merge conflicts, so only the index stages 1, 2 and 3 exist for the file.
    fn.system({ 'git', '-C', scratch, 'merge', 'other' })

    helpers.setup_gitsigns(helpers.test_config)
    helpers.edit(scratch .. '/file.txt')
    helpers.wait_for_attach()

    local text = exec_lua(function()
      local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
      return bcache.compare_text
    end)

    eq({ 'hello', '' }, text)
  end)

  -- The old blob was stored under the old path, so that path's filter must be used.
  for name, attrs in pairs({
    ['only the new path has the filter'] = { 'new/*.txt filter=rot13' },
    ['only the old path has the filter'] = { 'old/*.txt filter=rot13' },
  }) do
    it('reads a renamed file through the filter of its old path: ' .. name, function()
      helpers.git_init_scratch()
      git('config', 'filter.rot13.clean', 'tr a-zA-Z n-za-mN-ZA-M')
      git('config', 'filter.rot13.smudge', 'tr a-zA-Z n-za-mN-ZA-M')
      mkdir(scratch .. '/old')
      mkdir(scratch .. '/new')
      write_to_file(scratch .. '/.gitattributes', attrs)

      -- Digits survive rot13, so Git still detects the rename by similarity.
      local lines = {}
      for i = 1, 20 do
        lines[#lines + 1] = ('%d%d%d%d-%d%d%d%d'):format(i, i, i, i, i, i, i, i)
      end
      lines[#lines + 1] = 'hello'
      write_to_file(scratch .. '/old/file.txt', lines)
      git('add', '.')
      git('commit', '-m', 'init commit')
      git('mv', 'old/file.txt', 'new/file.txt')
      git('commit', '-m', 'rename file')

      helpers.setup_gitsigns(helpers.test_config)
      helpers.edit(scratch .. '/new/file.txt')
      helpers.wait_for_attach()

      local text = exec_lua(function()
        local async = require('gitsigns.async')
        local bcache = assert(require('gitsigns.cache').cache[vim.api.nvim_get_current_buf()])
        return async
          .run(function()
            return (bcache.git_obj:get_show_text('HEAD~1'))
          end)
          :wait(5000)
      end)

      eq('hello', text[#text - 1])
    end)
  end
end)
