local actions = require("scratch_comments.actions")
local anchors = require("scratch_comments.model.anchors")
local comments = require("scratch_comments.comments")
local store = require("scratch_comments.model.store")
local notify = require("scratch_comments.ui.notify")
local quickfix = require("scratch_comments.ui.quickfix")
local window = require("scratch_comments.ui.window")
local views = require("scratch_comments.model.views")

local M = {}

local list_id
local list_bufnr
local list_win
local list_tab
local active_filter
---@class ScratchJump
---@field comment_id string
---@field source_buf integer
---@field source_win integer
---@field list_id integer
---@field list_win integer
---@field list_row integer

---@type ScratchJump?
local pending_jump
local refresh
local bind_list

---@param comment ScratchComment|ScratchCommentView
---@return string
local function haystack(comment)
  return table.concat({ comment.relative_path, comment.comment, comment.snippet or "" }, " ")
end

-- Keeps the comments that fuzzy match, in the order they were listed.
---@generic T: ScratchComment
---@param entries T[]
---@param filter string
---@return T[]
local function matching(entries, filter)
  local candidates = {}
  for index, comment in ipairs(entries) do
    table.insert(candidates, { index = index, text = haystack(comment) })
  end
  local kept = {}
  for _, candidate in ipairs(vim.fn.matchfuzzy(candidates, filter, { key = "text" })) do
    kept[candidate.index] = true
  end

  local matched = {}
  for index, comment in ipairs(entries) do
    if kept[index] then
      table.insert(matched, comment)
    end
  end
  return matched
end

---@param filter? string
---@return ScratchCommentView[], ScratchComment[]
local function filtered(filter)
  local anchored, orphans = views.anchored(), views.orphans()
  if filter and filter ~= "" then
    anchored, orphans = matching(anchored, filter), matching(orphans, filter)
  end
  return anchored, orphans
end

---@param id string
---@return ScratchComment?
local function by_id(id)
  return vim.iter(store.all()):find(function(comment)
    return comment.id == id
  end)
end

local function row_comment_id(item)
  local data = item and item.user_data
  if type(data) == "table" and type(data.scratch_comments_id) == "string" then
    return data.scratch_comments_id
  end
end

-- An ID survives in-place replacements; never rewrite a list with foreign rows.
---@param id integer
local function owns_list(id)
  if id ~= list_id then
    return false
  end
  local qf = vim.fn.getqflist({ id = id, items = 1 })
  if qf.id ~= id then
    return false
  end
  return vim.iter(qf.items):all(row_comment_id)
end

---@param expected_id integer?
---@return integer?
local function manager_window(expected_id)
  if
    not expected_id
    or vim.fn.getqflist({ id = 0 }).id ~= expected_id
    or not owns_list(expected_id)
  then
    return nil
  end
  if
    list_win
    and vim.api.nvim_win_is_valid(list_win)
    and vim.api.nvim_win_get_buf(list_win) == list_bufnr
  then
    return list_win
  end
  if not list_tab or not vim.api.nvim_tabpage_is_valid(list_tab) then
    return nil
  end
  -- :cclose followed by :copen can give the same list a new window/buffer.
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(list_tab)) do
    local bufnr = vim.api.nvim_win_get_buf(win)
    if
      vim.api.nvim_win_get_config(win).relative == ""
      and vim.bo[bufnr].buftype == "quickfix"
      and vim.fn.getwininfo(win)[1].loclist == 0
    then
      if bufnr ~= list_bufnr and bind_list then
        bind_list(bufnr)
      end
      list_win, list_bufnr = win, bufnr
      return win
    end
  end
end

---@return integer?, string?
local function selected()
  if vim.bo.buftype ~= "quickfix" or vim.api.nvim_get_current_win() ~= manager_window(list_id) then
    return nil
  end
  local qf = vim.fn.getqflist({ items = 1 })
  local index = vim.api.nvim_win_get_cursor(0)[1]
  return index, row_comment_id(qf.items[index])
end

