-- review_mr.lua — GitLab MR review on top of review.lua, via glab only.
-- Wired in from require("pack.review").setup().
--
-- Commands:
--   :ReviewMR [iid]  find the MR (current branch's open MR, or !iid), cache its
--                    iid + diff_refs, fetch the SHAs if missing, open Diffview
--                    of base..head, and put one quickfix entry per hunk
--   :ReviewComment   (cursor line, or :'<,'> range) open a scratch buffer;
--                    :w posts it as a diff discussion on the MR
--   :ReviewThreads   refetch the MR's diff threads into a quickfix list
--   :ReviewApprove / :ReviewUnapprove   at once, no comment
--
-- Mappings: <leader>rc comment (line or selection), <leader>ra / <leader>ru
-- approve / unapprove with an optional comment (:w sends, :q cancels),
-- g? help on the MR's files once :ReviewMR has run.
--
-- Existing threads show as 💬 (open) / ✓ (resolved) signs + one line of
-- virtual text on both Diffview panes; <C-w>d on the line shows the thread.
-- They're refetched on :ReviewMR and after each comment you post.
--
-- Line kind comes from `git diff -U0 <base_sha> <head_sha> -- <file>`:
--   working tree / head-commit buffer → new side: added = new_line, else both
--   any other commit's buffer         → old side (Diffview's left pane):
--                                       removed = old_line, else both
-- A range is anchored at its last line (GitLab line_range not done yet).

local M = {}
M.mr = nil   -- { iid, web_url, diff_refs = { base_sha, start_sha, head_sha } }

local function root()
  local r = vim.system({ "git", "rev-parse", "--show-toplevel" }, { text = true }):wait()
  return r.code == 0 and vim.trim(r.stdout) or vim.fn.getcwd()
end

local function urlencode(s)
  return (s:gsub("[^%w%-_.~]", function(c) return ("%%%02X"):format(c:byte()) end))
end

-- host + "group/project" from origin; handles ssh://git@h:port/g/p.git,
-- git@h:g/p.git and https://h/g/p.git
local function origin()
  local url = vim.trim(vim.fn.system({ "git", "-C", root(), "remote", "get-url", "origin" }))
  local rest = url:match("^%a[%w+.-]*://(.+)$")     -- scheme URL: drop scheme + user@
  local host, path
  if rest then host, path = rest:gsub("^[^@/]*@", ""):match("^([^:/]+)[^/]*/(.+)$")
  else host, path = url:match("^[^@]+@([^:]+):(.+)$") end  -- scp-style
  if not host then return nil end
  return host, (path:gsub("%.git$", ""):gsub("/$", ""))
end

-- glab api <endpoint> [args], JSON body (if any) on stdin; cb(decoded|nil, err)
-- "projects/:id" in endpoint is rewritten to origin's project on origin's host.
local function glab(endpoint, args, body, cb)
  local host, project = origin()
  if not host then return cb(nil, "can't parse git remote origin") end
  -- plain find/sub, not gsub: the encoded project has %2F, which gsub reads as a capture
  local s, e = endpoint:find("projects/:id", 1, true)
  if s then endpoint = endpoint:sub(1, s - 1) .. "projects/" .. urlencode(project) .. endpoint:sub(e + 1) end
  local cmd = vim.list_extend({ "glab", "api", "--hostname", host, endpoint }, args or {})
  if body then vim.list_extend(cmd, { "--input", "-", "-H", "Content-Type: application/json" }) end
  vim.system(cmd, { cwd = root(), text = true, stdin = body and vim.json.encode(body) or nil },
    vim.schedule_wrap(function(r)
      if r.code ~= 0 then return cb(nil, vim.trim(r.stderr ~= "" and r.stderr or r.stdout)) end
      if vim.trim(r.stdout) == "" then return cb({}, nil) end   -- e.g. 201/204, no body
      -- JSON null → nil (default is vim.NIL, a truthy userdata)
      local ok, data = pcall(vim.json.decode, r.stdout, { luanil = { object = true, array = true } })
      cb(ok and data or nil, not ok and "bad JSON from glab" or nil)
    end))
end

local function git(args)
  local r = vim.system(vim.list_extend({ "git", "-C", root() }, args), { text = true }):wait()
  return r.code == 0 and r.stdout or nil
end

