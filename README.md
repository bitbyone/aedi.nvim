# aedi.nvim

Run configurations, a Run panel and a Debug panel for Neovim, the way IntelliJ
IDEA has them. ("aedi" is "idea" backwards.)

- **Run configurations**: any shell command with its arguments, working
  directory and environment. They work for any language and build tool. The
  ones the project already has are offered too: `gradlew run/test/bootRun`,
  `go run ./cmd/...`, `cargo run`, npm scripts and make targets.
- **Run panel**: a split across the bottom with one tab per configuration.
  Each tab is a terminal, so colours and stdin work. Its winbar shows status
  and exit code. `<CR>` on a stack frame or `file:line` opens it.
- **Debug panel** (nvim-dap-ui): frames, variables and watches across the
  bottom, with a Console tab beside Variables: the Console while the program
  runs, Variables when it stops at a breakpoint. When the session ends the
  panel stays up, on the Console with how it ended. Long values open in a framed,
  wrapped popup. Only one of the two panels is on screen at a time: showing
  one hides the other.

## Install

lazy.nvim:

```lua
{
  "bitbyone/aedi.nvim",
  opts = {},
  keys = {
    { "<leader>Rr", function() require("aedi").pick() end, desc = "Run configuration…" },
    { "<leader>RR", function() require("aedi").rerun() end, desc = "Rerun last" },
    { "<leader>Rp", function() require("aedi").toggle() end, desc = "Run panel" },
    { "<leader>Rs", function() require("aedi").stop() end, desc = "Stop" },
  },
}
```

