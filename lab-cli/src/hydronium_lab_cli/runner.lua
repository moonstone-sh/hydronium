-- Tool-scoped executables currently receive transitive package roots even on
-- Moonstone versions which do not yet project a tool's native Lua modules into
-- the project's top-level LUA_CPATH. Resolve LuaFileSystem from that explicit
-- package root as a compatibility bridge; normal environments take the first
-- branch and need no path surgery.
local function load_lfs()
  local ok, module = pcall(require, "lfs")
  if ok then return module end
  local root = os.getenv("MOONSTONE_PACKAGE_ROOT_LUAFILESYSTEM")
  if root and root ~= "" then
    -- Only the running interpreter's ABI: a C module built for another one
    -- (5.1 under Lua 5.4, as when Ballad 0.4.7 hosts the planner) segfaults.
    local abi = _VERSION:match("^Lua (%d+%.%d+)$") or "5.1"
    package.cpath = table.concat({
      root .. "/lib/lua/" .. abi .. "/?.so", root .. "/lib/lua/" .. abi .. "/?.dylib", root .. "/lib/lua/" .. abi .. "/?.dll",
      package.cpath,
    }, ";")
    ok, module = pcall(require, "lfs")
    if ok then return module end
  end
  error("hydronium-lab requires LuaFileSystem: " .. tostring(module), 0)
end

-- Loaded on first use, not at require time: under Ballad >= 0.5.1 the
-- planner gets ctx.fs instead (hydronium_lab_cli.ballad) and never needs lfs.
local lfs_module
local function lfs()
  lfs_module = lfs_module or load_lfs()
  return lfs_module
end

local M = {}

local function lua_quote(value) return string.format("%q", tostring(value)) end
local function shell_quote(value) return "'" .. tostring(value):gsub("'", "'\\''") .. "'" end

--- The setup transaction intentionally does not install hydronium/lab-cli.
--- This executable is already running from the project's tool profile; adding
--- it again obscures that boundary and can duplicate manifest entries on older
--- Moonstone versions. The stable commands below are safe to run repeatedly.
function M.init_commands()
  return {
    "moon add --dev --no-sync hydronium/lab hydronium/ink-lab hydronium/meteorite",
    "moon add --tool --no-sync moonstone/meteorite",
    "moon manifest script set lab --command 'moon exec --dev -- hydronium-lab dev'",
    "moon sync",
  }
end

local function command_succeeded(ok, code)
  return ok == true or ok == 0 or code == 0
end

--- Materialize the optional Lab development closure in the current project.
--- `execute` is injectable so the transaction can be tested without changing
--- a manifest. Use `dry_run` to inspect the exact command list.
function M.initialize(opts)
  opts = opts or {}
  if opts.renderer ~= nil and opts.renderer ~= "dom" and opts.renderer ~= "ink" and opts.renderer ~= "mixed" then return nil, "renderer must be dom, ink or mixed" end
  local create_config = false
  if opts.renderer and opts.renderer ~= "ink" then
    local existing = io.open("hydronium.lab.lua", "rb")
    if existing then
      existing:close()
      local chunk, err = loadfile("hydronium.lab.lua")
      if not chunk then return nil, err end
      local ok, config = pcall(chunk)
      if not ok or type(config) ~= "table" or config.renderer ~= opts.renderer then return nil, "hydronium.lab.lua exists; set its renderer explicitly" end
    else create_config = true end
  end
  local commands = M.init_commands()
  if opts.dry_run then return { commands = commands } end
  local execute = opts.execute or os.execute
  for _, command in ipairs(commands) do
    local ok, _, code = execute(command)
    if not command_succeeded(ok, code) then
      return nil, "command failed: " .. command .. " (" .. tostring(code or ok) .. ")"
    end
  end
  if create_config then
    local file, err = io.open("hydronium.lab.lua", "wb")
    if not file then return nil, err end
    file:write("return { renderer = " .. string.format("%q", opts.renderer) .. " }\n"); file:close()
  end
  return { commands = commands }
