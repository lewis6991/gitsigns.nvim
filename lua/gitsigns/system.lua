local log = require('gitsigns.debug.log')

local M = {}

--- @param cmd string[]
--- @param opts vim.SystemOpts
--- @param on_exit fun(obj: vim.SystemCompleted)
--- @return vim.SystemObj
function M.system(cmd, opts, on_exit)
  log.dprint(unpack(cmd))
  return vim.system(cmd, opts, on_exit)
end

return M
