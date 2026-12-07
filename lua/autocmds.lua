require "nvchad.autocmds"

-- Floating windows inherit 'scrollbind'/'cursorbind' from the window they were
-- opened from (e.g. pr.nvim's side-by-side diff), so scrolling a popup would
-- scroll the diff too. Floats should always scroll independently.
vim.api.nvim_create_autocmd({ "WinNew", "WinEnter", "BufWinEnter" }, {
  group = vim.api.nvim_create_augroup("FloatNoScrollbind", { clear = true }),
  callback = function()
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      vim.wo[win].scrollbind = false
      vim.wo[win].cursorbind = false
    end
  end,
})
