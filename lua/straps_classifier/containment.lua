local M = {}

local function set(names)
  local out = {}
  for _, name in ipairs(names) do out[name] = true end
  return out
end

local PROTECTED_DIRECTORIES = set({ ".git", ".jj", ".hg", ".svn", ".github", ".gitlab", ".circleci", ".cargo", ".woodpecker", ".forgejo", ".gitea", ".buildkite", ".husky", ".hooks",
  ".devcontainer", ".vscode", ".idea", ".claude", ".codex", ".gemini", ".opencode", ".cursor", ".straps", ".ssh", ".gnupg", ".aws", ".kube", ".docker",
  ".config", ".local" })
local PROTECTED_FILES = set({ ".envrc", ".straps.lua", ".nvim.lua", ".nvimrc", ".exrc", ".vimrc", "package.json", ".npmrc", ".yarnrc",
  ".yarnrc.yml", ".pnpmfile.cjs", ".pre-commit-config.yaml", ".pre-commit-config.yml", "lefthook.yml", "lefthook.yaml",
  ".lefthook.yml", ".gitlab-ci.yml", ".travis.yml", "jenkinsfile", "azure-pipelines.yml", ".gitconfig", ".gitattributes",
  ".gitmodules", ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile", ".zshrc", ".zshenv", ".zprofile",
  "bashrc", "bash_profile", "zshrc", "zshenv", "profile", "gitconfig", "flake.nix", "shell.nix", "conftest.py", "setup.py",
  "pyproject.toml", "build.rs", "makefile", "justfile", "bitbucket-pipelines.yml", ".drone.yml", ".woodpecker.yml", "mise.toml", ".mise.toml", ".direnvrc", "opencode.json", "taskfile.yml", "taskfile.yaml",
  "gnumakefile", "rakefile", "cloudbuild.yaml", ".pre-commit-hooks.yaml", "tox.ini", "noxfile.py", ".busted", "cargo.toml", "build.gradle",
  "build.gradle.kts", "build.ninja", "cmakelists.txt",
  "authorized_keys", "known_hosts", "sudoers", "crontab", "claude.md", "claude.local.md", "agents.md", ".mcp.json", ".netrc" })

local SYSTEM_DIRECTORIES = set({ "bin", "boot", "dev", "etc", "lib", "nix", "proc", "root", "run", "sbin", "sys", "usr", "var" })
local TEMPORARY = vim.env.TMPDIR or "/tmp"

local function real(path)
  path = path:gsub("^file://", "")
  if path:match("^%a[%w+.-]*:") or path:find("$", 1, true) or ("/" .. path .. "/"):find("/../", 1, true) then return nil end
  local absolute = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"), { expand_env = false })
  local existing, rest = absolute, ""
  while true do
    local found = vim.uv.fs_realpath(existing)
    if found then return vim.fs.normalize(found .. rest, { expand_env = false }) end
    if vim.uv.fs_lstat(existing) then return nil end
    local parent = vim.fs.dirname(existing)
    if not parent or parent == existing then return nil end
    rest = "/" .. vim.fs.basename(existing) .. rest
    existing = parent
  end
end

local function inside(path, directory)
  return directory ~= nil and path:sub(1, #directory + 1) == directory .. "/"
end

local function protected(path)
  local folded = path:lower()
  for component in folded:gmatch("[^/]+") do
    if PROTECTED_DIRECTORIES[component] then return true end
  end
  local name = vim.fs.basename(folded)
  if PROTECTED_FILES[name] or name:match("^%.env") then return true end
  local editor = vim.api.nvim_list_runtime_paths()
  for _, kind in ipairs({ "config", "data", "state", "cache" }) do editor[#editor + 1] = vim.fn.stdpath(kind) end
  for _, directory in ipairs(editor) do
    local resolved = vim.uv.fs_realpath(directory)
    if resolved and (path == resolved or inside(path, resolved)) then return true end
  end
  return false
end

local function project_root()
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  local home = vim.uv.fs_realpath(vim.uv.os_homedir() or "/")
  if not cwd or not home then return nil end
  local marked = vim.fs.root(cwd, { ".jj", ".git" })
  local root = marked and vim.uv.fs_realpath(marked) or cwd
  if root == "/" or root == home or inside(home, root) then root, marked = cwd, nil end
  if root == "/" or root == home or inside(home, root) then return nil end
  if SYSTEM_DIRECTORIES[root:match("^/([^/]+)")] then return nil end
  if not marked and not root:sub(#home + 1):match("^/[^/]+/.") then return nil end
  if not marked and not inside(root, home) then return nil end
  return root
end

local function temporary_roots()
  local out = {}
  for _, path in ipairs({ "/tmp", TEMPORARY }) do
    local resolved = vim.uv.fs_realpath(path)
    if resolved and resolved ~= "/" then out[#out + 1] = resolved end
  end
  return out
end

function M.contained(paths)
  if type(paths) ~= "table" or #paths == 0 then return false end
  local roots = { project_root() }
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  local temporary = temporary_roots()
  local works_in_temporary = false
  for _, root in ipairs(temporary) do
    if cwd and (cwd == root or inside(cwd, root)) then works_in_temporary = true end
  end
  if not works_in_temporary then vim.list_extend(roots, temporary) end
  for _, path in ipairs(paths) do
    local target = type(path) == "string" and real(path) or nil
    if not target or protected(target) then return false end
    local found = false
    for _, root in ipairs(roots) do found = found or inside(target, root) end
    if not found then return false end
  end
  return true
end

function M.scratch(path)
  local target = real(path)
  if not target or protected(target) then return false end
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  local in_temporary, works_in_temporary = false, false
  for _, root in ipairs(temporary_roots()) do
    in_temporary = in_temporary or inside(target, root)
    works_in_temporary = works_in_temporary or cwd == root or (cwd ~= nil and inside(cwd, root))
  end
  if vim.uv.fs_lstat(target) then return in_temporary and not works_in_temporary end
  return in_temporary or M.contained({ path })
end

return M
