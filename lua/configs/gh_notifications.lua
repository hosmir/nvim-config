-- GitHub notifications inbox, like https://github.com/notifications
-- Uses the `gh` CLI (must be logged in). Open with <leader>gn or :GhNotifications

local M = {}

local ns = vim.api.nvim_create_namespace "gh_notifications"

local state = {
  show_all = false, -- false: unread only, true: unread + read
  participating = false, -- only threads you're directly involved in
  group_by_repo = true,
  items = {},
  line_items = {},
  loading = false,
  err = nil,
  buf = nil,
  win = nil,
}

local ICONS = {
  PullRequest = "\u{f407}",
  Issue = "\u{f41b}",
  Release = "\u{f412}",
  Discussion = "\u{f442}",
  Commit = "\u{f417}",
  CheckSuite = "\u{f421}",
}
local DEFAULT_ICON = "\u{f0f3}"

local REASONS = {
  review_requested = { "Review requested", "DiagnosticWarn" },
  approval_requested = { "Approval requested", "DiagnosticWarn" },
  assign = { "Assigned", "DiagnosticWarn" },
  mention = { "Mentioned", "DiagnosticInfo" },
  team_mention = { "Team mentioned", "DiagnosticInfo" },
  author = { "Author", "Comment" },
  comment = { "Comment", "Comment" },
  subscribed = { "Subscribed", "Comment" },
  manual = { "Subscribed", "Comment" },
  state_change = { "State change", "Comment" },
  ci_activity = { "CI activity", "DiagnosticError" },
  security_alert = { "Security alert", "DiagnosticError" },
  invitation = { "Invitation", "DiagnosticHint" },
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function gh(args, cb)
  local cmd = { "gh" }
  vim.list_extend(cmd, args)
  vim.system(cmd, { text = true }, function(r)
    vim.schedule(function()
      cb(r.code == 0, r.stdout or "", r.stderr or "")
    end)
  end)
end

-- ISO 8601 UTC -> unix timestamp
local function parse_iso(iso)
  if type(iso) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = iso:match "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)"
  if not y then
    return nil
  end
  local local_ts = os.time { year = y, month = mo, day = d, hour = h, min = mi, sec = s, isdst = false }
  local now = os.time()
  local utc_offset = now - os.time(os.date("!*t", now))
  return local_ts + utc_offset
end

-- "5m ago" / "3h ago" / "2d ago", else DD-MM-YYYY
local function fmt_time(iso)
  local ts = parse_iso(iso)
  if not ts then
    return ""
  end
  local diff = os.time() - ts
  if diff < 60 then
    return "just now"
  elseif diff < 3600 then
    return math.floor(diff / 60) .. "m ago"
  elseif diff < 86400 then
    return math.floor(diff / 3600) .. "h ago"
  elseif diff < 7 * 86400 then
    return math.floor(diff / 86400) .. "d ago"
  end
  return os.date("%d-%m-%Y", ts)
end

-- Truncate/pad a string to an exact display width
local function fit(s, width)
  s = s or ""
  if width <= 0 then
    return ""
  end
  local w = vim.fn.strdisplaywidth(s)
  if w <= width then
    return s .. string.rep(" ", width - w)
  end
  local out, cur = {}, 0
  for _, ch in ipairs(vim.fn.split(s, "\\zs")) do
    local cw = vim.fn.strdisplaywidth(ch)
    if cur + cw > width - 1 then
      break
    end
    table.insert(out, ch)
    cur = cur + cw
  end
  return table.concat(out) .. "…" .. string.rep(" ", width - 1 - cur)
end

local function pr_number(item)
  return item.type == "PullRequest" and item.url and item.url:match "/pulls/(%d+)$"
end

-- Resolve the browser URL for a notification
local function web_url(item, cb)
  local repo_url = "https://github.com/" .. item.repo
  local u = item.url
  if u then
    local kind, rest = u:match "^https://api%.github%.com/repos/[^/]+/[^/]+/(%w+)/(.+)$"
    if kind == "pulls" then
      return cb(repo_url .. "/pull/" .. rest)
    elseif kind == "issues" then
      return cb(repo_url .. "/issues/" .. rest)
    elseif kind == "commits" then
      return cb(repo_url .. "/commit/" .. rest)
    end
    -- Releases etc: ask the API for the html_url
    gh({ "api", u, "--jq", ".html_url" }, function(ok, out)
      out = vim.trim(out)
      cb((ok and out:match "^https?://") and out or repo_url)
    end)
    return
  end
  if item.type == "Discussion" then
    return cb(repo_url .. "/discussions")
  elseif item.type == "CheckSuite" then
    return cb(repo_url .. "/actions")
  end
  cb(repo_url)
end

---------------------------------------------------------------------------
-- rendering
---------------------------------------------------------------------------

local function sorted_items()
  local items = vim.deepcopy(state.items)
  table.sort(items, function(a, b)
    return (a.updated_at or "") > (b.updated_at or "")
  end)
  return items
end

local function render()
  local buf, win = state.buf, state.win
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local width = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 100

  local lines, hls = {}, {}
  state.line_items = {}

  -- segments: list of { text, hl? }; builds a line and records highlight ranges
  local function add(segments, item)
    local text, col = "", 0
    for _, seg in ipairs(segments) do
      if seg[2] then
        table.insert(hls, { #lines, col, col + #seg[1], seg[2] })
      end
      text = text .. seg[1]
      col = col + #seg[1]
    end
    table.insert(lines, text)
    if item then
      state.line_items[#lines] = item
    end
  end

  local unread = 0
  for _, it in ipairs(state.items) do
    if it.unread then
      unread = unread + 1
    end
  end

  add {
    { " GitHub Notifications", "Title" },
    { "   " .. (state.show_all and "All" or "Unread"), "Special" },
    { string.format("  ·  %d unread", unread), unread > 0 and "DiagnosticWarn" or "Comment" },
    { state.participating and "  ·  participating only" or "", "Special" },
    { state.loading and "  ·  loading…" or "", "Comment" },
  }
  add {
    {
      " <CR> open  o open PR in nvim  m mark read  d done  u unsubscribe  M mark all read",
      "Comment",
    },
  }
  add {
    { " a all/unread  p participating  g group by repo/date  R refresh  q close", "Comment" },
  }
  if state.err then
    add { { " ⚠ " .. state.err, "DiagnosticError" } }
  end
  add {}

  local items = sorted_items()
  if #items == 0 and not state.loading then
    add { { state.show_all and "  No notifications." or "  All caught up! 🎉", "Comment" } }
  end

  local time_w, reason_w = 11, 19
  local function item_line(it, show_repo)
    local reason = REASONS[it.reason] or { ((it.reason or ""):gsub("_", " ")), "Comment" }
    local num = pr_number(it) or (it.url and it.url:match "/issues/(%d+)$")
    local prefix = show_repo and (it.repo .. " ") or ""
    local title_w = math.max(10, width - 6 - reason_w - time_w - 2)
    local title_txt = (num and ("#" .. num .. " ") or "") .. (it.title or "")
    local base_hl = it.unread and "Normal" or "Comment"
    add({
      { it.unread and "  ● " or "    ", "DiagnosticInfo" },
      { (ICONS[it.type] or DEFAULT_ICON) .. " ", it.unread and "Function" or "Comment" },
      { fit(prefix .. title_txt, title_w), base_hl },
      { "  " .. fit(reason[1], reason_w), it.unread and reason[2] or "Comment" },
      { fit(fmt_time(it.updated_at), time_w), "Comment" },
    }, it)
    -- dim the repo prefix in date mode
    if show_repo then
      local l = hls[#hls - 2]
      table.insert(hls, { l[1], l[2], l[2] + #prefix, "Directory", 200 })
    end
  end

  if state.group_by_repo then
    local order, groups = {}, {}
    for _, it in ipairs(items) do
      if not groups[it.repo] then
        groups[it.repo] = {}
        table.insert(order, it.repo)
      end
      table.insert(groups[it.repo], it)
    end
    for _, repo in ipairs(order) do
      add { { "  " .. repo, "Directory" } }
      for _, it in ipairs(groups[repo]) do
        item_line(it, false)
      end
      add {}
    end
  else
    for _, it in ipairs(items) do
      item_line(it, true)
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4], priority = h[5] })
  end
end

---------------------------------------------------------------------------
-- data
---------------------------------------------------------------------------

local JQ = ".[] | {id, unread, reason, updated_at, repo: .repository.full_name,"
  .. " title: .subject.title, type: .subject.type, url: .subject.url}"

function M.refresh()
  state.loading, state.err = true, nil
  render()
  local args = { "api", "-X", "GET", "notifications", "--jq", JQ }
  if state.show_all then
    -- read + unread: just the latest 100, like GitHub's first pages
    vim.list_extend(args, { "-f", "all=true", "-f", "per_page=100" })
  else
    vim.list_extend(args, { "--paginate", "-f", "per_page=100" })
  end
  if state.participating then
    vim.list_extend(args, { "-f", "participating=true" })
  end
  gh(args, function(ok, out, err)
    state.loading = false
    if not ok then
      state.err = vim.trim(err) ~= "" and vim.trim(err) or "gh api notifications failed"
      return render()
    end
    local items = {}
    for _, l in ipairs(vim.split(out, "\n", { trimempty = true })) do
      local okj, it = pcall(vim.json.decode, l, { luanil = { object = true, array = true } })
      if okj and it then
        table.insert(items, it)
      end
    end
    state.items = items
    render()
    -- put the cursor on the first notification if it's on a header line
    if state.win and vim.api.nvim_win_is_valid(state.win) then
      local l = vim.api.nvim_win_get_cursor(state.win)[1]
      if not state.line_items[l] then
        for n = 1, vim.api.nvim_buf_line_count(state.buf) do
          if state.line_items[n] then
            vim.api.nvim_win_set_cursor(state.win, { n, 0 })
            break
          end
        end
      end
    end
  end)
end

---------------------------------------------------------------------------
-- actions
---------------------------------------------------------------------------

local function items_in_range(l1, l2)
  local out = {}
  for l = math.min(l1, l2), math.max(l1, l2) do
    if state.line_items[l] then
      table.insert(out, state.line_items[l])
    end
  end
  return out
end

local function cursor_items()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    local l1, l2 = vim.fn.line "v", vim.fn.line "."
    vim.api.nvim_feedkeys(vim.keycode "<Esc>", "nx", false)
    return items_in_range(l1, l2)
  end
  local l = vim.api.nvim_win_get_cursor(0)[1]
  return items_in_range(l, l)
end

local function mark_read(items)
  for _, it in ipairs(items) do
    if it.unread then
      gh({ "api", "-X", "PATCH", "notifications/threads/" .. it.id }, function(ok, _, err)
        if ok then
          it.unread = false
          for _, s in ipairs(state.items) do
            if s.id == it.id then
              s.unread = false
            end
          end
          render()
        else
          vim.notify("Mark read failed: " .. err, vim.log.levels.ERROR)
        end
      end)
    end
  end
end

local function mark_done(items)
  for _, it in ipairs(items) do
    gh({ "api", "-X", "DELETE", "notifications/threads/" .. it.id }, function(ok, _, err)
      if ok then
        state.items = vim.tbl_filter(function(s)
          return s.id ~= it.id
        end, state.items)
        render()
      else
        vim.notify("Mark done failed: " .. err, vim.log.levels.ERROR)
      end
    end)
  end
end

local function unsubscribe(items)
  for _, it in ipairs(items) do
    gh({ "api", "-X", "DELETE", "notifications/threads/" .. it.id .. "/subscription" }, function(ok, _, err)
      if ok then
        vim.notify("Unsubscribed: " .. (it.title or it.id))
      else
        vim.notify("Unsubscribe failed: " .. err, vim.log.levels.ERROR)
      end
    end)
  end
  mark_done(items)
end

local function mark_all_read()
  if vim.fn.confirm("Mark ALL notifications as read?", "&Yes\n&No", 2) ~= 1 then
    return
  end
  gh({ "api", "-X", "PUT", "notifications", "-F", "read=true" }, function(ok, _, err)
    if ok then
      for _, it in ipairs(state.items) do
        it.unread = false
      end
      render()
    else
      vim.notify("Mark all read failed: " .. err, vim.log.levels.ERROR)
    end
  end)
end

local function open_browser()
  local it = cursor_items()[1]
  if not it then
    return
  end
  web_url(it, function(url)
    vim.ui.open(url)
  end)
  mark_read { it }
end

local function open_in_nvim()
  local it = cursor_items()[1]
  if not it then
    return
  end
  local num = pr_number(it)
  if not num then
    vim.notify("Not a pull request — use <CR> to open in the browser", vim.log.levels.INFO)
    return
  end
  mark_read { it }
  M.close()
  vim.cmd(string.format("PR %s#%s", it.repo, num))
end

---------------------------------------------------------------------------
-- window
---------------------------------------------------------------------------

function M.close()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    vim.api.nvim_win_close(state.win, true)
  end
  state.win = nil
end

function M.open()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    vim.api.nvim_set_current_win(state.win)
    return
  end

  if not (state.buf and vim.api.nvim_buf_is_valid(state.buf)) then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].buftype = "nofile"
    vim.bo[state.buf].bufhidden = "hide"
    vim.bo[state.buf].filetype = "gh_notifications"
    vim.bo[state.buf].modifiable = false
  end
  local buf = state.buf

  local width = math.floor(vim.o.columns * 0.85)
  local height = math.floor(vim.o.lines * 0.8)
  state.win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " \u{f0f3} Notifications ",
    title_pos = "center",
  })
  local win = state.win
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].scrollbind = false
  vim.wo[win].cursorbind = false

  local o = { buffer = buf, nowait = true, silent = true }
  local function map(modes, lhs, fn)
    vim.keymap.set(modes, lhs, fn, o)
  end
  map("n", "<CR>", open_browser)
  map("n", "o", open_in_nvim)
  map({ "n", "x" }, "m", function()
    mark_read(cursor_items())
  end)
  map({ "n", "x" }, "d", function()
    mark_done(cursor_items())
  end)
  map({ "n", "x" }, "u", function()
    unsubscribe(cursor_items())
  end)
  map("n", "M", mark_all_read)
  map("n", "a", function()
    state.show_all = not state.show_all
    M.refresh()
  end)
  map("n", "p", function()
    state.participating = not state.participating
    M.refresh()
  end)
  map("n", "g", function()
    state.group_by_repo = not state.group_by_repo
    render()
  end)
  map("n", "R", M.refresh)
  map("n", "q", M.close)
  map("n", "<Esc>", M.close)
  -- jump between notifications, skipping headers
  map("n", "j", function()
    local l = vim.api.nvim_win_get_cursor(0)[1]
    for n = l + 1, vim.api.nvim_buf_line_count(buf) do
      if state.line_items[n] then
        return vim.api.nvim_win_set_cursor(0, { n, 0 })
      end
    end
  end)
  map("n", "k", function()
    local l = vim.api.nvim_win_get_cursor(0)[1]
    for n = l - 1, 1, -1 do
      if state.line_items[n] then
        return vim.api.nvim_win_set_cursor(0, { n, 0 })
      end
    end
  end)

  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(M.close)
    end,
  })

  render()
  M.refresh()
end

function M.setup()
  vim.api.nvim_create_user_command("GhNotifications", M.open, { desc = "GitHub notifications" })
  vim.keymap.set("n", "<leader>gn", M.open, { desc = "GitHub notifications" })
end

return M
