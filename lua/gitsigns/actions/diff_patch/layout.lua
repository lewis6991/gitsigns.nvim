local api = vim.api
local fn = vim.fn

local M = {}

--- @param folds [integer, integer][]
--- @return table<integer, boolean>
function M.read_fold_states(folds)
  local closed = {} --- @type table<integer, boolean>
  for _, range in ipairs(folds) do
    local first = range[1]
    local fold = fn.foldclosed(first)
    if fold < 0 or fold == first then
      closed[first] = fold == first
    end
  end
  return closed
end

--- @param folds  [integer, integer][]
--- @param closed table<integer, boolean>
function M.restore_fold_states(folds, closed)
  for _, range in ipairs(folds) do
    local first = range[1]
    local want = closed[first]
    if want ~= nil and want ~= (fn.foldclosed(first) == first) then
      if want then
        vim.cmd.foldclose({ range = { first } })
      else
        vim.cmd.foldopen({ range = { first } })
      end
    end
  end
end

--- @param folds      [integer, integer][]
--- @param file_fold? [integer, integer]
local function place_folds(folds, file_fold)
  if file_fold then
    -- Open the outer fold before creating the closed context folds inside it.
    vim.cmd.fold({ range = file_fold })
    vim.cmd.foldopen({ range = { file_fold[1] } })
  end
  for _, range in ipairs(folds) do
    vim.cmd.fold({ range = range })
  end
end

--- @param win        integer
--- @param block      Gitsigns.PatchBlock
--- @param digits     integer
function M.append_folds(win, block, digits)
  local folds, file_fold = M.fold_ranges(block)
  local width = vim.wo[win].numberwidth
  if not file_fold and #folds == 0 and width >= digits + 1 then
    return
  end

  api.nvim_win_call(win, function()
    local view = fn.winsaveview()
    if width < digits + 1 then
      vim.wo.numberwidth = digits + 1
    end
    place_folds(folds, file_fold)
    fn.winrestview(view)
  end)
end

--- @param block Gitsigns.PatchBlock
--- @return [integer, integer][] context
--- @return [integer, integer]? file
function M.fold_ranges(block)
  local context = {} --- @type [integer, integer][]
  local offset = block.offset
  for _, fold in ipairs(block.folds or {}) do
    context[#context + 1] = { offset + fold[1], offset + fold[2] }
  end
  return context, block.file and { offset + 1, offset + #block.rows } or nil
end

return M
