local M = {}

--- Cursor ranges use display rows. They need not describe a Git hunk.
--- @class (exact) Gitsigns.NavigationRange
--- @field first integer
--- @field last integer

--- @class Gitsigns.NavigationSource
--- @field ranges fun(target: 'unstaged'|'staged'|'all', greedy: boolean): Gitsigns.NavigationRange[]
--- @field reveal fun(lnum: integer, foldopen: boolean)
--- @field default_target? 'unstaged'|'staged'|'all'

local buffers = {} --- @type table<integer, Gitsigns.NavigationSource>

--- Providers unregister when their buffer is wiped.
--- @param buf integer
--- @param source? Gitsigns.NavigationSource
function M.set_source(buf, source)
  buffers[buf] = source
end

--- @param buf integer
--- @return Gitsigns.NavigationSource?
function M.get_source(buf)
  return buffers[buf]
end

--- @param range Gitsigns.NavigationRange
--- @return integer, integer
function M.range(range)
  return range.first, range.last
end

--- @param hunk Gitsigns.Hunk.Hunk
--- @return integer, integer
function M.hunk_range(hunk)
  return hunk.added.start, hunk.vend
end

--- @param lnum integer
--- @generic T
--- @param ranges T[]
--- @param direction 'first'|'last'|'next'|'prev'
--- @param wrap? boolean
--- @param line_count? integer
--- @param bounds fun(item: T): integer, integer
--- @return integer?
function M.find_nearest(lnum, ranges, direction, wrap, line_count, bounds)
  if #ranges == 0 then
    return
  elseif direction == 'first' then
    return 1
  elseif direction == 'last' then
    return #ranges
  elseif direction == 'next' then
    if line_count and lnum == line_count then
      local last_range = ranges[#ranges]
      -- Treat EOF as "on" a trailing delete hunk so next_hunk can advance.
      if bounds(last_range) == line_count + 1 then
        lnum = lnum + 1
      end
    end
    for i, range in ipairs(ranges) do
      if bounds(range) > lnum then
        return i
      end
    end
    return wrap and 1 or nil
  elseif direction == 'prev' then
    local _, last = bounds(ranges[#ranges])
    if last < lnum then
      return #ranges
    end
    for i = 1, #ranges do
      local _, finish = bounds(ranges[i])
      if lnum <= math.max(finish, 1) then
        if i > 1 then
          local _, previous = bounds(assert(ranges[i - 1]))
          if math.max(previous, 1) < lnum then
            return i - 1
          end
        end
        if wrap then
          return #ranges
        end
      end
    end
  end
end

return M
