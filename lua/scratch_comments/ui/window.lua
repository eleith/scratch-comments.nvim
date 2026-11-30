local frame = require("scratch_comments.ui.frame")
local notify = require("scratch_comments.ui.notify")

local M = {}

local mode_names = {
  n = "NORMAL",
  i = "INSERT",
  v = "VISUAL",
  V = "VISUAL",
  ["\22"] = "VISUAL",
  c = "COMMAND",
  R = "REPLACE",
}

---@class ScratchCommentWindow
---@field id? string unset until a new comment is saved
---@field bufnr? integer
---@field source_name? string
---@field line integer
---@field source_win integer
---@field comment_win? integer
---@field on_close? fun()
---@field on_saved? fun()

---@type { record: ScratchCommentWindow, panes: ScratchFramePanes }?
local current
local changing_card = false

-- Opening or closing a frame can synchronously run user autocmds.
---@generic T
---@param change fun(): T
---@return T?
local function transition(change)
  if changing_card then
    return nil
  end
  changing_card = true
  local ok, result = pcall(change)
  changing_card = false
  if not ok then
    error(result, 0)
  end
  return result
end

-- A quickfix row with no source location still edits in the file area, while
-- closing its card returns focus to the list.
---@param record ScratchCommentWindow
---@return integer?
local function editing_window(record)
  local source = record.source_win
  if
    vim.api.nvim_win_is_valid(source)
    and vim.bo[vim.api.nvim_win_get_buf(source)].buftype ~= "quickfix"
  then
    return source
  end
  local file_win, other_win
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative == "" then
      local bufnr = vim.api.nvim_win_get_buf(win)
      if record.source_name and vim.api.nvim_buf_get_name(bufnr) == record.source_name then
        return win
      end
      if vim.bo[bufnr].buftype == "" then
        file_win = file_win or win
      elseif vim.bo[bufnr].buftype ~= "quickfix" then
        other_win = other_win or win
      end
    end
  end
  if file_win or other_win then
    return file_win or other_win
  end
  -- Quickfix cannot provide a source area on its own. Make one if there is
  -- room; otherwise keep the list usable rather than drawing over it.
  if not pcall(function()
    vim.cmd("aboveleft new")
  end) then
    notify.warn("Make room for an editing window to open this comment")
    return nil
  end
  return vim.api.nvim_get_current_win()
end

-- Close the owned frame even if its editor window now shows another buffer.
---@param restore_focus? boolean
local function dismiss(restore_focus)
  if not current then
    return true
  end
  local record, panes = current.record, current.panes
  if restore_focus then
    return panes.close()
  end
  -- A command replacing the card (e.g. :CommentExport!) owns the next focus.
  local on_close = record.on_close
  record.on_close = nil
  local closed = panes.close()
  if not closed then
    record.on_close = on_close
  end
  return closed
end

---@param spec ScratchFrame
---@param record ScratchCommentWindow
---@return integer? comment_win
local function open_card(spec, record)
  local save = assert(spec.on_save)
  spec.on_close = function()
    if current and current.record == record then
      current = nil
    end
    if record.on_close then
      record.on_close()
    end
  end
  local source_buffer_name = record.source_name
    or (record.bufnr and vim.api.nvim_buf_get_name(record.bufnr))
    or "comment"
  local source_name = vim.fn.fnamemodify(source_buffer_name, ":t")
  spec.comment_name = source_name .. ":" .. record.line .. " [comment]"
  local parent = editing_window(record)
  if not parent then
    return nil
  end
  local panes = frame.open(spec, parent)
  local comment_win, comment_buf = panes.comment_win, panes.comment_buf
  record.comment_win = comment_win
  current = { record = record, panes = panes }

  local function show_mode()
    if vim.api.nvim_win_is_valid(comment_win) then
      local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
      local name = mode_names[mode] or "NORMAL"
      vim.api.nvim_win_set_config(comment_win, {
        title = " " .. (spec.comment_title or "comment") .. " [" .. name .. "] ",
        title_pos = "center",
      })
      vim.cmd.redraw()
    end
  end
  show_mode()
  vim.api.nvim_create_autocmd("ModeChanged", { buffer = comment_buf, callback = show_mode })

  for _, buf in ipairs({ comment_buf, panes.context_buf }) do
    vim.keymap.set("n", "<Esc>", function()
      if not transition(panes.close) then
        notify.warn("Save with :w, or discard with :q!")
      end
    end, { buffer = buf, desc = "Close the comment window" })
  end

  vim.bo[comment_buf].buftype = "acwrite"
  if spec.comment == "" then
    vim.cmd.startinsert()
  end
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = comment_buf,
    callback = function()
      local lines = vim.api.nvim_buf_get_lines(comment_buf, 0, -1, false)
      local text = vim.trim(table.concat(lines, "\n"))
      local result, reason = save(text)
      if not result then
        error(reason or "Could not save the comment", 0)
      end
      vim.bo[comment_buf].modified = false
      if result ~= "unchanged" and record.on_saved then
        record.on_saved()
      end
      if result == "deleted" then
        vim.schedule(function()
          transition(panes.close)
        end)
      end
    end,
  })
  return comment_win
end

---@param spec ScratchFrame
---@param record ScratchCommentWindow
---@return integer? comment_win
function M.open(spec, record)
  return transition(function()
    if not dismiss() then
      notify.warn("Save or discard the comment first")
      return nil
    end
    return open_card(spec, record)
  end)
end

---@param restore_focus? boolean return focus to the original window on close
---@return boolean closed
function M.close(restore_focus)
  return transition(function()
    return dismiss(restore_focus)
  end) == true
end

---@return ScratchCommentWindow? window the owned card, even if its editor displays another buffer
function M.current()
  if current and vim.api.nvim_win_is_valid(current.panes.comment_win) then
    return current.record
  end
end

---@param bufnr integer
---@return boolean
function M.is_card_buffer(bufnr)
  local panes = current and current.panes
  return panes ~= nil and (bufnr == panes.comment_buf or bufnr == panes.context_buf)
end

return M