-- One quickfix entry per hunk of the MR diff (base_sha..head_sha), at the
-- new-side line (old-side for a deleted file), text = "+added -removed  first line".
local function hunk_qf(base, head)
  local dir, items, path, deleted, want, left = root(), {}, nil, false, nil, 0
  M.files = {}                                   -- paths the MR touches: g? lives there
  for l in (git({ "diff", "-U0", "--no-color", base, head }) or ""):gmatch("[^\n]+") do
    if left > 0 then                             -- hunk body: never a header
      left = left - 1
      if want then want.text, want = want.text .. "  " .. vim.trim(l:sub(2)), nil end
    elseif l:match("^diff %-%-git ") then deleted = false
    elseif l:match("^%-%-%- a/") then path = l:sub(7)
    elseif l:match("^%+%+%+ b/") then path = l:sub(7)
    elseif l == "+++ /dev/null" then deleted = true
    else
      local os_, oc, ns, nc = l:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if os_ and path then
        oc, nc = tonumber(oc) or 1, tonumber(nc) or 1
        left = oc + nc                           -- -U0: body is only changed lines
        want = {
          filename = dir .. "/" .. path,
          lnum = math.max(1, tonumber(deleted and os_ or ns)),
          text = ("+%d -%d%s"):format(nc, oc, deleted and "  [deleted file]" or ""),
        }
        items[#items + 1] = want
        M.files[path] = true
      end
    end
  end
  vim.fn.setqflist({}, " ", { title = ("review-mr !%d hunks"):format(M.mr.iid), items = items })
  return #items
end

-- Diffview of the MR. If the checkout is the MR head, diff against the
-- working tree so the right pane is the real (editable, LSP'd) file.
local function open_review()
  local refs = M.mr.diff_refs
  local local_head = vim.trim(git({ "rev-parse", "HEAD" }) or "")
  local n = hunk_qf(refs.base_sha, refs.head_sha)   -- first: sets M.files for g?
  vim.cmd("DiffviewOpen " .. (local_head == refs.head_sha and refs.base_sha or (refs.base_sha .. ".." .. refs.head_sha)))
  M.load_threads()
  vim.notify(("review-mr: !%d, %d hunks in quickfix%s"):format(M.mr.iid, n,
    local_head == refs.head_sha and "" or " (checkout is not the MR head: reviewing commits)"))
end

-- base/head must exist locally before git can diff them
local function ensure_commits(cb)
  local refs = M.mr.diff_refs
  if git({ "cat-file", "-e", refs.base_sha .. "^{commit}" }) and git({ "cat-file", "-e", refs.head_sha .. "^{commit}" }) then
    return cb()
  end
  vim.notify("review-mr: fetching origin for the MR commits…")
  vim.system({ "git", "-C", root(), "fetch", "origin", refs.head_sha, refs.base_sha }, { text = true },
    vim.schedule_wrap(function(r)
      if r.code ~= 0 then return vim.notify("review-mr: git fetch failed: " .. vim.trim(r.stderr), vim.log.levels.ERROR) end
      cb()
    end))
end

-- the list endpoint can omit diff_refs; the single-MR endpoint always has it
local function fetch(iid)
  glab("projects/:id/merge_requests/" .. iid, nil, nil, function(mr, err)
    if not mr then return vim.notify("review-mr: " .. err, vim.log.levels.ERROR) end
    M.mr = { iid = mr.iid, web_url = mr.web_url, diff_refs = mr.diff_refs }
    vim.notify(("review-mr: !%d %s"):format(mr.iid, mr.title))
    ensure_commits(open_review)
  end)
end

-- :ReviewMR       → open MR whose source branch is the current branch
-- :ReviewMR 566   → MR !566 directly (a leading ! is fine too)
function M.lookup(opts)
  local iid = opts and opts.args:match("^!?(%d+)$")
  if iid then return fetch(iid) end
  if opts and opts.args ~= "" then
    return vim.notify("review-mr: expected an MR number, got " .. opts.args, vim.log.levels.ERROR)
  end
  local branch = vim.trim(vim.fn.system({ "git", "branch", "--show-current" }))
  if branch == "" then return vim.notify("review-mr: detached HEAD", vim.log.levels.WARN) end
  local ep = ("projects/:id/merge_requests?state=opened&source_branch=%s"):format(urlencode(branch))
  glab(ep, nil, nil, function(list, err)
    if not list then return vim.notify("review-mr: " .. err, vim.log.levels.ERROR) end
    if #list == 0 then return vim.notify("review-mr: no open MR for " .. branch, vim.log.levels.WARN) end
    fetch(list[1].iid)
  end)
end

-- @@ -os,oc +ns,nc @@ hunks of the MR diff (base_sha..head_sha) for one path
local function hunks(path)
  local refs = M.mr.diff_refs
  local out = git({ "diff", "-U0", "--no-color", refs.base_sha, refs.head_sha, "--", path }) or ""
  local hs = {}
  for os_, oc, ns, nc in out:gmatch("\n@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@") do
    hs[#hs + 1] = { os = tonumber(os_), oc = tonumber(oc) or 1, ns = tonumber(ns), nc = tonumber(nc) or 1 }
  end
  return hs
end

-- Map line L on one side to { new_line?, old_line? }. side = "new" | "old".
local function position_lines(hs, L, side)
  local s, c, oc = side == "new" and "ns" or "os", side == "new" and "nc" or "oc",
                   side == "new" and "oc" or "nc"
  local delta = 0
  for _, h in ipairs(hs) do
    if h[c] > 0 and L >= h[s] and L < h[s] + h[c] then
      return { [side .. "_line"] = L }                        -- added / removed
    end
    if (h[c] > 0 and h[s] + h[c] - 1 < L) or (h[c] == 0 and h[s] < L) then
      delta = delta + h[c] - h[oc]
    end
  end
  local other = side == "new" and "old" or "new"
  return { [side .. "_line"] = L, [other .. "_line"] = L - delta } -- unchanged
end

local function post(path, side, line, body)
  local refs = M.mr.diff_refs
  local pos = vim.tbl_extend("force", {
    position_type = "text", base_sha = refs.base_sha, start_sha = refs.start_sha,
    head_sha = refs.head_sha, new_path = path, old_path = path,
  }, position_lines(hunks(path), line, side))
  local ep = ("projects/:id/merge_requests/%d/discussions"):format(M.mr.iid)
  glab(ep, { "--method", "POST" }, { body = body, position = pos }, function(d, err)
    if not d then return vim.notify("review-mr: post failed: " .. err, vim.log.levels.ERROR) end
    vim.notify(("review-mr: posted on %s:%d (%s)"):format(path, line,
      pos.new_line and pos.old_line and "context" or side == "new" and "added" or "removed"))
    M.load_threads()
  end)
end

-- ── which file + side is this buffer? ──────────────────────────────────────
-- diffview:///repo/.git/<sha>/p or fugitive:///repo/.git//<sha>/p is a commit's
-- copy of the file: the MR head's copy is the new side, any other the old.
-- A plain file under the repo is the new side (working tree).
local function buf_side(buf)
  local name, dir = vim.api.nvim_buf_get_name(buf), root()
  local sha, path = name:match("/%.git//?(%x+)/(.+)$")
  if sha then return path, (M.mr.diff_refs.head_sha:sub(1, #sha) == sha and "new" or "old"), true end
  path = name ~= "" and vim.fs.relpath(dir, name) or nil
  return path, "new", false
end

-- ── existing threads: virtual text + signs, and a quickfix list ────────────
local tns = vim.api.nvim_create_namespace("review-mr-threads")
M.threads = {}  -- { id, path, old_path, new_line, old_line, resolved, summary, full }

local function first_line(s) return ((s:match("^[^\n]*") or ""):gsub("%s+$", "")) end

local function to_thread(d)
  local n1 = d.notes and d.notes[1]
  local pos = n1 and n1.position
  if not pos or n1.system then return nil end   -- general/system notes have no line
  local resolved, full = true, {}
  for _, n in ipairs(d.notes) do
    if n.resolvable and not n.resolved then resolved = false end
    full[#full + 1] = ("@%s: %s"):format(n.author.username, n.body)
  end
  local replies = #d.notes - 1
  return {
    id = d.id, path = pos.new_path, old_path = pos.old_path,
    new_line = pos.new_line, old_line = pos.old_line, resolved = resolved,
    summary = ("%s@%s: %s%s"):format(resolved and "✓ " or "", n1.author.username,
      first_line(n1.body), replies > 0 and (" (+%d)"):format(replies) or ""),
    full = table.concat(full, "\n\n"),
  }
end

function M.apply_threads(buf)
  if not M.mr or not vim.api.nvim_buf_is_loaded(buf) then return end
  local path, side = buf_side(buf)
  if not path then return end
  local last, ds = vim.api.nvim_buf_line_count(buf), {}
  for _, t in ipairs(M.threads) do
    local lnum = side == "new" and t.path == path and t.new_line
              or side == "old" and t.old_path == path and t.old_line
    if type(lnum) == "number" and lnum <= last then
      ds[#ds + 1] = {
        lnum = lnum - 1, col = 0, source = "MR !" .. M.mr.iid, message = t.full,
        severity = t.resolved and vim.diagnostic.severity.HINT or vim.diagnostic.severity.INFO,
        user_data = { review_mr = t },
      }
    end
  end
  vim.diagnostic.set(tns, buf, ds)
end

local function apply_all_threads()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do M.apply_threads(b) end
end

-- GET every page of discussions (100 a page), then redraw
function M.load_threads(cb)
  if not M.mr then return end
  local all = {}
  local function page(n)
    local ep = ("projects/:id/merge_requests/%d/discussions?per_page=100&page=%d"):format(M.mr.iid, n)
    glab(ep, nil, nil, function(list, err)
      if not list then return vim.notify("review-mr: threads: " .. err, vim.log.levels.ERROR) end
      for _, d in ipairs(list) do all[#all + 1] = to_thread(d) end
      if #list == 100 then return page(n + 1) end
      M.threads = all
      apply_all_threads()
      if cb then cb() end
    end)
  end
  page(1)
end

function M.threads_qf()
  if not M.mr then return vim.notify("review-mr: run :ReviewMR first", vim.log.levels.WARN) end
  local dir, items = root(), {}
  for _, t in ipairs(M.threads) do
    items[#items + 1] = {
      filename = dir .. "/" .. (t.new_line and t.path or t.old_path),
      lnum = t.new_line or t.old_line, text = t.summary, type = t.resolved and "N" or "I",
    }
  end
  vim.fn.setqflist({}, " ", { title = ("review-mr !%d threads"):format(M.mr.iid), items = items })
  vim.cmd.copen()
end

-- ── scratch buffer: :w sends, :q (or :bd) without writing cancels ──────────
-- Kept 'nomodified' while you type so :q closes it without E37.
local function scratch(name, on_send, allow_empty)
  vim.cmd("botright 8new")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].filetype = "acwrite", "wipe", "markdown"
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf,
    callback = function() vim.bo[buf].modified = false end })
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function()
    local body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if body == "" and not allow_empty then
      return vim.notify("review-mr: empty comment (:q to cancel)", vim.log.levels.WARN)
    end
    vim.bo[buf].modified = false
    on_send(body)
    vim.schedule(function() pcall(vim.api.nvim_buf_delete, buf, { force = true }) end)
  end })
  vim.cmd.startinsert()
end

function M.comment(opts)
  if not M.mr then return vim.notify("review-mr: run :ReviewMR first", vim.log.levels.WARN) end
  local path, side, is_commit = buf_side(0)
  if not path then return vim.notify("review-mr: buffer is not in " .. root(), vim.log.levels.WARN) end
  if not is_commit and vim.trim(git({ "rev-parse", "HEAD" }) or "") ~= M.mr.diff_refs.head_sha then
    vim.notify("review-mr: local HEAD is not the MR head; line numbers may be off", vim.log.levels.WARN)
  end
  local line = opts.range > 0 and opts.line2 or vim.fn.line(".")
  scratch(("review-mr://!%d/%s:%d"):format(M.mr.iid, path, line),
    function(body) post(path, side, line, body) end)
end

-- ── approve / unapprove, optionally with a general (non-line) comment ──────
-- approve passes the head SHA you reviewed: GitLab refuses (409) if the
-- branch moved since, so you can't approve commits you haven't seen.
local function set_approval(approve, body)
  local ep = ("projects/:id/merge_requests/%d/%s"):format(M.mr.iid, approve and "approve" or "unapprove")
  local verb = approve and "approved" or "unapproved"
  glab(ep, { "--method", "POST" }, approve and { sha = M.mr.diff_refs.head_sha } or nil, function(_, err)
    if err then return vim.notify(("review-mr: %s failed: %s"):format(verb, err), vim.log.levels.ERROR) end
    if not body or body == "" then return vim.notify(("review-mr: !%d %s"):format(M.mr.iid, verb)) end
    glab(("projects/:id/merge_requests/%d/notes"):format(M.mr.iid), { "--method", "POST" }, { body = body },
      function(_, err2)
        if err2 then
          return vim.notify(("review-mr: %s, but comment failed: %s"):format(verb, err2), vim.log.levels.ERROR)
        end
        vim.notify(("review-mr: !%d %s with comment"):format(M.mr.iid, verb))
      end)
  end)
end

-- :ReviewApprove / :ReviewUnapprove act at once; with_comment opens a scratch
-- buffer first (:w = send, empty is fine; :q = cancel, nothing is sent).
function M.approval(approve, with_comment)
  if not M.mr then return vim.notify("review-mr: run :ReviewMR first", vim.log.levels.WARN) end
  if not with_comment then return set_approval(approve) end
  scratch(("review-mr://!%d/%s"):format(M.mr.iid, approve and "approve" or "unapprove"),
    function(body) set_approval(approve, body) end, true)
end

-- ── g? help ────────────────────────────────────────────────────────────────
local help_lines = {
  " MR review",
  "",
  " <leader>rc   comment on line / selection   :ReviewComment",
  " <leader>ra   approve, with comment         :ReviewApprove (no comment)",
  " <leader>ru   unapprove, with comment       :ReviewUnapprove (no comment)",
  " <C-w>d       show the thread on this line",
  " :ReviewThreads   threads → quickfix",
  " :ReviewMR [iid]  (re)load the MR",
  "",
  " comment buffers:  :w send   :q cancel",
  " diffview:  <Tab>/<S-Tab> files   ]c/[c hunks   ]q/[q hunk list",
  " diffview's own help: g? in its file panel",
}

function M.help()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, help_lines)
  vim.bo[buf].modifiable, vim.bo[buf].bufhidden = false, "wipe"
  local w = 0
  for _, l in ipairs(help_lines) do w = math.max(w, vim.fn.strdisplaywidth(l)) end
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", style = "minimal", border = "rounded", title = " review-mr ",
    width = w + 2, height = #help_lines,
    row = math.floor((vim.o.lines - #help_lines) / 2), col = math.floor((vim.o.columns - w) / 2),
  })
  for _, k in ipairs({ "q", "<Esc>", "g?" }) do
    vim.keymap.set("n", k, function() pcall(vim.api.nvim_win_close, win, true) end, { buffer = buf, nowait = true })
  end
  vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true,
    callback = function() pcall(vim.api.nvim_win_close, win, true) end })
