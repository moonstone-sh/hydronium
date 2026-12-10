package.path = "src/?.lua;src/?/init.lua;../meteorite/src/?.lua;../meteorite/src/?/init.lua;" .. package.path

local runner = require("hydronium_lab_cli.runner")
-- Hosted by Ballad (Lua 5.4), the planner must not need lfs (ABI 5.1 here)
-- just to load: it is loaded on first use by the CLI's own filesystem calls.
assert(package.loaded.lfs == nil, "requiring the runner must not load LuaFileSystem")

local tree = {
  src = "directory",
  ["src/components"] = "directory",
  ["src/components/Input.stories.luax"] = "file",
  ["src/Status.stories.lua"] = "file",
  ["src/Guide.stories.md"] = "file",
  ["src/Interactive.stories.mdx"] = "file",
  ["src/not-a-story.lua"] = "file",
  ["src/outside"] = "link",
}
local children = {
  src = { "not-a-story.lua", "outside", "components", "Status.stories.lua", "Guide.stories.md", "Interactive.stories.mdx" },
  ["src/components"] = { "Input.stories.luax" },
}
local fs = {
  mode = function(path) return tree[path] end,
  entries = function(path) return children[path] end,
}

local paths = assert(runner.scan({ roots = { "src" } }, fs))
assert(#paths == 4)
assert(paths[1] == "src/Guide.stories.md")
assert(paths[2] == "src/Interactive.stories.mdx")
assert(paths[3] == "src/Status.stories.lua")
assert(paths[4] == "src/components/Input.stories.luax")

package.preload["test_lab_host"] = function()
  return { plan = function(input)
    return { files = { [input.state_dir .. "/main.lua"] = "return true\n" }, command = "test-host", url = "http://test/lab/" }
  end }
end

local original_read = runner.read_config
runner.read_config = function()
  return { roots = { "src" }, module_roots = { "src", "shared" }, title = "Test", project_name = "test", project_id = "test", host = "test_lab_host", base_path = "/lab" }
end
local plan = assert(runner.plan({ fs = fs, dry_run = true }))
runner.read_config = original_read
assert(plan.adapter == "test_lab_host")
assert(plan.command == "test-host")
assert(plan.files[".hydronium/lab/config.lua"]:find('base_path = "/lab"', 1, true))
assert(plan.files[".hydronium/lab/config.lua"]:find('module_roots = { "src", "shared" }', 1, true))

local setup = assert(runner.initialize({ dry_run = true }))
assert(#setup.commands == 4, "Lab setup must remain one small, repeatable transaction")
local setup_text = table.concat(setup.commands, "\n")
assert(setup_text:find("moon add %-%-dev %-%-no%-sync hydronium/lab hydronium/ink%-lab hydronium/meteorite"))
assert(setup_text:find("moon add %-%-tool %-%-no%-sync moonstone/meteorite"))
assert(not setup_text:find("hydronium/lab%-cli", 1, false), "the running Lab tool must not add itself again")
assert(setup_text:find("moon exec %-%-dev %-%- hydronium%-lab dev"))

local executed = {}
assert(runner.initialize({ execute = function(command)
  executed[#executed + 1] = command
  return true, "exit", 0
end }))
assert(#executed == #setup.commands, "repeat setup must execute the same idempotent commands")

local env_command = runner.command_with_environment("test-host", { LUA_PATH = "one;two", LAB_VALUE = "has a space" })
assert(env_command:find("test%-host"))
assert(env_command:find("LUA_PATH", 1, true))
assert(env_command:find("has a space", 1, true))

local invalid = runner.scan({ roots = { "../outside" } }, fs)
assert(invalid == nil, "escaping root must fail")

local overlapping, overlap_err = runner.scan({ roots = { "src", "src/components" } }, fs)
assert(overlapping == nil and overlap_err:find("overlap", 1, true), "overlapping roots must fail before enumeration")

local linked_root, linked_err = runner.scan({ roots = { "linked" } }, {
  mode = function() return "link" end,
  entries = function() return {} end,
})
assert(linked_root == nil and linked_err:find("symbolic link", 1, true), "a symlink root must not escape containment")

local hostile, hostile_err = runner.scan({ roots = { "src" } }, {
  mode = function(path) return path == "src" and "directory" or "file" end,
  entries = function() return { "../Outside.stories.lua" } end,
})
assert(hostile == nil and hostile_err:find("invalid entry", 1, true), "enumerator entries must remain basenames")

print("hydronium_lab_cli.runner: ok")

local customization = assert(runner.customize({ dry_run = true }))
assert(customization.files[".lab/Workbench.luax"]:find('require("hydronium_ink_lab.components")', 1, true))
local copy = assert(runner.customize({ dry_run = true, copy_shell = true, read_source = function(package_name)
  if package_name == "hydronium/ink-lab" then return 'local workbench = require("hydronium_lab.workbench")\nreturn { Document = Document, Shell = Shell, InkControls = InkControls, InkPreferences = InkPreferences }' end
  return 'return { Shell = function() end }'
end }))
assert(copy.files[".lab/Workbench.luax"]:find('require("LabChrome")', 1, true))
assert(copy.files[".lab/Workbench.luax"]:find('return Document', 1, true))
assert(copy.files[".lab/LabChrome.luax"])

-- The pipeline adapter consumes the same host plan and emits deterministic
-- paths relative to its dedicated sink directory.
package.path = "../../ballad/src/?.lua;../../ballad/src/?/init.lua;" .. package.path
local plugin = require("hydronium_lab_cli.ballad")
local graph = require("ballad.graph")
local original_plan = runner.plan
runner.plan = function(opts)
  assert(opts.config.renderer == "dom")
  return { adapter="test", command="test-host", files={
    [opts.state_dir .. "/main.lua"]="return true\n",
    [opts.state_dir .. "/config.lua"]="return {}\n",
  } }
end
local assets = plugin.prepare({graph=graph.Graph.new(), fail=function(message) error(message) end}, {}, {config={renderer="dom"}})
assert(#assets.assets == 2)
assert(assets.assets[1].virtual_path == "config.lua")
assert(assets.assets[2].virtual_path == "main.lua")
assert(assets.assets[2].content == "return true\n")
assert(not pcall(plugin.prepare, {fail=function(message) error(message) end}, {}, {state_dir="../outside"}))

-- Ballad >= 0.5.1: the planner scans through ctx.fs (lstat + list), never lfs.
local seen_fs = "unset"
runner.plan = function(opts)
  seen_fs = opts.fs
  return { adapter="test", command="test-host", files={ [opts.state_dir .. "/main.lua"]="return true\n" } }
end
local fs_calls = {}
local ctx_fs = {
  lstat = function(path)
    fs_calls[#fs_calls + 1] = "lstat " .. path
    if tree[path] then return { type = tree[path], size = 0, modified = 0 } end
    return nil, "cannot obtain information from file '" .. path .. "'"
  end,
  list = function(path)
    fs_calls[#fs_calls + 1] = "list " .. path
    return children[path]
  end,
}
plugin.prepare({graph=graph.Graph.new(), fail=function(message) error(message) end, fs=ctx_fs}, {}, {config={renderer="dom"}})
assert(type(seen_fs) == "table", "ctx.fs must reach the planner")
assert(seen_fs.mode("src") == "directory" and seen_fs.mode("src/outside") == "link" and seen_fs.mode("missing") == nil)
assert(seen_fs.entries("src/components")[1] == "Input.stories.luax")
assert(fs_calls[1] == "lstat src" and fs_calls[#fs_calls] == "list src/components", "mode uses lstat, entries uses list")
runner.plan = original_plan
local via_ctx = assert(runner.scan({ roots = { "src" } }, seen_fs))
assert(#via_ctx == 4 and via_ctx[4] == "src/components/Input.stories.luax", "scan through ctx.fs matches the lfs enumeration")

-- Older Ballad without ctx.fs: no adapter, so the runner keeps its lfs path.
runner.plan = function(opts)
  seen_fs = opts.fs
  return { adapter="test", command="test-host", files={ [opts.state_dir .. "/main.lua"]="return true\n" } }
end
plugin.prepare({graph=graph.Graph.new(), fail=function(message) error(message) end}, {}, {config={renderer="dom"}})
assert(seen_fs == nil, "without ctx.fs the planner falls back to the runner's lfs")
runner.plan = original_plan