end

local function command_with_environment(command, environment)
  if not environment or next(environment) == nil then return command end
  local keys = {}
  for key in pairs(environment) do
    if type(key) ~= "string" or not key:match("^[A-Z_][A-Z0-9_]*$") then
      error("Lab host adapter returned an invalid environment key", 3)
    end
    keys[#keys + 1] = key
  end
  table.sort(keys)
  if package.config:sub(1, 1) == "\\" then
    local parts = {}
    for _, key in ipairs(keys) do
      local value = tostring(environment[key])
      if value:find('[\r\n"]') then error("Lab host adapter returned an unsafe Windows environment value", 3) end
      parts[#parts + 1] = 'set "' .. key .. "=" .. value .. '"'
    end
    parts[#parts + 1] = command
    return table.concat(parts, " && ")
  end
  local parts = { "env" }
  for _, key in ipairs(keys) do parts[#parts + 1] = key .. "=" .. shell_quote(environment[key]) end
  parts[#parts + 1] = command
  return table.concat(parts, " ")
end

local function manifest_project_name()
  local file = io.open("moonstone.toml", "rb")
  if not file then return "hydronium-lab" end
  local source = file:read("*a") or ""
  file:close()
  return source:match('[\r\n]name%s*=%s*"([^"]+)"') or "hydronium-lab"
end

local function normalize_root(path)
  if type(path) ~= "string" or path == "" then return nil, "story roots must be non-empty paths" end
  path = path:gsub("\\", "/"):gsub("^%./", ""):gsub("/+", "/"):gsub("/$", "")
  if path == "" or path:sub(1, 1) == "/" or path:match("^%a:/") then return nil, "story roots must be project-relative: " .. path end
  for segment in path:gmatch("[^/]+") do
    if segment == "." or segment == ".." then return nil, "story roots cannot escape the project: " .. path end
  end
  return path
end

local function under(path, root)
  return path:sub(1, #root + 1) == root .. "/"
end

local function normalize_roots(roots)
  if type(roots) ~= "table" or #roots == 0 then return nil, "story roots must be a non-empty list" end
  local normalized = {}
  for index, root in ipairs(roots) do
    local value, err = normalize_root(root)
    if not value then return nil, err end
    normalized[index] = value
  end
  for left = 1, #normalized do
    for right = left + 1, #normalized do
      local a, b = normalized[left], normalized[right]
      if a == b or under(a, b) or under(b, a) then
        return nil, "story roots must not duplicate or overlap: '" .. a .. "' and '" .. b .. "'"
      end
    end
  end
  return normalized
end

local function project_workbench(config)
  local file = io.open(".lab/Workbench.luax", "rb")
  if file then
    file:close()
    config.document = config.document or "Workbench"
    config.module_roots = config.module_roots or { "src" }
    local found = false
    for _, root in ipairs(config.module_roots) do if root == ".lab" then found = true end end
    if not found then config.module_roots[#config.module_roots + 1] = ".lab" end
  end
  return config
end
function M.read_config(path)
  path = path or "hydronium.lab.lua"
  local file = io.open(path, "rb")
  if not file then
    local name = manifest_project_name()
    return project_workbench({ roots = { "src" }, title = "Hydronium Lab", project_name = name, project_id = name,
      host = "meteorite", base_path = "/__hydronium/lab" })
  end
  file:close()
  local chunk, err = loadfile(path)
  if not chunk then return nil, err end
  local ok, config = pcall(chunk)
  if not ok then return nil, config end
  if type(config) ~= "table" then return nil, path .. " must return a table" end
  local roots, root_err = normalize_roots(config.roots or { "src" })
  if not roots then return nil, root_err end
  config.roots = roots
  config.project_name = config.project_name or manifest_project_name()
  config.project_id = config.project_id or config.project_name
  config.host = config.host or "meteorite"
  config.base_path = config.base_path or "/__hydronium/lab"
  return project_workbench(config)
end

local function default_fs()
  return {
    mode = function(path) return lfs().symlinkattributes(path, "mode") end,
    entries = function(path)
      local values = {}
      local ok, iter, object = pcall(lfs().dir, path)
      if not ok then return nil, iter end
      for name in iter, object do
        if name ~= "." and name ~= ".." then values[#values + 1] = name end
      end
      table.sort(values)
      return values
    end,
  }
end

-- Portable, containment-preserving enumeration. Directory symlinks are not
-- followed, avoiding cycles and roots that silently escape the project.
function M.scan(config, fs)
  fs = fs or default_fs()
  local paths = {}
  local function visit(path, is_root)
    local mode = fs.mode(path)
    if mode == "directory" then
      local names, err = fs.entries(path)
      if not names then return nil, err end
      for _, name in ipairs(names) do
        if type(name) ~= "string" or name == "" or name == "." or name == ".."
          or name:find("/", 1, true) or name:find("\\", 1, true) or name:find("[%z\r\n]") then
          return nil, "filesystem returned an invalid entry under " .. path
        end
        local ok, visit_err = visit(path .. "/" .. name, false)
        if not ok then return nil, visit_err end
      end
    elseif mode == "file" and (path:match("%.stories%.lua$") or path:match("%.stories%.luax$")
        or path:match("%.stories%.md$") or path:match("%.stories%.mdx$")) then
      paths[#paths + 1] = path
    elseif is_root and mode == "link" then
      return nil, "story root must not be a symbolic link: " .. path
    elseif is_root and mode == nil then
      return nil, "story root does not exist: " .. path
    end
    return true
  end
  local roots, roots_err = normalize_roots(config.roots or { "src" })
  if not roots then return nil, roots_err end
  for _, root in ipairs(roots) do
    local ok, visit_err = visit(root, true)
    if not ok then return nil, visit_err end
  end
  table.sort(paths)
  return paths
end

local function config_source(config, paths)
  local roots, story_paths, module_roots = {}, {}, {}
  for index, root in ipairs(config.roots or { "src" }) do roots[index] = lua_quote(root) end
  for index, path in ipairs(paths) do story_paths[index] = lua_quote(path) end
  if config.module_roots ~= nil then
    for index, root in ipairs(config.module_roots) do module_roots[index] = lua_quote(root) end
  end
  return "return {\n"
    .. "  title = " .. lua_quote(config.title or "Hydronium Lab") .. ",\n"
    .. "  project_name = " .. lua_quote(config.project_name or "hydronium-lab") .. ",\n"
    .. "  project_id = " .. lua_quote(config.project_id or config.project_name or "hydronium-lab") .. ",\n"
    .. (config.document and "  document = " .. lua_quote(config.document) .. ",\n" or "")
    .. "  styles = { " .. table.concat((function() local out = {}; for i, path in ipairs(config.styles or {}) do out[i] = lua_quote(path) end; return out end)(), ", ") .. " },\n"
    .. "  renderer = " .. lua_quote(config.renderer or "ink") .. ",\n"
    .. "  base_path = " .. lua_quote(config.base_path or "/__hydronium/lab") .. ",\n"
    .. "  roots = { " .. table.concat(roots, ", ") .. " },\n"
    .. (config.module_roots ~= nil and "  module_roots = { " .. table.concat(module_roots, ", ") .. " },\n" or "")
    .. "  paths = { " .. table.concat(story_paths, ", ") .. " },\n"
    .. "}\n"
end

local function package_root_env(package_name)
  return "MOONSTONE_PACKAGE_ROOT_" .. package_name:upper():gsub("[^A-Z0-9]", "_")
end

local function expose_package_root(package_name)
  if not package_name then return true end
  local env_name = package_root_env(package_name)
  local root = os.getenv(env_name)
  if not root or root == "" then
    return nil, "Lab host package '" .. package_name .. "' is not in the active Moonstone profile (missing " .. env_name .. ")"
  end
  local candidates = {
    root .. "/src/?.lua", root .. "/src/?/init.lua",
    root .. "/lua/?.lua", root .. "/lua/?/init.lua",
    root .. "/share/lua/5.1/?.lua", root .. "/share/lua/5.1/?/init.lua",
    root .. "/?.lua", root .. "/?/init.lua",
  }
  package.path = table.concat(candidates, ";") .. ";" .. package.path
  return true
end

local function host_descriptor(config, override)
  local selected = override or config.host
  if selected == "meteorite" then
    return { id = "meteorite", package = "hydronium/meteorite", module = "hydronium_meteorite.lab_host" }
  end
  if type(selected) == "table" then
    if type(selected.module) ~= "string" or selected.module == "" then
      return nil, "Lab host table requires a module"
    end
    return { id = selected.id or selected.module, package = selected.package, module = selected.module }
  end
  if type(selected) ~= "string" or selected == "" then
    return nil, "Lab host must be 'meteorite' or an explicit Lua adapter module"
  end
  return { id = selected, module = selected }
end

local function resolve_config(value)
  if type(value) ~= "table" then return M.read_config(value) end
  local config = {}
  for key, item in pairs(value) do config[key] = item end
  return config
end

function M.plan(opts)
  opts = opts or {}
  local config, config_err = resolve_config(opts.config)
  if not config then return nil, config_err end
  config.renderer = opts.renderer or config.renderer or "ink"
  if config.renderer ~= "ink" and config.renderer ~= "dom" and config.renderer ~= "mixed" then return nil, "renderer must be dom, ink or mixed" end
  local paths, scan_err = M.scan(config, opts.fs)
  if not paths then return nil, scan_err end
  if #paths == 0 then return nil, "no *.stories.lua, *.stories.luax, *.stories.md, or *.stories.mdx files found under " .. table.concat(config.roots, ", ") end

  local descriptor, host_err = host_descriptor(config, opts.adapter)
  if not descriptor then return nil, host_err end
  local exposed, expose_err = expose_package_root(descriptor.package)
  if not exposed then return nil, expose_err end
  -- Dynamic entry point by design: the Lab host adapter is named by the
  -- project's Lab config (docs/QUAVER_READINESS.md). Development tool only.
  local ok, adapter = pcall(require, descriptor.module)
  if not ok then return nil, "cannot load Lab host adapter '" .. descriptor.module .. "': " .. tostring(adapter) end
  if type(adapter) ~= "table" or type(adapter.plan) ~= "function" then
    return nil, "Lab host adapter '" .. descriptor.module .. "' must expose plan(input)"
  end

  local state_dir = opts.state_dir or ".hydronium/lab"
  local config_path = state_dir .. "/config.lua"
  local planned, host_plan = pcall(adapter.plan, { config = config, config_path = config_path, paths = paths, state_dir = state_dir,
    host = opts.host or "127.0.0.1", port = tonumber(opts.port) or 6100 })
  if not planned then return nil, "Lab host adapter '" .. descriptor.module .. "' failed: " .. tostring(host_plan) end
  if type(host_plan) ~= "table" or type(host_plan.files) ~= "table" or type(host_plan.command) ~= "string" then
    return nil, "Lab host adapter '" .. descriptor.module .. "' returned an invalid plan"
  end
  host_plan.files[config_path] = config_source(config, paths)
  host_plan.paths, host_plan.adapter = paths, descriptor.id
  return host_plan
end

local function mkdir_p(path)
  local current = ""
  for segment in path:gmatch("[^/]+") do
    current = current == "" and segment or current .. "/" .. segment
    local mode = lfs().attributes(current, "mode")
    if mode == nil then
      local ok, err = lfs().mkdir(current)
      if not ok then return nil, err end
    elseif mode ~= "directory" then
      return nil, current .. " is not a directory"
    end
  end
  return true
end

function M.prepare(opts)
  local plan, err = M.plan(opts)
  if not plan then return nil, err end
  if opts and opts.dry_run then return plan end
  local ok, mkdir_err = mkdir_p(opts and opts.state_dir or ".hydronium/lab")
  if not ok then return nil, mkdir_err end
  for path, content in pairs(plan.files) do
    local file, open_err = io.open(path, "wb")
    if not file then return nil, open_err end
    file:write(content)
    file:close()
  end
  return plan
end

function M.run(opts)
  opts = opts or {}
  local plan, err = M.prepare(opts)
  if not plan then return nil, err end
  if opts.dry_run then return plan end
  io.stderr:write(string.format("Hydronium Lab: %s (%d story files; %s)\n", plan.url or "host-managed URL", #plan.paths, plan.adapter))
  local ok, why, code = os.execute(command_with_environment(plan.command, plan.environment))
  if type(ok) == "number" then return ok == 0 and true or nil, "Lab host exited with status " .. tostring(ok) end
  if ok == true and (code == nil or code == 0) then return true end
  return nil, "Lab host exited with status " .. tostring(code or why)
end

local DEFAULT_WORKBENCH = [=[local H = require("hydronium")
local Default = require("hydronium_ink_lab.components").Document
local ui = require("hydronium_lab.controls")
local ControlsOutlet, DefaultControls, Timeline = ui.ControlsOutlet, ui.DefaultControls, ui.Timeline

-- DefaultControls opts into generated fields. Replace it with a
-- ControlsOutlet containing your own components or ordinary bound inputs.
-- <input data-lab-control="label" /> updates that story argument live.
return function(props)
  return <Default {...props} controls={<DefaultControls />} timeline={<Timeline />} />
end
]=]
local function package_source(package_name, module_name)
  local root = os.getenv(package_root_env(package_name))
  local module = module_name:gsub("%.", "/") .. (module_name == "hydronium_lab.dom_document" and ".lua" or ".luax")
  local candidates = root and { root .. "/src/" .. module, root .. "/lua/" .. module, root .. "/" .. module,
    root .. "/share/lua/5.1/" .. module } or {}
  for _, path in ipairs(candidates) do
    local file = io.open(path, "rb")
    if file then local source = file:read("*a"); file:close(); return source end
  end
  return nil, "Cannot locate " .. package_name .. " source; run hydronium-lab init first"
end
function M.customize(opts)
  opts = opts or {}
  local config, config_err = resolve_config(opts.config)
  if not config then return nil, config_err end
  local dom = config.renderer == "dom" or config.renderer == "mixed"
  local entry = dom and DEFAULT_WORKBENCH:gsub("hydronium_ink_lab.components", "hydronium_lab.dom_document") or DEFAULT_WORKBENCH
  local files = { [".lab/Workbench.luax"] = entry }
  if opts.copy_shell then
    local read = opts.read_source or package_source
    local document, err = read(dom and "hydronium/lab" or "hydronium/ink-lab", dom and "hydronium_lab.dom_document" or "hydronium_ink_lab.dom")
    if not document then return nil, err end
    local chrome, chrome_err = read("hydronium/lab", "hydronium_lab.workbench")
    if not chrome then return nil, chrome_err end
    files[".lab/Workbench.luax"] = document:gsub('require%("hydronium_lab.workbench"%)', 'require("LabChrome")')
      :gsub("return { Document = Document, Shell = Shell, InkControls = InkControls, InkPreferences = InkPreferences }", "return Document")
    if dom then files[".lab/Workbench.luax"] = document:gsub('require%("hydronium_lab.workbench"%)', 'require("LabChrome")'):gsub("return M%s*$", "return M.Document") end
    files[".lab/LabChrome.luax"] = chrome
  end
  if opts.dry_run then return { files = files } end
  for path in pairs(files) do
    local file = io.open(path, "rb")
    if file then file:close(); return nil, "Refusing to overwrite " .. path end
  end
  local ok, err = mkdir_p(".lab")
  if not ok then return nil, err end
  for path, source in pairs(files) do
    local file, open_err = io.open(path, "wb")
    if not file then return nil, open_err end
    file:write(source); file:close()
  end
  return { files = files }
end

M.command_with_environment = command_with_environment
return M