end

-- g? on buffers that are a file of the loaded MR (either Diffview pane, or the
-- working-tree file). Scheduled so it lands after Diffview's own buffer maps.
local function map_help(buf)
  if not M.mr or not M.files then return end
  local path = buf_side(buf)
  if path and M.files[path] then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) then
        vim.keymap.set("n", "g?", M.help, { buffer = buf, desc = "review-mr: help" })
      end
    end)
  end
end

function M.setup()
  vim.api.nvim_create_user_command("ReviewMR", M.lookup, { nargs = "?" })
  vim.api.nvim_create_user_command("ReviewComment", M.comment, { range = true })
  vim.api.nvim_create_user_command("ReviewThreads", function()
    M.load_threads(M.threads_qf)
  end, {})
  vim.api.nvim_create_user_command("ReviewApprove", function() M.approval(true, false) end, {})
  vim.api.nvim_create_user_command("ReviewUnapprove", function() M.approval(false, false) end, {})

  local km = vim.keymap.set
  km({ "n", "x" }, "<leader>rc", function()
    local a, b = vim.fn.line("."), vim.fn.line(".")
    if vim.fn.mode():match("^[vV\22]") then
      a = vim.fn.line("v")
      if a > b then a, b = b, a end
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    end
    M.comment({ range = a == b and 0 or 2, line1 = a, line2 = b })
  end, { desc = "review-mr: comment" })
  km("n", "<leader>ra", function() M.approval(true, true) end,  { desc = "review-mr: approve (+comment)" })
  km("n", "<leader>ru", function() M.approval(false, true) end, { desc = "review-mr: unapprove (+comment)" })

  -- one line of virtual text per thread (first note + reply count); the
  -- whole thread is the diagnostic message, so <C-w>d / open_float shows it
  vim.diagnostic.config({
    underline = false,
    virtual_text = { prefix = "💬", format = function(d)
      return d.user_data and d.user_data.review_mr and d.user_data.review_mr.summary or d.message
    end },
    signs = { text = { [vim.diagnostic.severity.INFO] = "💬", [vim.diagnostic.severity.HINT] = "✓" } },
  }, tns)

  -- Diffview creates its pane buffers lazily as you move between files
  vim.api.nvim_create_autocmd({ "BufWinEnter", "BufReadPost" }, {
    group = vim.api.nvim_create_augroup("review-mr", { clear = true }),
    callback = function(ev)
      if not M.mr then return end
      M.apply_threads(ev.buf)
      map_help(ev.buf)
    end,
  })
  return M
end

return M
