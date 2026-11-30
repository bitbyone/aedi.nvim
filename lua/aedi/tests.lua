-- Run the tests in a directory or a file, as IntelliJ's "Run 'Tests in …'" on
-- a node of the Project tree: the file explorer hands aedi a path, aedi works
-- out what runs them.
--
--   Gradle  the build the path is in (the root's or a nested one), the
--           subproject, the source set's test task, and the package or class
--           as a filter:
--             model/src/test/kotlin/com/acme/      :model:cleanTest :model:test --tests 'com.acme.*'
--             model/src/test/kotlin/com/acme/FooTest.kt
--                                                  :model:test --tests 'com.acme.FooTest'
--             model/                               :model:test
--             app/src/integrationTest/kotlin/      :app:integrationTest
--   Go      `go test ./pkg/...` (a directory) or `go test ./pkg` (a file)
--
-- `debug(path)` debugs them instead, through the IntelliJ server
-- (intellij-lsp.nvim), as its Debug Test lens does: the test classes in the
-- directory or the file, run together by IntelliJ's test runner under the
-- debugger.

local M = {}

local LANGS = { java = true, kotlin = true, groovy = true, scala = true }
local EXTS = { java = true, kt = true, groovy = true, scala = true }

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function exists(p)
  return vim.uv.fs_stat(p) ~= nil
end

local function is_dir(p)
  local st = vim.uv.fs_stat(p)
  return st and st.type == "directory"
end

--- `p` is `dir` or inside it.
local function within(p, dir)
  return p == dir or p:sub(1, #dir + 1) == dir .. "/"
end

--- The nearest directory from `start` up to `stop` (both included) that
--- `pred` accepts.
local function up(start, stop, pred)
  local d = start
  while d and within(d, stop) do
    if pred(d) then
      return d
    end
    if d == stop then
      return nil
    end
    d = vim.fs.dirname(d)
  end
end

--- The task `task` of the Gradle project in `projdir`, as run from the build
--- in `build`: `:model:test`. A project whose directory settings moved
--- (`project(":x").projectDir = file("tests/x")`) is found in the indexed
--- tasks by its directory's name.
---@param build string
---@param projdir string
---@param task string
---@return string, boolean found in the index (or no index to ask)
function M.task_path(build, projdir, task)
  local tasks = require("aedi.gradle").cached(build)
  local names = {}
  for _, t in ipairs(tasks or {}) do
    names[t.name] = true
  end
  local guess = task
  if projdir ~= build then
    guess = ":" .. projdir:sub(#build + 2):gsub("/", ":") .. ":" .. task
  end
  if not tasks or names[guess] then
    return guess, true
  end
  if projdir ~= build then
    local suffix = ":" .. vim.fs.basename(projdir) .. ":" .. task
    local hits = {}
    for n in pairs(names) do
      if n:sub(-#suffix) == suffix then
        hits[#hits + 1] = n
      end
    end
    if #hits == 1 then
      return hits[1], true
    end
  end
  return guess, false
end

--- The Gradle configuration that runs the tests in `path`.
---@param root string
---@param path string
---@return aedi.Configuration?
local function gradle(root, path)
  local gr = require("aedi.gradle")
  local build
  for _, p in ipairs(gr.projects(root)) do
    if within(path, p.dir) and (not build or #p.dir > #build.dir) then
      build = p
    end
  end
  if not build then
    return nil
  end
  local start = is_dir(path) and path or vim.fs.dirname(path)
  local projdir = up(start, build.dir, function(d)
    return exists(d .. "/build.gradle.kts") or exists(d .. "/build.gradle")
  end) or build.dir

  -- src/<set>/<lang>/<package path>[/<File>.<lang>]
  local rel = path == projdir and "" or path:sub(#projdir + 2)
  local set, lang, rest = rel:match("^src/([^/]+)/([^/]+)/?(.*)$")
  if not set then
    set = rel:match("^src/([^/]+)/?$")
  end
  local task = "test"
  -- a test source set of its own (integrationTest) has a task of its name
  if set and set ~= "main" and set ~= "test" and set:lower():find("test") then
    local _, found = M.task_path(build.dir, projdir, set)
    if found then
      task = set
    end
  end
  -- What to filter by: the test classes themselves, by their `package`
  -- declarations -- a Kotlin file's package need not follow its directory
  -- (src/test/kotlin/it/FooIT.kt in com.acme.it). The directory stands in
  -- only where no test class is found.
  local filters, what = {}, nil
  if lang and LANGS[lang] and rest ~= "" then
    local classes = M.test_classes(path)
    local from_dir
    if is_dir(path) then
      from_dir = rest:gsub("/", ".")
    else
      local ext = rest:match("%.(%w+)$")
      if ext and EXTS[ext] then
        local text = read(path) or ""
        local pkg = ("\n" .. text):match("\n%s*package%s+([%w_.]+)")
        local name = vim.fs.basename(path):gsub("%.%w+$", "")
        classes = { M.test_class(path) or (pkg and (pkg .. "." .. name) or name) }
      else
        from_dir = vim.fs.dirname(rest) ~= "." and vim.fs.dirname(rest):gsub("/", ".") or nil
      end
    end
    if not is_dir(path) and #classes == 1 then
      filters = classes
      what = classes[1]:match("[^.]+$")
    elseif #classes > 0 then
      local pkg = M.common_package(classes)
      what = "Tests in '" .. (pkg ~= "" and pkg or vim.fs.basename(path)) .. "'"
      -- each class by name, or (a lot of them) their package
      filters = (#classes <= 30 or pkg == "") and classes or { pkg .. ".*" }
    elseif from_dir then
      filters = { from_dir .. ".*" }
      what = "Tests in '" .. from_dir .. "'"
    end
  end

  local tp = M.task_path(build.dir, projdir, task)
  -- Gradle's clean<Task> rule first: up to date, the task would not run the
  -- tests again, as IntelliJ does every time
  local clean = tp:gsub("([^:]+)$", function(t)
    return "clean" .. t:sub(1, 1):upper() .. t:sub(2)
  end)
  what = what or ("Tests in '" .. vim.fs.basename(projdir) .. "'")
  local args = vim.tbl_map(function(f)
    return " --tests " .. vim.fn.shellescape(f)
  end, filters)
  -- whose tests: the subproject's, a nested build's, or (no prefix) the root's
  local prefix = projdir ~= build.dir and (vim.fs.basename(projdir) .. ": ")
    or (build.rel ~= "" and (build.label .. ": ") or "")
  return {
    name = prefix .. what,
    type = "gradle",
    tasks = clean .. " " .. tp .. table.concat(args),
    cwd = build.rel ~= "" and build.rel or nil,
    kind = "test",
  }, build.dir
end

--- The `go test` that runs the tests in `path`.
local function go(root, path)
  local start = is_dir(path) and path or vim.fs.dirname(path)
  local mod = up(start, root, function(d)
    return exists(d .. "/go.mod")
  end)
  if not mod then
    return nil
  end
  local rel = start == mod and "." or ("./" .. start:sub(#mod + 2))
  local pkg = is_dir(path) and (rel == "." and "./..." or (rel .. "/...")) or rel
  local cwd = mod ~= root and mod:sub(#root + 2) or nil
  return { name = "go test " .. pkg, command = "go test " .. pkg, cwd = cwd, kind = "test" }, mod
end

-- ---------------------------------------------------------------------------
-- Debugging through the IntelliJ server
-- ---------------------------------------------------------------------------

local TEST_MARKERS = {
  "@Test", "@ParameterizedTest", "@RepeatedTest", "@TestFactory", "@TestTemplate",
  "@org.junit", "@Nested", "@ArchTest",
}
-- Kotest's specs
local SPEC = ":%s*[%w_]*Spec%s*[%({]"

--- The test class a source file declares, fully qualified (nil: none). The
--- file's name for Java; for Kotlin the class of the file's name, else its
--- first class. An abstract one is no test to run.
---@param file string
---@return string?
function M.test_class(file)
  local ext = file:match("%.(%w+)$")
  if ext ~= "kt" and ext ~= "java" then
    return nil
  end
  local text = read(file)
  if not text then
    return nil
  end
  local is_test = text:find(SPEC) ~= nil
  for _, m in ipairs(TEST_MARKERS) do
    is_test = is_test or text:find(m, 1, true) ~= nil
  end
  if not is_test then
    return nil
  end
  local base = vim.fs.basename(file):gsub("%.%w+$", "")
  local body = "\n" .. text
  local name
  if body:find("[^%w_]class%s+" .. base .. "%f[^%w_]") then
    name = base
  elseif ext == "kt" then
    name = body:match("[^%w_]class%s+([%w_]+)")
  end
  if not name or body:find("abstract%s+class%s+" .. name .. "%f[^%w_]") then
    return nil
  end
  local pkg = body:match("\n%s*package%s+([%w_.]+)")
  return pkg and (pkg .. "." .. name) or name
end

--- The package the classes share: `com.acme` of `com.acme.a.FooTest` and
--- `com.acme.BarTest` ("" when none).
---@param classes string[]
---@return string
function M.common_package(classes)
  local common
  for _, c in ipairs(classes) do
    local parts = vim.split(c, ".", { plain = true })
    parts[#parts] = nil
    if not common then
      common = parts
    else
      local n = 0
      while n < #common and n < #parts and common[n + 1] == parts[n + 1] do
        n = n + 1
      end
      common = vim.list_slice(common, 1, n)
    end
  end
  return table.concat(common or {}, ".")
end

--- The test classes in `path` (a directory or a source file), fully
--- qualified, and the first one's file. Outside `build/`, in test sources
--- (not `src/main`).
---@param path string
---@return string[] classes, string? file, { class: string, file: string }[] found
function M.test_classes(path)
  local files
  if is_dir(path) then
    files = vim.fs.find(function(name)
      return name:match("%.kt$") ~= nil or name:match("%.java$") ~= nil
    end, { path = path, type = "file", limit = math.huge })
    table.sort(files)
  else
    files = { path }
  end
  local out, first, seen, found = {}, nil, {}, {}
  for _, f in ipairs(files) do
    local rel = f:sub(#path + 1)
    if not rel:find("/build/", 1, true) and not f:find("/src/main/", 1, true) and f:find("/src/", 1, true) then
      local cls = M.test_class(f)
      if cls and not seen[cls] then
        seen[cls] = true
        out[#out + 1] = cls
        found[#found + 1] = { class = cls, file = f }
        first = first or f
      end
    end
  end
  return out, first, found
end

--- The test classes `found` by the module they belong to (the nearest
--- directory with a build file, up to `path`'s project root), in order.
---@param found { class: string, file: string }[]
---@param path string
---@return { dir: string, ids: string[], file: string }[]
function M.by_module(found, path)
  local root = require("aedi.util").root()
  if not within(path, root) then
    root = path
  end
  local groups, out = {}, {}
  for _, t in ipairs(found) do
    local dir = up(vim.fs.dirname(t.file), root, function(d)
      return exists(d .. "/build.gradle.kts") or exists(d .. "/build.gradle") or exists(d .. "/pom.xml")
    end) or root
    if not groups[dir] then
      groups[dir] = { dir = dir, ids = {}, file = t.file }
      out[#out + 1] = groups[dir]
    end
    table.insert(groups[dir].ids, t.class)
  end
  return out
end

--- Debug the tests in `path` (a directory or a file) through the IntelliJ
--- server.
---
--- intellij-lsp runs one test (`test.run({ testId, uri })`), but the server
--- resolves several classes into one launch of IntelliJ's test runner
--- (`intellij.jvm.resolveTestLaunch` takes `testIds`). So the run goes through
--- intellij-lsp as it is -- its output panel, its report, the failures in
--- quickfix -- with its client wrapped to ask for all of them.
---@param path string
function M.debug(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p")):gsub("/$", "")
  local shown = vim.fn.fnamemodify(path, ":~:.")
  if not pcall(require, "intellij-lsp") then
    vim.notify("Debugging tests needs intellij-lsp.nvim", vim.log.levels.WARN)
    return
  end
  local _, _, found = M.test_classes(path)
  if #found == 0 then
    vim.notify("No test classes in " .. shown, vim.log.levels.WARN)
    return
  end
  -- One launch runs on one module's test class path (the first file's), so
  -- the classes go by module: a directory over several asks which.
  local items = M.by_module(found, path)
  if #items == 1 then
    return M._debug(items[1].ids, items[1].file, shown)
  end
  vim.ui.select(items, {
    prompt = "Debug the tests of which module?",
    format_item = function(g)
      return ("%s  (%d test class%s)"):format(vim.fs.basename(g.dir), #g.ids, #g.ids == 1 and "" or "es")
    end,
  }, function(g)
    if g then
      M._debug(g.ids, g.file, vim.fs.basename(g.dir))
    end
  end)
end

--- Debug the test classes `ids` (of one module; `file` is one of theirs).
---@param ids string[]
---@param file string
---@param shown string
function M._debug(ids, file, shown)
  local client = require("aedi.jvm").client(file)
  if not client then
    vim.notify("The IntelliJ server is not running (:Lsp starts it)", vim.log.levels.WARN)
    return
  end
  local proxy = setmetatable({}, { __index = client })
  function proxy:request(method, params, ...)
    if
      method == "workspace/executeCommand"
      and type(params) == "table"
      and params.command == "intellij.jvm.resolveTestLaunch"
    then
      params = vim.deepcopy(params)
      params.arguments = { { testIds = ids } }
    end
    return client:request(method, params, ...)
  end
  if #ids > 1 then
    vim.notify(("Debugging %d test classes in %s"):format(#ids, shown), vim.log.levels.INFO)
  end
  require("intellij-lsp.test").run({ testId = ids[1], uri = vim.uri_from_fname(file), noDebug = false }, { client = proxy })
end

--- The configuration that runs the tests in `path` (a directory or a file),
--- or nil when aedi does not know how.
---@param path string
---@param root? string
---@return aedi.Configuration?
function M.config(path, root)
  root = root or require("aedi.util").root()
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p")):gsub("/$", "")
  if not within(path, root) then
    return nil
  end
  -- the nearer of the two: a Go module inside a Gradle project is Go's
  local g, gdir = gradle(root, path)
  local o, odir = go(root, path)
  if g and o then
    return #odir > #gdir and o or g
  end
  return g or o
end

return M
