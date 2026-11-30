-- nvim -l tests/run.lua    (from the repository root)
vim.opt.rtp:prepend(vim.fn.getcwd())
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
require("aedi").setup({ store = tmp .. "/configurations.json", debug = { enabled = false } })

local failed, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    io.stderr:write(("FAIL %s\n  %s\n"):format(name, err))
  end
end
local function eq(a, b, what)
  if not vim.deep_equal(a, b) then
    error(("%s: expected %s, got %s"):format(what or "value", vim.inspect(b), vim.inspect(a)), 2)
  end
end
local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local types = require("aedi.types")
local editor = require("aedi.editor")
test("env as one line", function()
  local env = assert(types.parse_env([[A=1 B='x y' C="it's"  D=]]))
  eq(env, { A = "1", B = "x y", C = "it's", D = "" })
  eq(types.parse_env(types.format_env(env)), env)
  local _, err = types.parse_env("nope")
  assert(err:find("KEY=value"), err)
end)
test("form values round trip", function()
  local c = { name = "App", type = "spring-boot", profiles = "local,dev", args = "--x=1", env = { A = "b c" } }
  local state = { type = "spring-boot", apps = { "" }, values = editor.values_of(c) }
  eq(state.values.profiles, "local, dev")
  eq(editor.to_config(state), c)
  local _, err = editor.to_config({ type = "shell", apps = {}, values = editor.values_of({ name = "x" }) })
  eq(err, "the command is empty")
end)

local links = require("aedi.links")
test("links: JVM frame", function()
  eq(links.parse("\tat com.x.service.Foo$Inner.bar(Foo.kt:42)"), {
    line = 42,
    frame = { package = "com.x.service", class = "Foo", file = "Foo.kt" },
  })
  eq(links.parse("at java.base/java.lang.Thread.run(Thread.java:1583)").frame.package, "java.lang")
end)
test("links: path:line:col and the one under the cursor", function()
  eq(links.parse("./main.go:12:5: undefined: x"), { file = "./main.go", line = 12, col = 5 })
  local line = "a.go:1 and b.go:2"
  eq(links.parse(line, 14).file, "b.go")
  eq(links.parse("  --> src/main.rs:3:5").file, "src/main.rs")
  eq(links.parse('  File "app.py", line 3, in main'), { file = "app.py", line = 3 })
  eq(links.parse("version 1.2:3 nothing"), nil)
end)

local detect = require("aedi.detect")
local function names(list)
  return vim.tbl_map(function(c)
    return c.name
  end, list)
end
test("detect: no gradle run without the application plugin", function()
  local root = tmp .. "/norun"
  write(root .. "/gradlew", "")
  write(root .. "/build.gradle.kts", 'plugins { kotlin("jvm") }')
  eq(names(detect.all(root)), { "gradle test", "gradle build" })
end)
test("detect: go", function()
  local root = tmp .. "/go"
  write(root .. "/go.mod", "module x\n")
  write(root .. "/main.go", "package main\nfunc main() {}\n")
  write(root .. "/cmd/srv/main.go", "// x\npackage main\n")
  write(root .. "/cmd/lib/lib.go", "package lib\n")
  eq(names(detect.all(root)), { "go run .", "go run ./cmd/srv", "go test ./...", "go build ./..." })
end)
test("detect: gradle, npm, make", function()
  local root = tmp .. "/jvm"
  write(root .. "/gradlew", "")
  write(root .. "/build.gradle.kts", "plugins {\n    application\n}\n")
  write(root .. "/package.json", '{"scripts":{"test":"vitest","dev":"vite"}}')
  write(root .. "/pnpm-lock.yaml", "")
  write(root .. "/Makefile", "VAR := 1\n.PHONY: all\nall: build\nbuild:\n\tgo build\n")
  local found = detect.all(root)
  eq(vim.list_slice(names(found), 1, 3), { "gradle run", "gradle test", "gradle build" })
  assert(vim.tbl_contains(names(found), "pnpm run dev"))
  assert(vim.tbl_contains(names(found), "make all"))
  assert(vim.tbl_contains(names(found), "make build"))
  assert(not vim.tbl_contains(names(found), "make VAR"))
  eq({ found[1].type, found[1].tasks }, { "gradle", "run" })
end)