---@param target ScratchJump
local function try_jump(target)
  if pending_jump ~= target then
    return
  end
  if
    vim.api.nvim_get_current_win() ~= target.source_win
    or vim.api.nvim_get_current_buf() ~= target.source_buf
  then
    pending_jump = nil
    return
  end
  local comment = by_id(target.comment_id)
  if comment and comment.state == "parked" then
    return -- source_updated() will retry after the read
  end
  pending_jump = nil
  if not comment then
    return
  end
  local line, _, col = anchors.range(comment)
  if line and comment.bufnr == target.source_buf then
    vim.api.nvim_win_set_cursor(target.source_win, { line, col or 0 })
  elseif comment.state == "inactive" or anchors.is_orphaned(comment) then
    if manager_window(target.list_id) == target.list_win then
      vim.api.nvim_set_current_win(target.list_win)
      refresh(target.comment_id, target.list_row, target.list_id)
    end
    notify.warn("This comment no longer has a location; use :Comment to edit it")
  end
end

local function jump()
  pending_jump = nil
  local index, id = selected()
  if not index then
    -- Another plugin replaced our quickfix list; leave its normal navigation usable.
    vim.cmd.cc(vim.api.nvim_win_get_cursor(0)[1])
    return
  end
  local comment = id and by_id(id)
  if not comment then
    notify.warn("This comment is gone")
    return
  end
  if comment.state ~= "parked" and not anchors.range(comment) then
    notify.warn("This comment has no source location; use :Comment to edit it")
    return
  end
  if not window.close() then
    notify.warn("Save or discard the comment first")
    return
  end
  local qf_win = vim.api.nvim_get_current_win()
  local ok = pcall(function()
    vim.cmd(index .. "cc")
  end)
  if not ok or vim.api.nvim_buf_get_name(0) ~= comment.source_name then
    notify.warn("Could not open the comment source")
    return
  end
  pending_jump = {
    comment_id = comment.id,
    source_buf = vim.api.nvim_get_current_buf(),
    source_win = vim.api.nvim_get_current_win(),
    list_id = list_id,
    list_win = qf_win,
    list_row = index,
  }
  try_jump(pending_jump)
end

-- Empty only the list we own, even if another list is current.
function M.clear()
  local id = list_id
  if id and owns_list(id) then
    -- Replacing items in history redraws the current list; empty lines do not.
    vim.fn.setqflist({}, "r", { id = id, lines = {}, efm = "%m" })
  end
end

