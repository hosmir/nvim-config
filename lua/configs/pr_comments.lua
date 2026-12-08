-- All-comments overview for pr.nvim.
-- Opens a dedicated tab listing every review (approve / changes requested),
-- general conversation comment, inline thread and pending comment on the
-- current PR. <CR> on an inline comment jumps to it in the diff.

local M = {}

local ns = vim.api.nvim_create_namespace "pr_comments_overview"
local marker_ns = vim.api.nvim_create_namespace "pr_comment_markers"

-- Inline markers in the diff: "💬 @author: first line… (+N replies)" at the
-- end of each commented line, plus a highlighted line number. Drawn every
-- time pr.nvim redraws its own comment signs.
function M.draw_markers()
  local review = require "pr.review"
  local threads = require "pr.threads"
  local cur = review.current
  if not cur then
    return
  end
  local file = cur.files[cur.file_index]
  if not file then
    return
  end

  local suffix = "HEAD: " .. file
  local buf
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b):sub(-#suffix) == suffix then
      buf = b
      break
    end
  end
  if not buf then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, marker_ns, 0, -1)

  local maps = cur.line_maps and cur.line_maps[file]
  local reverse = maps and maps.right_reverse

  -- Count replies per root so only roots get a marker
  local reply_count = {}
  for _, t in ipairs(threads.threads or {}) do
    if t.in_reply_to then
      reply_count[t.in_reply_to] = (reply_count[t.in_reply_to] or 0) + 1
    end
  end

  -- Group roots by display line
  local by_line = {}
  for _, t in ipairs(threads.get_current_file_threads()) do
    if t.line and not t.in_reply_to then
      local dl = (reverse and reverse[t.line]) or t.line
      by_line[dl] = by_line[dl] or {}
      table.insert(by_line[dl], t)
    end
  end

  local nlines = vim.api.nvim_buf_line_count(buf)
  for dl, list in pairs(by_line) do
    if dl >= 1 and dl <= nlines then
      local t = list[1]
      local first = vim.trim(((t.body or ""):gsub("\r", "")):match "[^\n]*" or "")
      if #first > 60 then
        first = first:sub(1, 57) .. "…"
      end
      local replies = 0
      for _, x in ipairs(list) do
        replies = replies + (reply_count[x.id] or 0)
      end
      local extra = {}
      if #list > 1 then
        table.insert(extra, (#list - 1) .. " more")
      end
      if replies > 0 then
        table.insert(extra, replies .. (replies == 1 and " reply" or " replies"))
      end
      local text = string.format(
        "  %s %s: %s%s  ⏎ ",
        t.pending and "📝" or "💬",
        t.pending and "pending" or ("@" .. (t.author or "?")),
        first,
        #extra > 0 and ("  (" .. table.concat(extra, ", ") .. ")") or ""
      )
      local hl = t.pending and "DiagnosticVirtualTextWarn" or "DiagnosticVirtualTextInfo"
      pcall(vim.api.nvim_buf_set_extmark, buf, marker_ns, dl - 1, 0, {
        virt_text = { { text, hl } },
        virt_text_pos = "eol",
        number_hl_group = t.pending and "DiagnosticWarn" or "DiagnosticInfo",
        priority = 200,
      })
    end
  end
end

-- Hook pr.nvim's comment-sign redraw so our markers stay in sync
function M.setup_markers()
  local threads = require "pr.threads"
  if threads._markers_patched then
    return
  end
  threads._markers_patched = true
  local orig = threads.show_all_comments
  threads.show_all_comments = function(...)
    orig(...)
    pcall(M.draw_markers)
  end
end

-- ISO 8601 -> DD-MM-YYYY
local function fmt_date(iso)
  if type(iso) ~= "string" then
    return nil
  end
  local y, m, d = iso:match "^(%d+)-(%d+)-(%d+)"
  return y and string.format("%s-%s-%s", d, m, y) or nil
end
M.fmt_date = fmt_date

-- pr.nvim formats dates as MM-DD-YYYY via a file-local `format_date` in
-- review.lua and picker.lua. Swap that local for ours (shared by every
-- closure in the file) so the PR list and PR info popup use DD-MM-YYYY.
function M.patch_date_format()
  local targets = {
    { require "pr.review", "show_pr_info" },
    { require "pr.picker", "_telescope_prs" },
  }
  for _, t in ipairs(targets) do
    local fn = t[1][t[2]]
    for i = 1, math.huge do
      local name = fn and debug.getupvalue(fn, i)
      if not name then
        break
      end
      if name == "format_date" then
        debug.setupvalue(fn, i, fmt_date)
        break
      end
    end
  end
end

local function body_lines(body, indent)
  local out = {}
  body = (body or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if body:match "^%s*$" then
    return out
  end
  for _, l in ipairs(vim.split(body, "\n")) do
    table.insert(out, indent .. l)
  end
  return out
end

local review_state = {
  APPROVED = { "✓ APPROVED", "DiagnosticOk" },
  CHANGES_REQUESTED = { "✗ CHANGES REQUESTED", "DiagnosticError" },
  COMMENTED = { "● COMMENTED", "DiagnosticInfo" },
  DISMISSED = { "○ DISMISSED", "Comment" },
  PENDING = { "… PENDING", "DiagnosticWarn" },
}

-- Fetch fresh data: reviews + conversation comments, and all inline comments (paginated)
local function fetch(cur, cb)
  local async = require "pr.async"
  local repo = cur.owner .. "/" .. cur.repo
  local results, pending = {}, 2

  local function done()
    pending = pending - 1
    if pending == 0 then
      cb(results)
    end
  end

  async.run_json(
    string.format("gh pr view %d --repo %s --json title,reviews,comments", cur.number, repo),
    function(data, err)
      results.pr, results.pr_err = data, err
      done()
    end
  )

  local jq = ".[] | {id, path, line, original_line, body, created_at, in_reply_to_id, user: .user.login}"
  async.run(
    string.format("gh api --paginate repos/%s/pulls/%d/comments --jq '%s'", repo, cur.number, jq),
    function(out, err)
      results.inline_err = err
      results.inline = {}
      for _, l in ipairs(vim.split(out or "", "\n", { trimempty = true })) do
        local ok, c = pcall(vim.json.decode, l, { luanil = { object = true, array = true } })
        if ok then
          table.insert(results.inline, c)
        end
      end
      done()
    end
  )
end

local function render(buf, cur, data)
  local lines, hls, targets = {}, {}, {}

  local function add(text, hl, target)
    table.insert(lines, text)
    if hl then
      table.insert(hls, { #lines - 1, hl })
    end
    if target then
      targets[#lines] = target
    end
  end

  local pr = data.pr or {}
  local reviews = vim.tbl_filter(function(r)
    return (r.body and r.body ~= "") or r.state == "APPROVED" or r.state == "CHANGES_REQUESTED"
  end, pr.reviews or {})
  local convo = pr.comments or {}
  local inline = data.inline or {}
  local pend = cur.pending_comments or {}

  add(string.format("PR #%d  %s", cur.number, pr.title or cur.pr.title or ""), "Title")
  add(
    string.format(
      "%d reviews · %d conversation · %d inline · %d pending    <CR> jump  R refresh  q close",
      #reviews,
      #convo,
      #inline,
      #pend
    ),
    "Comment"
  )
  if data.pr_err or data.inline_err then
    add("⚠ fetch error: " .. tostring(data.pr_err or data.inline_err), "DiagnosticError")
  end
  add ""

  -- Reviews (approve / request changes / review summaries)
  add("━━ Reviews ━━", "Special")
  if #reviews == 0 then
    add("  (none)", "Comment")
  end
  for _, r in ipairs(reviews) do
    local st = review_state[r.state] or { r.state or "?", "Normal" }
    add(
      string.format("  %s  @%s  %s", st[1], r.author and r.author.login or "?", (fmt_date(r.submittedAt) or "")),
      st[2]
    )
    vim.list_extend(lines, body_lines(r.body, "    "))
    add ""
  end
  add ""

  -- General conversation
  add("━━ Conversation ━━", "Special")
  if #convo == 0 then
    add("  (none)", "Comment")
  end
  for _, c in ipairs(convo) do
    add(string.format("  @%s  %s", c.author and c.author.login or "?", (fmt_date(c.createdAt) or "")), "Identifier")
    vim.list_extend(lines, body_lines(c.body, "    "))
    add ""
  end
  add ""

  -- Inline threads, grouped by file in PR file order
  add("━━ Inline comments ━━", "Special")
  local by_id, roots, replies = {}, {}, {}
  for _, c in ipairs(inline) do
    by_id[c.id] = c
  end
  for _, c in ipairs(inline) do
    if c.in_reply_to_id and by_id[c.in_reply_to_id] then
      replies[c.in_reply_to_id] = replies[c.in_reply_to_id] or {}
      table.insert(replies[c.in_reply_to_id], c)
    else
      table.insert(roots, c)
    end
  end

  local files, order = {}, {}
  local function bucket(path)
    if not files[path] then
      files[path] = {}
      table.insert(order, path)
    end
    return files[path]
  end
  for _, c in ipairs(roots) do
    table.insert(bucket(c.path or "?"), { kind = "api", c = c, line = c.line or c.original_line or 0 })
  end
  for _, p in ipairs(pend) do
    table.insert(bucket(p.path or "?"), { kind = "pending", c = p, line = p.line or 0 })
  end
  local pos = {}
  for i, f in ipairs(cur.files or {}) do
    pos[f] = i
  end
  table.sort(order, function(a, b)
    return (pos[a] or math.huge) < (pos[b] or math.huge) or ((pos[a] == pos[b]) and a < b)
  end)

  if #order == 0 then
    add("  (none)", "Comment")
  end
  for _, path in ipairs(order) do
    add("  📄 " .. path, "Directory", { path = path })
    table.sort(files[path], function(a, b)
      return a.line < b.line
    end)
    for _, item in ipairs(files[path]) do
      local c, target = item.c, { path = path, line = item.line }
      if item.kind == "pending" then
        add(string.format("    L%d  📝 you (pending)", item.line), "DiagnosticWarn", target)
        for _, l in ipairs(body_lines(c.body, "      ")) do
          add(l, nil, target)
        end
      else
        local outdated = c.line == nil
        add(
          string.format(
            "    L%d  @%s  %s%s",
            item.line,
            c.user or "?",
            (fmt_date(c.created_at) or ""),
            outdated and "  (outdated)" or ""
          ),
          "Identifier",
          target
        )
        for _, l in ipairs(body_lines(c.body, "      ")) do
          add(l, nil, target)
        end
        table.sort(replies[c.id] or {}, function(a, b)
          return a.id < b.id
        end)
        for _, rep in ipairs(replies[c.id] or {}) do
          add(string.format("      ↳ @%s  %s", rep.user or "?", (fmt_date(rep.created_at) or "")), "Identifier", target)
          for _, l in ipairs(body_lines(rep.body, "        ")) do
            add(l, nil, target)
          end
        end
      end
      add("", nil, nil)
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(buf, ns, h[1], 0, { line_hl_group = h[2] })
  end
  vim.b[buf].pr_targets = targets
end

-- Jump to the comment under the cursor in the diff tab
local function jump(buf)
  local targets = vim.b[buf].pr_targets or {}
  local t = targets[vim.api.nvim_win_get_cursor(0)[1]]
  if not t then
    return
  end
  local review = require "pr.review"
  if not review.current then
    return
  end
  if not vim.tbl_contains(review.current.files, t.path) then
    vim.notify("File no longer in PR: " .. t.path, vim.log.levels.WARN)
    return
  end
  review.open_file(t.path)
  if not t.line or t.line == 0 then
    return
  end
  -- The diff renders async; wait for the HEAD buffer of this file, then jump
  local want = "HEAD: " .. t.path
  local tries = 0
  local timer = vim.uv.new_timer()
  timer:start(
    50,
    100,
    vim.schedule_wrap(function()
      tries = tries + 1
      local name = vim.api.nvim_buf_get_name(0)
      if name:sub(-#want) == want then
        timer:stop()
        timer:close()
        require("pr.threads").jump_to_line(t.line)
        vim.cmd "normal! zz"
      elseif tries > 50 then
        timer:stop()
        timer:close()
      end
    end)
  )
end

local function find_tab_win(buf)
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_get_buf(win) == buf then
        return tab, win
      end
    end
  end
end

function M.open()
  local review = require "pr.review"
  local cur = review.current
  if not cur then
    vim.notify("No active PR review. Open one with <leader>gp first.", vim.log.levels.WARN)
    return
  end

  -- Name must NOT match "PR #<n>" or pr.nvim will treat this tab as a diff tab
  local name = string.format("pr-comments://%s/%s/%d", cur.owner, cur.repo, cur.number)
  local buf = vim.fn.bufnr(name)
  if buf ~= -1 then
    local tab, win = find_tab_win(buf)
    if tab then
      vim.api.nvim_set_current_tabpage(tab)
      vim.api.nvim_set_current_win(win)
      return
    end
  else
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, name)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].filetype = "markdown"
  end

  vim.cmd "tabnew"
  local scratch = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)
  if scratch ~= buf and vim.api.nvim_buf_is_valid(scratch) then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].scrollbind = false
  vim.wo[win].cursorbind = false
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"

  local function refresh()
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Loading comments for PR #" .. cur.number .. "…" })
    vim.bo[buf].modifiable = false
    fetch(cur, function(data)
      if vim.api.nvim_buf_is_valid(buf) then
        render(buf, cur, data)
      end
    end)
  end

  local o = { buffer = buf, nowait = true }
  vim.keymap.set("n", "<CR>", function()
    jump(buf)
  end, o)
  vim.keymap.set("n", "R", refresh, o)
  vim.keymap.set("n", "q", "<cmd>tabclose<CR>", o)
  vim.keymap.set("n", "]f", function()
    vim.fn.search("^  📄 ", "W")
  end, o)
  vim.keymap.set("n", "[f", function()
    vim.fn.search("^  📄 ", "bW")
  end, o)

  refresh()
end

return M