test("detect: a nested gradle build", function()
  local root = tmp .. "/nested"
  write(root .. "/gradlew", "")
  write(root .. "/settings.gradle.kts", 'rootProject.name = "app"')
  write(root .. "/build.gradle.kts", 'plugins { kotlin("jvm") }')
  write(root .. "/lib/settings.gradle.kts", 'rootProject.name = "common"')
  write(root .. "/lib/build.gradle.kts", "plugins {\n    `maven-publish`\n}\n")
  write(root .. "/core/build.gradle.kts", "") -- a subproject: no settings, not its own build
  write(root .. "/build/x/settings.gradle", "")
  local found = detect.all(root)
  eq(names(found), {
    "gradle test", "gradle build",
    "lib: gradle test", "lib: gradle build", "lib: gradle publishToMavenLocal",
  })
  eq({ found[3].cwd, found[3].kind }, { "lib", nil })
  -- no wrapper of its own: the root's, pointed at it
  eq(types.build(found[3], root).cmd, "./gradlew -p 'lib' test")
  eq(types.build(found[3], root).cwd, root)
  -- its own wrapper: run there
  write(root .. "/lib/gradlew", "")
  eq(types.build(found[3], root).cmd, "./gradlew test")
  eq(types.build(found[3], root).cwd, root .. "/lib")
end)

test("gradle: the builds of a project, a nested one's tool", function()
  local root = tmp .. "/nested"
  local util = require("aedi.util")
  local orig = util.root
  util.root = function()
    return root
  end
  local gradle = require("aedi.gradle")
  local ps = gradle.projects(root)
  eq(vim.tbl_map(function(p)
    return { p.rel, p.label }
  end, ps), { { "", "nested" }, { "lib", "lib" } })
  eq(gradle.tool(root .. "/lib"), "./gradlew") -- its own (written by the test above)
  os.remove(root .. "/lib/gradlew")
  eq(gradle.tool(root .. "/lib"), root .. "/gradlew")
  util.root = orig
end)

