-- Configurations found in the project, offered next to the saved ones the way
-- IntelliJ offers the Gradle tasks and main classes it found: run straight
-- away, or edited into a saved configuration of their own.
--
-- Each detector looks at the project root and returns configurations; add
-- your own with `setup({ detectors = { function(root) ... end } })`.

local M = {}

local function exists(root, name)
  return vim.uv.fs_stat(root .. "/" .. name) ~= nil
end

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function cfg(name, command, kind)
  return { name = name, command = command, kind = kind, detected = true }
end

--- The project's build tool: its wrapper when it ships one.
---@param root string
---@return string? command, "gradle"|"maven"|nil tool
function M.build_tool(root)
  if exists(root, "gradlew") then
    return "./gradlew", "gradle"
  end
  if exists(root, "mvnw") then
    return "./mvnw", "maven"
  end
  for _, f in ipairs({ "build.gradle.kts", "build.gradle", "settings.gradle.kts", "settings.gradle" }) do
    if exists(root, f) and vim.fn.executable("gradle") == 1 then
      return "gradle", "gradle"
    end
  end
  if exists(root, "pom.xml") and vim.fn.executable("mvn") == 1 then
    return "mvn", "maven"
  end
end

-- Directories a nested build is not looked for in.
local SKIP = { build = true, out = true, target = true, node_modules = true, buildSrc = true, src = true, bin = true }

