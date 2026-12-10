-- ~/.config/nvim/after/plugin/dir_ls.lua
-- ls -al style columns for Nvim's builtin directory listing (`:edit <dir>`,
-- filetype=directory), drawn as inline virtual text. Buffer text is untouched,
-- so the plugin's own <CR>/-/R line parsing keeps working.

local ns = vim.api.nvim_create_namespace("dir_ls")
local uv = vim.uv

-- uid/gid -> name, read once from /etc/passwd and /etc/group
local function id_map(path)
  local t = {}
  local f = io.open(path)
  if f then
    for line in f:lines() do
      local name, id = line:match("^([^:]+):[^:]*:(%d+):")
      if name then t[tonumber(id)] = name end
    end
    f:close()
  end
  return t
end
local users, groups = id_map("/etc/passwd"), id_map("/etc/group")

local function perms(st)
  local out = { ({ directory = "d", link = "l" })[st.type] or "-" }
  local bits = "rwxrwxrwx"
  for i = 1, 9 do
    local on = bit.band(st.mode, bit.lshift(1, 9 - i)) ~= 0
    out[#out + 1] = on and bits:sub(i, i) or "-"
  end
  return table.concat(out)
end

local function human(n)
  for _, u in ipairs({ "", "K", "M", "G", "T" }) do
    if n < 1024 then
      return u == "" and tostring(n) or string.format("%.1f%s", n, u)
    end
    n = n / 1024
  end
  return string.format("%.1fP", n)
end

local function decorate(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  -- b:nvim_dir marks a buffer owned by the dir plugin; the buffer name is the
  -- normalized absolute directory path.
  if vim.b[buf].nvim_dir == nil then return end
  local dir = vim.api.nvim_buf_get_name(buf)

  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    -- Lines are bare names; directories carry a trailing "/" and newlines in
    -- names are stored as NUL. Undo both to get the real filename.
    local name = line:gsub("/$", ""):gsub("%z", "\n")
    if name ~= "" then
      local st = uv.fs_lstat(vim.fs.joinpath(dir, name))
      if st then
        local text = string.format("%s %-8s %-8s %6s %s  ",
          perms(st),
          tostring(users[st.uid] or st.uid),
          tostring(groups[st.gid] or st.gid),
          human(st.size),
          os.date("%b %d %H:%M", st.mtime.sec))
        vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
          virt_text = { { text, "Comment" } },
          virt_text_pos = "inline",
        })
      end
    end
  end
end

local group = vim.api.nvim_create_augroup("dir_ls", { clear = true })

-- Fired by the dir plugin after every render, reload ("R") included, with the
-- listing buffer current.
vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = "DirReadPost",
  callback = function()
    local buf = vim.api.nvim_get_current_buf()
    vim.schedule(function() decorate(buf) end) -- let other handlers reshape first
  end,
})

-- Fallback for builds without DirReadPost: redecorate whenever the listing is
-- (re)drawn or revisited.
vim.api.nvim_create_autocmd("FileType", {
  group = group,
  pattern = "directory",
  callback = function(ev)
    local buf = ev.buf
    vim.schedule(function() decorate(buf) end)
    vim.api.nvim_create_autocmd({ "TextChanged", "BufEnter" }, {
      group = vim.api.nvim_create_augroup("dir_ls_" .. buf, { clear = true }),
      buffer = buf,
      callback = function() decorate(buf) end,
    })
  end,
})
