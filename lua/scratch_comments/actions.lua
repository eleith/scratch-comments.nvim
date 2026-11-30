local comments = require("scratch_comments.comments")
local location = require("scratch_comments.location")
local paths = require("scratch_comments.paths")
local store = require("scratch_comments.model.store")
local views = require("scratch_comments.model.views")
local notify = require("scratch_comments.ui.notify")
local card = require("scratch_comments.ui.card")
local signs = require("scratch_comments.ui.signs")
local window = require("scratch_comments.ui.window")

local M = {}

---@param bufnr integer
---@param start_line integer
---@param end_line integer
---@param start_col? integer
---@param end_col? integer
---@return ScratchCommentView?
local function find_anchor(bufnr, start_line, end_line, start_col, end_col)
  return vim.iter(views.in_buffer(bufnr)):find(function(view)
    return view.start_line == start_line
      and view.end_line == end_line
      and view.start_col == start_col
      and view.end_col == end_col
  end)
end

---@param first integer
---@param last integer
---@return ScratchLocation
local function line_range(first, last)
  return { start_line = math.min(first, last), end_line = math.max(first, last) }
end

---@param mode string active Visual mode
---@return ScratchLocation
local function visual_range(mode)
  local from, to = vim.fn.getpos("v"), vim.fn.getpos(".")
  if mode ~= "v" then
    return line_range(from[2], to[2]) -- Linewise and blockwise selections use whole lines.
  end

  -- Respect 'selection' and distinguish end-of-line from column zero.
  local region = vim.fn.getregionpos(from, to, { eol = true })
  local first, last = region[1][1], region[#region][2]
  local last_line = vim.fn.getline(last[2])
  local col = math.min(last[3], #last_line)
  return {
    start_line = first[2],
    end_line = last[2],
    start_col = math.max(0, first[3] - 1),
    end_col = col == 0 and 0 or col + vim.str_utf_end(last_line, col),
  }
end

---@param id string
---@param text string
---@return ScratchSaveResult? result
---@return string? reason
local function save_existing(id, text)
  local comment = vim.iter(store.all()):find(function(candidate)
    return candidate.id == id
  end)
  if not comment then
    return nil, "This comment is gone; nothing was saved"
  end
  if text == "" then
    comments.delete(comment)
    notify.info("Deleted comment")
    return "deleted"
  end
  comments.edit(id, text)
  notify.info("Updated comment")
  return "saved"
end

---@param view ScratchComment|ScratchCommentView
---@param source_win integer
---@param on_close? fun()
---@param on_saved? fun()
---@return integer? comment_win
function M.show(view, source_win, on_close, on_saved)
  local frame
  if view.start_line then
    frame = card.of(view --[[@as ScratchCommentView]])
  else
    frame = card.of_orphan(view)
  end
  frame.on_save = function(text)
    return save_existing(view.id, text)
  end
  return window.open(frame, {
    id = view.id,
    bufnr = view.bufnr,
    source_name = view.source_name,
    line = view.start_line or view.last_location.start_line,
    source_win = source_win,
    on_close = on_close,
    on_saved = on_saved,
  })
end

-- Opens an editor for a comment that does not exist yet; it is created when
-- the window is first saved.
---@param bufnr integer
---@param file_path string
---@param where ScratchLocation
local function edit_new(bufnr, file_path, where)
  local source_tick = vim.api.nvim_buf_get_changedtick(bufnr)
  ---@type ScratchComment?
  local added
  ---@type ScratchCommentWindow
  local record = {
    bufnr = bufnr,
    line = where.start_line,
    source_win = vim.api.nvim_get_current_win(),
    on_saved = function()
      if added then
        require("scratch_comments.list").refresh_comment(added.id)
      end
    end,
  }
  window.open({
    title = location.title(file_path, where),
    context = views.text(bufnr, where.start_line, where.end_line, where.start_col, where.end_col),
    filetype = vim.bo[bufnr].filetype,
    comment = "",
    on_save = function(text)
      if added then
        return save_existing(added.id, text)
      end
      if text == "" then
        return "unchanged"
      end
      if not vim.api.nvim_buf_is_loaded(bufnr) then
        return nil, "The comment source is no longer loaded"
      end
      if vim.api.nvim_buf_get_changedtick(bufnr) ~= source_tick then
        return nil, "The comment source changed. Copy draft, :q!, reopen."
      end
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name == "" then
        return nil, "The source buffer no longer has a name"
      end
      added = comments.add({
        bufnr = bufnr,
        comment = text,
        file_path = name,
        relative_path = paths.display_path(name),
      }, where)
      record.id = added.id
      notify.info("Added comment")
      return "saved"
    end,
  }, record)
end

---@param where ScratchLocation
local function comment_at(where)
  local bufnr = vim.api.nvim_get_current_buf()
  if window.is_card_buffer(bufnr) then
    notify.warn("Open comments from a source buffer or the comment list")
    return
  end
  if vim.bo[bufnr].buftype == "quickfix" then
    if not require("scratch_comments.list").edit_selected() then
      notify.warn("Not a Scratch Comments list")
    end
    return
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    notify.warn("Save the buffer before commenting on it")
    return
  end

  local existing =
    find_anchor(bufnr, where.start_line, where.end_line, where.start_col, where.end_col)
  if existing then
    M.show(existing, vim.api.nvim_get_current_win(), nil, function()
      require("scratch_comments.list").refresh_comment(existing.id)
    end)
    return
  end

  edit_new(bufnr, name, where)
end

---@param start_line integer
---@param end_line integer
function M.comment(start_line, end_line)
  comment_at(line_range(start_line, end_line))
end

---@return boolean handled whether there was an active Visual selection
function M.comment_selection()
  local mode = vim.fn.mode()
  if mode ~= "v" and mode ~= "V" and mode ~= "\22" then
    return false
  end
  local where = visual_range(mode)
  vim.cmd("normal! \27")
  comment_at(where)
  return true
end

---@param on? boolean
function M.toggle(on)
  if on == nil then
    on = not signs.is_visible()
  end
  comments.show_signs(on)
end

function M.clear()
  if not window.close() then
    notify.warn("Save or discard the comment first")
    return
  end
  comments.clear()
  require("scratch_comments.list").clear()
  notify.info("Cleared comments")
end

return M