test("tests: what runs the tests in a directory or a file", function()
  local root = vim.fn.resolve(tmp) .. "/testsin"
  write(root .. "/gradlew", "")
  write(root .. "/settings.gradle.kts", 'include("model")')
  write(root .. "/build.gradle.kts", "")
  write(root .. "/model/build.gradle.kts", "")
  write(root .. "/model/src/test/kotlin/com/acme/FooTest.kt", "package com.acme\n\nclass FooTest {\n  @Test fun a() {}\n}\n")
  write(root .. "/model/src/test/kotlin/com/acme/BarTest.kt", "package com.acme\n\nclass BarTest {\n  @Test fun a() {}\n}\n")
  write(root .. "/model/src/test/kotlin/com/acme/Helpers.kt", "package com.acme\n\nfun helper() = 1\n")
  write(root .. "/model/src/test/kotlin/com/acme/BaseTest.kt", "package com.acme\n\nabstract class BaseTest {\n  @Test fun a() {}\n}\n")
  -- a Kotlin file whose package does not follow its directory
  write(root .. "/model/src/test/kotlin/it/FooIT.kt", "package com.acme.it\n\nclass FooIT {\n  @Test fun a() {}\n}\n")
  write(root .. "/model/src/integrationTest/kotlin/com/acme/ItTest.kt", "")
  write(root .. "/lib/settings.gradle.kts", "")
  write(root .. "/lib/core/build.gradle.kts", "")
  write(root .. "/lib/core/src/test/java/org/x/BarTest.java", "package org.x;\n\nclass BarTest {\n  @Test void a() {}\n}\n")
  write(root .. "/svc/go.mod", "module svc\n")
  write(root .. "/svc/pkg/a/a_test.go", "")
  local t = require("aedi.tests")
  local function run(path)
    local c = assert(t.config(root .. "/" .. path, root), path)
    return { c.name, c.tasks or c.command, c.cwd }
  end
  eq(run("model/src/test/kotlin/com/acme"), {
    "model: Tests in 'com.acme'",
    ":model:cleanTest :model:test --tests 'com.acme.BarTest' --tests 'com.acme.FooTest'",
  })
  eq(run("model/src/test/kotlin/it"), { "model: Tests in 'com.acme.it'", ":model:cleanTest :model:test --tests 'com.acme.it.FooIT'" })
  eq(t.test_classes(root .. "/model/src/test"), { "com.acme.BarTest", "com.acme.FooTest", "com.acme.it.FooIT" })
  eq(run("model/src/test/kotlin/com/acme/FooTest.kt"), { "model: FooTest", ":model:cleanTest :model:test --tests 'com.acme.FooTest'" })
  eq(run("model"), { "model: Tests in 'model'", ":model:cleanTest :model:test" })
  eq(run("model/src/integrationTest/kotlin"), { "model: Tests in 'model'", ":model:cleanIntegrationTest :model:integrationTest" })
  eq(run("src"), { "Tests in 'testsin'", "cleanTest test" })
  eq(run("lib/core/src/test/java/org"), { "core: Tests in 'org.x'", ":core:cleanTest :core:test --tests 'org.x.BarTest'", "lib" })
  eq(t.common_package({ "com.acme.a.FooTest", "com.acme.BarTest" }), "com.acme")
  -- debugging goes by module: one launch runs on one module's class path
  local _, _, found = t.test_classes(root)
  eq(vim.tbl_map(function(g)
    return { g.dir:sub(#root + 2), g.ids }
  end, t.by_module(found, root)), {
    { "lib/core", { "org.x.BarTest" } },
    { "model", { "com.acme.BarTest", "com.acme.FooTest", "com.acme.it.FooIT" } },
  })
  eq(run("lib"), { "lib: Tests in 'lib'", "cleanTest test", "lib" })
  eq(run("svc/pkg"), { "go test ./pkg/...", "go test ./pkg/...", "svc" })
  eq(run("svc/pkg/a/a_test.go"), { "go test ./pkg/a", "go test ./pkg/a", "svc" })
end)

test("build: spring boot on gradle and maven, shell, gradle", function()
  local g = tmp .. "/sb-gradle"
  write(g .. "/gradlew", "")
  local l = assert(types.build({ name = "a", type = "spring-boot", launcher = "bootRun", profiles = "local, dev", args = "--server.port=1" }, g))
  eq(l.cmd, "./gradlew bootRun --args='--spring.profiles.active=local,dev --server.port=1'")
  eq(l.cwd, g)
  eq(types.build({ name = "a", type = "spring-boot", launcher = "bootRun", module = "svc/api" }, g).cmd, "./gradlew :svc:api:bootRun")
  local m = tmp .. "/sb-maven"
  write(m .. "/mvnw", "")
  eq(
    types.build({ name = "a", type = "spring-boot", launcher = "bootRun", profiles = "local", module = "api" }, m).cmd,
    "./mvnw spring-boot:run -pl api -Dspring-boot.run.profiles=local"
  )
  eq(types.build({ name = "t", type = "gradle", tasks = "test", args = "--info" }, g).cmd, "./gradlew test --info")
  local s = types.build({ name = "s", command = "go run .", args = "a", cwd = "sub" }, "/r")
  eq({ s.cmd, s.cwd }, { "go run . a", "/r/sub" })
  local _, err = types.build({ name = "x", type = "gradle", tasks = "test" }, tmp .. "/nothing")
  assert(err and err:find("no gradlew"), err)
end)
test("split args", function()
  eq(types.split_args([[-Xmx1g "-Dx=a b" 'c d' '']]), { "-Xmx1g", "-Dx=a b", "c d", "" })
end)
test("build: through the IntelliJ server", function()
  if vim.fn.executable("rg") ~= 1 then
    return
  end
  local root = tmp .. "/ij"
  write(root .. "/gradlew", "")
  write(root .. "/app/src/main/kotlin/x/App.kt", "package x.y\n\n@SpringBootApplication\nclass App\n\nfun main(args: Array<String>) {}\n")
  write(root .. "/tool/src/main/java/t/Tool.java", "package t;\nclass Tool { public static void main(String[] a) {} }\n")
  local jvm = require("aedi.jvm")
  eq(vim.tbl_map(function(m)
    return m.class
  end, jvm.mains(root)), { "t.Tool", "x.y.AppKt" })
  local l = assert(types.build({ name = "s", type = "spring-boot", module = "app", profiles = "local", vm = "-Xmx1g" }, root))
  eq(l.intellij.mainClass, "x.y.AppKt")
  eq(l.intellij.args, { "--spring.profiles.active=local" })
  eq(l.intellij.vmArgs, { "-Xmx1g" })
  eq(l.cmd, "java -Xmx1g x.y.AppKt --spring.profiles.active=local")
  local a = assert(types.build({ name = "t", type = "application", main = "t.Tool", args = "a 'b c'" }, root))
  eq({ a.intellij.mainClass, a.intellij.args }, { "t.Tool", { "a", "b c" } })
  assert(types.debuggable({ type = "application" }))
  assert(not types.debuggable({ type = "spring-boot", launcher = "bootRun" }))
end)
test("spring: apps and profiles", function()
  local root = tmp .. "/sb"
  write(root .. "/gradlew", "")
  write(root .. "/svc/src/main/kotlin/App.kt", "@SpringBootApplication\nclass App")
  write(root .. "/lib/src/test/kotlin/T.kt", "@SpringBootApplication\nclass T")
  write(root .. "/svc/src/main/resources/application.yml", "a: 1\n---\nspring.config.activate.on-profile: docker\n")
  write(root .. "/svc/src/main/resources/application-local.yml", "")
  write(root .. "/svc/src/main/resources/application-openapi.properties", "")
  local spring = require("aedi.spring")
  if vim.fn.executable("rg") == 1 then
    eq(spring.apps(root), { "svc" })
    local found = detect.all(root)
    eq({ found[1].name, found[1].type, found[1].module }, { "svc", "spring-boot", "svc" })
  end
  eq(spring.profiles(root, "svc"), { "docker", "local", "openapi" })
end)

local store = require("aedi.store")
test("store: put, rename, last, delete", function()
  local root = "/proj"
  store.put({ name = "A", command = "a" }, nil, root)
  store.put({ name = "B", command = "b", cwd = "." }, nil, root)
  eq(store.get("B", root), { name = "B", command = "b" })
  store.set_last({ name = "A", command = "a" }, root)
  store.put({ name = "A2", command = "a2" }, "A", root)
  eq(store.last(root), { name = "A2", command = "a2" })
  local ok = pcall(store.put, { name = "B", command = "x" }, "A2", root)
  eq(ok, false, "rename onto an existing name")
  store.reload()
  eq(names(store.list(root)), { "A2", "B" }, "persisted")
  store.delete("A2", root)
  eq(names(store.list(root)), { "B" })
  eq(store.last(root), nil)
end)

test("store: frecency", function()
  local root = "/frec"
  store.put({ name = "A", command = "a" }, nil, root)
  store.put({ name = "B", command = "b" }, nil, root)
  for _ = 1, 3 do
    store.set_last({ name = "B", command = "b" }, root)
  end
  store.set_last({ name = "A", command = "a" }, root)
  assert(store.score("B", root) > store.score("A", root))
  assert(store.score("A", root) > store.score("never", root))
  -- a month-old habit counts for less than today's
  local month = os.time() + 40 * 86400
  assert(store.score("B", root, month) < store.score("A", root))
end)

local console = require("aedi.console")
test("console: run, exit code, rerun in the same tab", function()
  local dir = tmp .. "/run"
  vim.fn.mkdir(dir, "p")
  local c = { name = "t", command = "printf '%s' \"$X\"; exit 3", cwd = dir, env = { X = "hello" } }
  local run = assert(console.start(c))
  assert(vim.wait(5000, function()
    return run.code ~= nil
  end), "did not exit")
  eq(run.code, 3)
  local text = table.concat(vim.api.nvim_buf_get_lines(run.buf, 0, -1, false), "\n")
  assert(text:find("hello", 1, true), text)
  local again = assert(console.start(c))
  eq(#console.runs, 1, "one tab per configuration")
  vim.wait(5000, function()
    return again.code ~= nil
  end)
  eq(vim.api.nvim_buf_is_valid(run.buf), false, "old output buffer is gone")
  console.close()
  eq(#console.runs, 0)
  eq(console.visible(), true, "closing the last tab leaves the panel up, empty")
  console.hide()
  console.show()
  eq(console.visible(), true, "the panel opens with nothing run")
  console.hide()
end)

test("console: an external tab", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local stopped = false
  local run = console.external({ key = "x", name = "Ext", buf = buf, stop = function()
    stopped = true
  end })
  eq(console.running(run), false, "idle until it runs")
  console.show_run(run)
  console.set_state(run, "running")
  eq(console.running(run), true)
  assert(vim.wo[console.win].winbar:find("●", 1, true))
  -- a new run follows the output again, wherever it was left
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(("x\n"):rep(50), "\n"))
  vim.api.nvim_win_set_cursor(console.win, { 3, 0 })
  console.set_state(run, "exited", 0)
  console.set_state(run, "running")
  eq(vim.api.nvim_win_get_cursor(console.win)[1], vim.api.nvim_buf_line_count(buf))
  eq(console.stop(run), true)
  eq(stopped, true)
  console.set_state(run, "exited", 1)
  eq(run.code, 1)
  eq(console.external({ key = "x", name = "Ext2", buf = buf }), run, "one tab per key")
  console.close()
  eq(vim.api.nvim_buf_is_valid(buf), true, "closing the tab leaves the producer's buffer")
  console.hide()
end)

test("grep: levels, overrides, off", function()
  local grep = require("aedi.grep")
  local function marks(lines)
    return vim.tbl_map(function(l)
      return grep.match(l) or "-"
    end, lines)
  end
  local lines = { "2026 ERROR boom", "2026  WARN careful", "2026 INFO fine", "2026 DEBUG noise", "WARNINGS nope", "select 1" }
  eq(marks(lines), { "AediLogError", "AediLogWarn", "-", "AediLogDebug", "-", "-" })
  require("aedi.config").options.grep = { warn = false, sql = { pattern = [[\v<select>]], hl = { bg = "#102030" } } }
  grep.configure()
  eq(marks(lines), { "AediLogError", "-", "-", "AediLogDebug", "-", "AediGrep_sql" })
  require("aedi.config").options.grep = {}
  grep.configure()
end)

test("gradle: tasks from the init script's JSON", function()
  local json = vim.json.encode({
    { name = "app:test", group = "verification", description = "Runs the tests." },
    { name = "prepareKotlinIdeaImport", group = "", description = "" },
    { name = "app:bootRun", group = "application", description = "Runs it." },
    { name = "build", group = "build", description = "Builds." },
    { name = "app:build", group = "build", description = "Builds." },
    { name = "openApi", group = "openapi", description = "Generates." },
  })
  eq(vim.tbl_map(function(t)
    return t.group .. " " .. t.name
  end, require("aedi.gradle").from_json(json)), {
    "Application app:bootRun",
    "Build build",
    "Build app:build",
    "Verification app:test",
    "Openapi openApi",
    "Other prepareKotlinIdeaImport",
  })
  assert(vim.uv.fs_stat(require("aedi.gradle").init_script()), "the init script ships with the plugin")
end)
test("gradle: fingerprint follows build files", function()
  local gradle = require("aedi.gradle")
  local root = tmp .. "/fp"
  write(root .. "/settings.gradle.kts", "a")
  write(root .. "/sub/build.gradle.kts", "b")
  local a = gradle.fingerprint(root)
  eq(gradle.fingerprint(root), a)
  write(root .. "/sub/build.gradle.kts", "bb")
  assert(gradle.fingerprint(root) ~= a)
end)

test("env: mise's environment under the configuration's", function()
  local bin = tmp .. "/bin"
  write(bin .. "/mise", "#!/bin/sh\necho \"called\" >> " .. tmp .. "/mise.calls\nprintf '{\"JAVA_HOME\":\"/jdk/21\",\"FOO\":\"mise\"}'\n")
  vim.fn.setfperm(bin .. "/mise", "rwxr-xr-x")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  local env = require("aedi.env")
  env.reset()
  local root = tmp .. "/miseproj"
  write(root .. "/build.txt", "")
  eq(env.project(root), nil, "no mise config, no mise")
  write(root .. "/mise.toml", "[tools]\njava = '21'\n")
  eq(env.merge(root, { FOO = "mine" }), { JAVA_HOME = "/jdk/21", FOO = "mine" })
  env.project(root)
  eq(#vim.fn.readfile(tmp .. "/mise.calls"), 1, "asked once while the config is unchanged")
  vim.env.PATH = path
  env.reset()
end)

test("jvm command line: found and shortened", function()
  local j = require("aedi.jvmcmd")
  assert(j.runs("/jdk/bin/java -Xmx1g -cp a.jar:b.jar x.Main --p=1", "x.Main"))
  assert(not j.runs("/bin/zsh -c java x.Main", "x.Main"))
  assert(not j.runs("/jdk/bin/java -cp a.jar x.MainKt", "x.Main"))
  eq(j.shorten("/jdk/bin/java -Xmx1g -cp a.jar:b.jar:c.jar x.Main --p=1"), "/jdk/bin/java -Xmx1g -cp <3 entries> x.Main --p=1")
  assert(next(j.processes()), "ps lists processes")
  assert(j.carries("/jdk/bin/java -Daedi.launch=1-2-3 x.Main", "1-2-3"))
  assert(not j.carries("/jdk/bin/java -Daedi.launch=1-2-33 x.Main", "1-2-3"))
  eq(j.mark_of({ "-Xmx1g", "-Daedi.launch=9-9-9" }), "9-9-9")
  eq(j.parse("/jdk/bin/java -Xmx1g -Daedi.launch=1 -cp a.jar:b.jar x.Main --p=1 two", "x.Main"), {
    java = "/jdk/bin/java",
    vm = { "-Xmx1g" },
    classpath = { "a.jar", "b.jar" },
    main = "x.Main",
    args = { "--p=1", "two" },
  })
end)

test("gradle: recent lines and suggestions", function()
  local g = require("aedi.gradle")
  local root = tmp .. "/recent"
  vim.fn.mkdir(root, "p")
  g.remember(root, "build")
  g.remember(root, "build -x test")
  g.remember(root, "build")
  eq(g.recent(root), { "build", "build -x test" })
  g.forget(root, "build")
  eq(g.recent(root), { "build -x test" })
  local items = g.suggest(root, "")
  eq({ items[1].text, items[1].recent }, { "build -x test", true })
  items = g.suggest(root, "bld")
  eq(items[1].text, "build -x test")
end)

test("extension: a registered type -- form, build, debug, store, detector", function()
  local debugged
  types.register("engine", {
    label = "Engine",
    fields = { "name", "level", "args", "env" },
    field_specs = { level = { label = "Level", placeholder = "the first" } },
    build = function(c, root)
      if not c.level then
        return nil, "no level"
      end
      return { cmd = "engine " .. c.level .. (c.args and (" " .. c.args) or ""), cwd = root, env = c.env, level = c.level }
    end,
    debug = function(launch, c)
      debugged = { launch.level, c.name }
    end,
    choose = {
      level = function(ctx, done)
        ctx.values.level = "boss"
        done()
      end,
    },
  })
  eq(types.order[#types.order], "shell", "shell stays last")
  eq(types.order[#types.order - 1], "engine")
  eq(types.label({ type = "engine" }), "Engine")
  eq(types.fields.level.label, "Level")
  local c = { name = "Boss", type = "engine", level = "boss", args = "--fast" }
  eq(types.build(c, "/r").cmd, "engine boss --fast")
  eq(select(2, types.build({ name = "x", type = "engine" }, "/r")), "no level")
  assert(types.debuggable(c), "a type with debug is debuggable")
  -- the form round trip keeps the type's own field
  local state = { type = "engine", apps = {}, values = editor.values_of(c) }
  eq(editor.to_config(state), { name = "Boss", type = "engine", level = "boss", args = "--fast" })
  -- debug goes to the type's own
  require("aedi.console").start(c, { debug = true })
  eq(debugged, { "boss", "Boss" })
  -- saved with its own field
  local store = require("aedi.store")
  store.put(c, nil, "/engine-project")
  eq(store.get("Boss", "/engine-project").level, "boss")
  -- a detector from the options
  local root = tmp .. "/engine-root"
  vim.fn.mkdir(root, "p")
  local opts = require("aedi.config").options
  opts.detectors = { function()
    return { { name = "Play", type = "engine", level = "intro", kind = "run" } }
  end }
  local found = require("aedi.detect").all(root)
  eq(found[#found].name, "Play")
  opts.detectors = {}
end)

vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