--- Gradle builds of their own under `root` (relative directories): a `lib/`
--- with its own settings file or wrapper, published as a jar of its own or
--- pulled in with `includeBuild`. A subproject of the root build has
--- neither, and the root build's tasks already run it.
---@param root string
---@return string[]
function M.gradle_builds(root)
  local out = {}
  local function walk(rel, depth)
    local dir = rel == "" and root or (root .. "/" .. rel)
    for name, type in vim.fs.dir(dir) do
      if type == "directory" and not name:match("^%.") and not SKIP[name] then
        local sub = rel == "" and name or (rel .. "/" .. name)
        local path = root .. "/" .. sub
        if exists(path, "settings.gradle.kts") or exists(path, "settings.gradle") or exists(path, "gradlew") then
          out[#out + 1] = sub
        elseif depth > 1 then
          walk(sub, depth - 1)
        end
      end
    end
  end
  pcall(walk, "", 3)
  table.sort(out)
  return out
end

--- The Gradle tasks offered for the build in `dir`: `run` only with the
--- `application` plugin (Spring Boot apps are their own configurations),
--- `publishToMavenLocal` with `maven-publish`.
local function gradle_tasks(dir)
  local build = (read(dir .. "/build.gradle.kts") or read(dir .. "/build.gradle") or "")
  local has_run = ("\n" .. build):match("\n%s*application%s*\n") ~= nil -- plugins { application }
    or build:match("id%s*%(?%s*[\"']application[\"']") ~= nil -- id("application")
  local out = {}
  if has_run then
    out[#out + 1] = { "run", "run" }
  end
  out[#out + 1] = { "test", "test" }
  out[#out + 1] = { "build", "build" }
  if build:find("maven-publish", 1, true) then
    out[#out + 1] = { "publishToMavenLocal" }
  end
  return out
end

local function gradle(root)
  local cmd, tool = M.build_tool(root)
  local function task(name, tasks, kind, cwd)
    return { name = name, type = "gradle", tasks = tasks, kind = kind, cwd = cwd, detected = true }
  end
  local out = {}
  if tool == "maven" then
    out = {
      task("mvn test", "test", "test"),
      task("mvn package", "package", "build"),
    }
  elseif cmd then
    for _, t in ipairs(gradle_tasks(root)) do
      out[#out + 1] = task("gradle " .. t[1], t[1], t[2])
    end
  end
  -- Nested builds' tasks come after the root's, so the root's are the ones
  -- `run_kind` picks; they carry no kind of their own.
  for _, rel in ipairs(M.gradle_builds(root)) do
    for _, t in ipairs(gradle_tasks(root .. "/" .. rel)) do
      out[#out + 1] = task(rel .. ": gradle " .. t[1], t[1], nil, rel)
    end
  end
  return out
end

--- A Spring Boot configuration per application in the project: run and
--- debugged through the IntelliJ server.
local function spring_boot(root)
  local apps = require("aedi.spring").apps(root)
  local out = {}
  for _, dir in ipairs(apps) do
    local name = dir == "" and vim.fs.basename(root) or vim.fs.basename(dir)
    out[#out + 1] = {
      name = name,
      type = "spring-boot",
      module = dir ~= "" and dir or nil,
      kind = "run",
      detected = true,
    }
  end
  return out
end

--- An Application configuration per main class that is not a Spring Boot
--- application's (those have their own).
local function applications(root)
  local out = {}
  for _, m in ipairs(require("aedi.jvm").mains(root)) do
    if not m.spring then
      out[#out + 1] = {
        name = (m.class:match("[^.]+$") or m.class):gsub("Kt$", ""),
        type = "application",
        main = m.class,
        kind = "run",
        detected = true,
      }
    end
  end
  return out
end

--- Does `dir` hold a `package main`?
local function main_package(dir)
  for name, type in vim.fs.dir(dir) do
    if type == "file" and name:match("%.go$") and not name:match("_test%.go$") then
      local head = read(dir .. "/" .. name) or ""
      if head:match("^%s*package%s+main%f[%W]") or head:match("\n%s*package%s+main%f[%W]") then
        return true
      end
    end
  end
  return false
end

local function go(root)
  if not exists(root, "go.mod") then
    return {}
  end
  local out = {}
  if main_package(root) then
    out[#out + 1] = cfg("go run .", "go run .", "run")
  end
  if vim.uv.fs_stat(root .. "/cmd") then
    for name, type in vim.fs.dir(root .. "/cmd") do
      if type == "directory" and main_package(root .. "/cmd/" .. name) then
        out[#out + 1] = cfg("go run ./cmd/" .. name, "go run ./cmd/" .. name, "run")
      end
    end
  end
  vim.list_extend(out, {
    cfg("go test ./...", "go test ./...", "test"),
    cfg("go build ./...", "go build ./...", "build"),
  })
  return out
end

local function cargo(root)
  if not exists(root, "Cargo.toml") then
    return {}
  end
  return {
    cfg("cargo run", "cargo run", "run"),
    cfg("cargo test", "cargo test", "test"),
    cfg("cargo build", "cargo build", "build"),
  }
end

local function node(root)
  local pkg = read(root .. "/package.json")
  if not pkg then
    return {}
  end
  local ok, json = pcall(vim.json.decode, pkg)
  if not ok or type(json) ~= "table" or type(json.scripts) ~= "table" then
    return {}
  end
  local pm = "npm"
  for lock, name in pairs({ ["pnpm-lock.yaml"] = "pnpm", ["yarn.lock"] = "yarn", ["bun.lockb"] = "bun", ["bun.lock"] = "bun" }) do
    if exists(root, lock) then
      pm = name
    end
  end
  local names = vim.tbl_keys(json.scripts)
  table.sort(names)
  local out = {}
  for _, s in ipairs(names) do
    local kind = (s == "test" and "test") or (s == "build" and "build") or ((s == "start" or s == "dev") and "run") or nil
    out[#out + 1] = cfg(pm .. " run " .. s, pm .. " run " .. s, kind)
  end
  return out
end

local function make(root)
  local text = read(root .. "/Makefile") or read(root .. "/makefile")
  if not text then
    return {}
  end
  local out, seen = {}, {}
  for line in text:gmatch("[^\n]+") do
    local target = line:match("^([%w][%w_%-/]*)%s*:[^=]")
      or line:match("^([%w][%w_%-/]*)%s*:$")
    if target and not seen[target] then
      seen[target] = true
      local kind = (target == "test" and "test") or (target == "build" and "build") or (target == "run" and "run") or nil
      out[#out + 1] = cfg("make " .. target, "make " .. target, kind)
    end
  end
  return out
end

M.builtin = { spring_boot, applications, gradle, go, cargo, node, make }

--- Everything the detectors find in `root`.
---@param root string
---@return aedi.Configuration[]
function M.all(root)
  local detectors = vim.list_extend(vim.list_slice(M.builtin), require("aedi.config").options.detectors or {})
  local out, seen = {}, {}
  for _, d in ipairs(detectors) do
    local ok, found = pcall(d, root)
    if ok and type(found) == "table" then
      for _, c in ipairs(found) do
        if not seen[c.name] then
          seen[c.name] = true
          c.detected = true
          out[#out + 1] = c
        end
      end
    end
  end
  return out
end

return M