Requires Neovim 0.11+. [snacks.nvim](https://github.com/folke/snacks.nvim)
gives the picker its actions; without it, `vim.ui.select` is used.

## Run configurations

`:AediRun` (or `require("aedi").pick()`) lists the saved configurations
together with the ones found in the project. The ones you run most, and
most recently, come first (frecency).

| key | |
| --- | --- |
| `Enter` | run |
| `Ctrl-D` | debug (Application, Spring Boot, a registered type that debugs) |
| `Ctrl-E` | edit; a found configuration is saved as a copy of your own |
| `Ctrl-N` | new |
| `Ctrl-Y` | duplicate |
| `Ctrl-X` | delete |

There are four types built in, and you can add your own
([Extending aedi](#extending-aedi)):

| type | fields | runs |
| --- | --- | --- |
| **Application** | main class, arguments, VM options, environment, directory | the main class through the IntelliJ server (Run and **Debug**) |
| **Spring Boot** | launch, module, profiles, arguments, VM options, environment | its application's main class through the IntelliJ server, profiles as `--spring.profiles.active` (Run and **Debug**); or with launch `bootRun`, `./gradlew [:module:]bootRun --args='…'` / `./mvnw spring-boot:run -Dspring-boot.run.profiles=…` |
| **Gradle** | tasks, arguments, directory, environment | `./gradlew <tasks> <arguments>`; with a directory (a nested build such as `lib/`), its own wrapper there, or the root's with `-p <directory>` |
| **Shell command** | command, arguments, directory, environment | the command, through `'shell'` |

Application and Spring Boot launch through
[intellij-lsp.nvim](https://github.com/JetBrains/intellij-lsp.nvim), as its
Run / Debug lenses do. The project's build tool builds first, then the
program runs (or is debugged) as IntelliJ's Application configuration would
run it. The IntelliJ server has to be running. Debug opens the Debug panel.
`Ctrl-D` in the list, `:AediDebug` and `d` in the Run panel debug.

`c` in the Run panel shows what the current tab runs, in a popup. For an
IntelliJ launch that is the JVM's actual command line:
- `java`, so which JDK ran;
- every VM option, one per line;
- the main class and its arguments;
- the environment;
- the classpath, entry by entry, last.

`y` copies it.

The server starts that JVM itself and does not say how, so aedi finds it in
`ps` once the build is through. Each aedi launch gives its JVM a mark of its
own (`-Daedi.launch=…`), so two runs of the same class are never confused. A
Run lens launch carries no mark and is matched by its main class, as the
popup says. Nothing is written into the output.

Main classes (`fun main`, `static void main` under `src/main`) are offered
as Application configurations.
Spring Boot applications are found by their `@SpringBootApplication` under
`src/main`, one configuration each. Their profiles come from
`application-<profile>.yml|yaml|properties` and from `on-profile:` documents.

The form is a float, laid out like this:

```
╭ Run configuration · access-control ─────────────────────────────────╮
│  TYPE          Spring Boot                             Enter change │
│  NAME          access-control                                       │
│  PROFILES      local                    local · openapi  Enter pick │
│  ARGUMENTS     none (program arguments, e.g. --server.port=8081)    │
│  ENVIRONMENT   KEY=value KEY2='with space'                          │
│                                                                     │
│  RUNS          ./gradlew bootRun --args='--spring.profiles.active=local'
│                in ~/workspace/my2n/access-control                   │
╰ Tab next · Enter pick · :w save · Ctrl-Enter save and run · q close ╯
```

- Each value is one line of text, edited like any text.
- `Enter` on Type, Profiles or Module offers their choices; profiles are
  ticked in a list.
- `RUNS` follows as you type, so it always shows how the profile gets
  activated.

Configurations are stored per project in
`stdpath("data")/aedi/configurations.json`, keyed by the project root (the
working directory by default). Nothing is written into the project.

## Extending aedi

aedi is the core: configurations, the form, the Run panel and the Debug
panel. A tool it does not know plugs in through three extension points.

**A type of configuration.** It gets its own fields in the form, what Run
runs, and optionally how Debug debugs:

```lua
require("aedi.types").register("my_engine", {
  label = "My engine",
  fields = { "name", "level", "args", "env" }, -- "name" first
  field_specs = { level = { label = "Level", placeholder = "the first one" } },
  -- What Run runs, in a Run panel tab (or nil and why not). The launch may
  -- carry anything `debug` needs.
  build = function(c, root)
    return { cmd = "my-engine " .. (c.level or ""), cwd = root, env = c.env, level = c.level }
  end,
  -- Optional: Debug (Ctrl-D, :AediDebug, d in the Run panel).
  debug = function(launch, c)
    require("dap").run({ type = "my_engine", request = "launch", name = c.name, level = launch.level })
  end,
  -- Optional: Enter on a field. Set ctx.values, then call done().
  choose = {
    level = function(ctx, done)
      vim.ui.select({ "intro", "boss" }, {}, function(l)
        if l then
          ctx.values.level = l
          done()
        end
      end)
    end,
  },
})
```

A saved configuration keeps the type's own fields (`level`).

**Configurations found in the project.** A detector is a function of the
project root:

```lua
require("aedi").setup({
  detectors = {
    function(root)
      if vim.uv.fs_stat(root .. "/engine.toml") then
        return { { name = "Play", type = "my_engine", kind = "run" } }
      end
      return {}
    end,
  },
})
```

**A debug adapter that runs the program itself** and sends its output as DAP
`output` events. That output becomes a Run panel tab, and the Debug panel's
Console while the session runs:

```lua
require("aedi.debug").output_tab({
  name = "My engine",
  match = function(session) return session.config.type == "my_engine" end,
})
```

Plus `require("aedi.debug").listen(match)` for a debug adapter whose
program runs in a Run panel tab ([Debugging](#debugging)).

## Gradle tasks

`:AediGradle` (`require("aedi").gradle()`) is a command prompt with
suggestions, like a shell's history and completion. The suggestions are your
recent task lines and every task of every project, with its group and
description, the way IntelliJ's Gradle tool window lists them. A subproject's
tasks go by their path: `:model:test`.

- **Typing** filters the suggestions fuzzily on the first word, so
  `test --tests '*Foo'` still offers `test`. Nothing gets selected, so Enter
  runs exactly what you typed.
- **`↓` / `↑`** (also `Ctrl-J` / `Ctrl-K`, `Ctrl-N` / `Ctrl-P`, `Tab`; `prompt.next` / `prompt.prev` in setup) put the suggestion under
  the cursor into the input, where you can run it or edit it. The list stays
  as your typing left it.
- **Enter** runs the input in the Run panel and remembers it as a recent line
  for the project.
- **`Ctrl-X`** forgets a recent line.
- **`Ctrl-T`** switches to the next build when the project has a Gradle build
  of its own nested in it (a `lib/` with its own settings file or wrapper,
  published as a jar or pulled in with `includeBuild`). The title shows the
  builds, the current one highlighted. Each build has its own tasks and recent
  lines, and what you run in a nested build runs there.

The list comes from a background run of `./gradlew help`. It runs at low
priority with the plugin's init script (`gradle/aedi-tasks.gradle`), which
writes the tasks as JSON. That run happens a few seconds after Neovim starts
in a Gradle project, for the root build and then each nested one (one Gradle
at a time), and again for a build when one of its build files changes. Nothing shows while
it runs.

The list is kept per project in `stdpath("data")/aedi/gradle/`. It is keyed by
the build files, so a build that has not changed is not indexed again. In the
form of a Gradle configuration, `Enter` on Tasks picks from the same list: in the build its Directory names,
and choosing in another build sets Directory to it.
`setup({ gradle = { index = false } })` turns indexing off.

## mise

A project with a [mise](https://mise.jdx.dev) config (`mise.toml`,
`.mise.toml`, `.tool-versions`, …) runs in the environment mise sets for it
(`mise env --json` in the project root). That covers `JAVA_HOME` and `PATH`
for the JDK the project pins, among others. It applies even when Neovim was
not started from a shell where mise had already activated that directory.

It applies to:
- the background Gradle index;
- Gradle and Shell command configurations, whose own `env` still wins.

Application and Spring Boot launches get the same environment. The JVM that
runs them is the one the IntelliJ server chose. To make that JDK the mise
one, hand the server mise's `JAVA_HOME`. One way is to set it as the
configured project's `env` and as `defaultSdk` in intellij-lsp's
initialization options, both taken from `require("aedi.env").project(root)`.

The form's `RUNS` lines say when mise's environment is used. It does nothing
without `mise` on `PATH`; `setup({ mise = false })` turns it off.

## Run panel

| key (normal mode) | |
| --- | --- |
| `r` | rerun |
| `Ctrl-C` | stop (sends Ctrl-C; press again to kill) |
| `x` | close the tab; it stops the process if it is still running |
| `e` | edit the configuration, or save an ad-hoc command as one |
| `Enter` | go to the file or stack frame under the cursor |
| `c` | the command line it runs, in full (`y` copies it) |
| `Tab` / `Shift-Tab` | next / previous tab |
| `q` | hide the panel |
| `<Esc>` | go back to the editor |
| `i` | type into the program |

`<CR>` understands these:

- JVM stack frames (`at com.x.Foo.bar(Foo.kt:42)`). A frame is found in the
  project, otherwise through the language server, so library frames open in
  their sources.
- `path:line[:col]` from any tool.
- Python tracebacks.

### Log colours

Lines in the output are coloured by level, as IntelliJ's Grep Console colours them:

| level | colour |
| --- | --- |
| ERROR, FATAL, SEVERE | dark red ground (`AediLogError`) |
| WARN, WARNING | dark orange ground (`AediLogWarn`) |
| INFO | none |
| DEBUG, TRACE | dimmed text (`AediLogDebug`) |

Each rule is a vim regex and a highlight. You can turn a rule off, change it
or add your own:

```lua
require("aedi").setup({
  grep = {
    warn = false,                                          -- off
    error = { hl = { bg = "#4a1010" } },                   -- another colour
    debug = { pattern = [[\v<(DEBUG|TRACE|FINE)>]] },       -- more words
    sql = { pattern = [[\v<(select|insert)>]], hl = "Special", order = 40 },
  },
})
```

The first rule that matches colours the whole line. Rules are tried by `order`:
error 10, warn 20, debug 30, others 100 unless set. Only lines on screen are
checked, so a long log stays fast.

## Commands and API

| command | Lua | |
| --- | --- | --- |
| `:AediRun [name]` | `pick()`, `run(name_or_config)` | pick and run |
| `:AediGradle [task…]` | `gradle()` | pick a Gradle task (or run the one given) |
| `:AediDebug [name]` | `pick_debug()`, `debug(name_or_config)` | pick and debug |
| `:AediRerun` | `rerun()` | run the last configuration again |
| `:AediEdit [name]`, `:AediNew` | `edit(name)`, `new()` | edit or create a configuration |
| `:AediStop` | `stop()` | stop the current tab |
| `:AediConsole` | `toggle()` | open, focus or hide the panel |
| `:AediExec {cmd}` | `exec(cmd, opts)` | run a command once, without saving it |
| | `run_kind("test")` | run the project's detected test, build or run |
| | `run_tests(path)` | run the tests in a directory or file, as IntelliJ's Run 'Tests in …': the build, subproject and source set worked out, the test classes by their `package` declarations (`:model:cleanTest :model:test --tests 'com.acme.FooTest'`, cleaned first so it runs every time), or `go test ./pkg/...`; the current file without a path. Bind it in your file tree |
| | `debug_tests(path)` | debug them through the IntelliJ server (intellij-lsp.nvim): the test classes there in one launch of IntelliJ's test runner, under the debugger |

## Options

```lua
require("aedi").setup({
  store = vim.fn.stdpath("data") .. "/aedi/configurations.json",
  root = function() return vim.uv.cwd() end,   -- the project of a configuration
  detect = true,                               -- offer the project's own configurations
  detectors = {},                              -- extra: function(root) -> configurations
  console = { height = 15 },
  prompt = { next = { "<Down>", "<C-n>", "<Tab>", "<C-j>" }, prev = { "<Up>", "<C-p>", "<S-Tab>", "<C-k>" } },
  debug = { enabled = true },
  on_panel = nil,   -- function(win): a window aedi draws its own winbar in
  ignore_buf = nil, -- function(buf): a split buffer that is not code (focus skips it)
})
```

## Debugging

These hooks go into the nvim-dap-ui spec:

```lua
{
  "rcarriga/nvim-dap-ui",
  opts = function(_, opts)
    require("aedi.debug").patch_dapui()
    return vim.tbl_deep_extend("force", opts, { layouts = require("aedi.debug").layouts })
  end,
}
```

Then choose which sessions get the Debug panel instead of dap-ui's own layout:

```lua
require("aedi.debug").listen(function(session) return session.config.type == "delve" end)
```

The Console tab of such a session is the current tab of the Run panel. For
[intellij-lsp.nvim](https://github.com/JetBrains/intellij-lsp.nvim), call
`require("aedi.integrations.intellij_lsp").setup()` after its setup. Its
sessions then get the Debug panel, with the plugin's run output as the Console tab.

`require("aedi.debug").toggle()` hides the Debug panel, or brings it back. With no
session running it opens empty, as the Run panel does with nothing running:
the layout, and the last session's output in the Console tab.

## Tests

```sh
nvim -l tests/run.lua
```
