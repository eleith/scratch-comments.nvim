local M = {}

---@param text string
---@return boolean
function M.copy(text)
  local ok, written = pcall(function()
    return vim.fn.has("clipboard") == 1 and vim.fn.setreg("+", text) == 0
  end)
  return ok and written == true
end

return M