-- Update the manager behind an open editor, without taking focus or opening
-- a list that the user already closed. Replace items in the same quickfix ID.
---@param id string
---@param index integer
---@param expected_id integer
refresh = function(id, index, expected_id)
  local qf_win = manager_window(expected_id)
  if not qf_win then
    return
  end
  local anchored, orphans = filtered(active_filter)
  local items = quickfix.items(anchored, orphans)
  vim.fn.setqflist({}, "r", { id = expected_id, items = items })
  if #items == 0 then
    vim.api.nvim_win_call(qf_win, function()
      vim.cmd.cclose()
    end)
    list_id, list_bufnr, list_win, list_tab = nil, nil, nil, nil
    return
  end
  local row = math.min(index, #items)
  for i, item in ipairs(items) do
    if item.user_data.scratch_comments_id == id then
      row = i
      break
    end
  end
  vim.api.nvim_win_set_cursor(qf_win, { row, 0 })
end

-- A card opened from a source window may also change a visible manager list.
---@param id? string
function M.refresh_comment(id)
  local qf_win = manager_window(list_id)
  if not qf_win then
    return
  end
  local row = vim.api.nvim_win_get_cursor(qf_win)[1]
  local selected_id = row_comment_id(vim.fn.getqflist({ items = 1 }).items[row])
  refresh(selected_id or id or "", row, list_id)
end

-- The source watcher reports when a parked comment reattaches or is orphaned.
---@param bufnr integer
function M.source_updated(bufnr)
  M.refresh_comment()
  local target = pending_jump
  if target and target.source_buf == bufnr then
    vim.schedule(function()
      try_jump(target)
    end)
  end
end

-- Open the card for the cursor row without jumping to its source.
---@return boolean handled true if this is our quickfix list
function M.edit_selected()
  local index, id = selected()
  if not index then
    return false
  end
  if not id or not by_id(id) then
    notify.warn("This comment is gone")
    return true
  end
  local entry = vim.iter(views.anchored()):find(function(view)
    return view.id == id
  end) or vim.iter(views.orphans()):find(function(view)
    return view.id == id
  end)
  if not entry then
    notify.warn("This comment is gone")
    return true
  end
  local qf_win = vim.api.nvim_get_current_win()
  local tab = vim.api.nvim_get_current_tabpage()
  local expected_id = list_id
  local parent_win
  local comment_win = actions.show(entry, qf_win, function()
    vim.schedule(function()
      local focused = vim.api.nvim_get_current_win()
      if
        vim.api.nvim_get_current_tabpage() == tab
        and (focused == parent_win or focused == qf_win)
        and manager_window(expected_id) == qf_win
      then
        vim.api.nvim_set_current_win(qf_win)
      end
    end)
  end, function()
    refresh(id, index, expected_id)
  end)
  if comment_win then
    parent_win = vim.api.nvim_win_get_config(comment_win).win
  end
  return true
end

-- From our quickfix list, use the cursor row (not the last-jumped quickfix
-- index). Elsewhere, an open card identifies the comment to delete.
function M.delete_selected()
  local open = window.current()
  local index, selected_id = selected()
  if vim.bo.buftype == "quickfix" and not index then
    notify.warn("Not a Scratch Comments list")
    return
  end
  local id
  if index then
    id = selected_id
  else
    id = open and open.id
  end
  if not id then
    notify.warn(index and "This comment is gone" or "No comment card open")
    return
  end
  local comment = by_id(id)
  if not comment then
    notify.warn("This comment is gone")
    return
  end
  -- Refreshing quickfix can run hooks that open another card.
  if open and open.id == id and not window.close(index == nil) then
    notify.warn("Save or discard the comment first")
    return
  end
  comments.delete(comment)
  notify.info("Deleted comment")
  if index then
    refresh(id, index, list_id)
  elseif open and open.on_saved then
    open.on_saved()
  end
end

local function escape()
  if not window.close() then
    notify.warn("Save with :w, or discard with :q!")
  end
end

bind_list = function(bufnr)
  vim.keymap.set("n", "<CR>", jump, { buffer = bufnr, desc = "Jump to comment source" })
  vim.keymap.set("n", "<Esc>", escape, { buffer = bufnr, desc = "Dismiss comment card" })
end

local group = vim.api.nvim_create_augroup("scratch_comments_list", { clear = true })

vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave", "BufUnload" }, {
  group = group,
  callback = function(args)
    -- Returning to the source later should not revive an abandoned jump.
    if
      pending_jump
      and args.buf == pending_jump.source_buf
      and (args.event == "BufUnload" or vim.api.nvim_get_current_win() == pending_jump.source_win)
    then
      pending_jump = nil
    end
  end,
})

vim.api.nvim_create_autocmd({ "WinEnter", "BufWinEnter" }, {
  group = group,
  callback = function()
    if vim.bo.buftype == "quickfix" and vim.api.nvim_get_current_tabpage() == list_tab then
      manager_window(list_id)
    end
  end,
})

-- Open the quickfix list without moving the source cursor or showing a card.
---@param filter? string only comments matching this
function M.open(filter)
  if not window.close() then
    notify.warn("Save or discard the comment first")
    return
  end
  pending_jump = nil
  active_filter = filter
  local anchored, orphans = filtered(filter)
  if #anchored + #orphans == 0 then
    local qf_win = manager_window(list_id)
    if qf_win then
      M.clear()
      vim.api.nvim_win_call(qf_win, function()
        vim.cmd.cclose()
      end)
    end
    list_id, list_bufnr, list_win, list_tab = nil, nil, nil, nil
    notify.info("No comments")
    return false
  end
  list_id = quickfix.list(anchored, orphans)
  list_bufnr = vim.api.nvim_get_current_buf()
  list_win = vim.api.nvim_get_current_win()
  list_tab = vim.api.nvim_get_current_tabpage()
  bind_list(list_bufnr)
  return true
end

return M
