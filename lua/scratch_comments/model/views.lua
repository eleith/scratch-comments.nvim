local anchors = require("scratch_comments.model.anchors")
local store = require("scratch_comments.model.store")

local M = {}

---@class ScratchCommentView : ScratchComment, ScratchLocation
---@field snippet string

---@param id string
---@return integer
local function number(id)
  return assert(tonumber(id:match("%d+$")))
end

-- Orders views by file, then lines, then the order they were added.
---@param a ScratchCommentView
---@param b ScratchCommentView
---@return boolean
function M.by_position(a, b)
  if a.relative_path ~= b.relative_path then
    return a.relative_path < b.relative_path
  end
  if a.start_line ~= b.start_line then
    return a.start_line < b.start_line
  end
  if a.end_line ~= b.end_line then
    return a.end_line < b.end_line
  end
  return number(a.id) < number(b.id)
end

---@param bufnr integer
---@param start_line integer
---@param end_line integer
---@param start_col? integer
---@param end_col? integer
---@return string[]
function M.text(bufnr, start_line, end_line, start_col, end_col)
  if start_col and end_col then
    return vim.api.nvim_buf_get_text(bufnr, start_line - 1, start_col, end_line - 1, end_col, {})
  end
  return vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)
end

-- Resolve coordinates without reading source text.
---@param comment ScratchComment
---@return ScratchCommentView?
local function locate(comment)
  local first, last, start_col, end_col
  if comment.state == "parked" then
    local where = comment.last_location
    first, last = where.start_line, where.end_line
    start_col, end_col = where.start_col, where.end_col
  elseif comment.state ~= "inactive" then
    first, last, start_col, end_col = anchors.range(comment)
  end
  if not first or not last then
    return nil
  end
  local view = vim.deepcopy(comment) --[[@as ScratchCommentView]]
  view.start_line, view.end_line = first, last
  view.start_col, view.end_col = start_col, end_col
  return view
end

---@param view ScratchCommentView
---@return ScratchCommentView
local function with_snippet(view)
  if view.state ~= "parked" then
    view.snippet = table.concat(
      M.text(view.bufnr, view.start_line, view.end_line, view.start_col, view.end_col),
      "\n"
    )
  end
  return view
end

---@param comments ScratchComment[]
---@return ScratchCommentView[]
local function sorted_positions(comments)
  local found = vim.iter(comments):map(locate):totable()
  table.sort(found, M.by_position)
  return found
end

---@param comment ScratchComment
local function orphaned(comment)
  return comment.state == "inactive" or (comment.state == nil and anchors.is_orphaned(comment))
end

---@return ScratchCommentView[]
function M.anchored()
  return vim.tbl_map(with_snippet, sorted_positions(store.all()))
end

---@param bufnr integer
---@return ScratchCommentView[]
function M.in_buffer(bufnr)
  return vim.tbl_map(with_snippet, sorted_positions(store.in_buffer(bufnr)))
end

---@param a ScratchLocation
---@param b ScratchLocation
local function same_location(a, b)
  return a.start_line == b.start_line
    and a.end_line == b.end_line
    and a.start_col == b.start_col
    and a.end_col == b.end_col
end

---@param bufnr integer
---@param where ScratchLocation
---@return ScratchCommentView?
function M.find_at(bufnr, where)
  for _, view in ipairs(sorted_positions(store.in_buffer(bufnr))) do
    if same_location(view, where) then
      return with_snippet(view)
    end
  end
end

---@param comment ScratchComment
---@return ScratchCommentView|ScratchComment|nil
function M.for_card(comment)
  local view = locate(comment)
  if view then
    return with_snippet(view)
  end
  if orphaned(comment) then
    return comment
  end
end

---@param view ScratchCommentView
---@return integer index
---@return integer total
function M.number_in_source(view)
  local in_source = sorted_positions(vim.tbl_filter(function(comment)
    return comment.source_name == view.source_name
  end, store.all()))
  for index, candidate in ipairs(in_source) do
    if candidate.id == view.id then
      return index, #in_source
    end
  end
  return 0, #in_source
end

---@return ScratchComment[]
function M.orphans()
  return vim.tbl_filter(orphaned, store.all())
end

return M
