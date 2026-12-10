-- Bridge Ballad's isolated tool scope to the installed Lab CLI planner.
local function prepare(ctx, inputs, opts)
  local root = os.getenv("MOONSTONE_PACKAGE_ROOT_HYDRONIUM_LAB_CLI")
  if root and root ~= "" then
    local payload = root .. "/libexec/hydronium-lab-cli"
    package.path = table.concat({payload .. "/src/?.lua", payload .. "/src/?/init.lua", payload .. "/lua/?.lua", payload .. "/lua/?/init.lua", root .. "/src/?.lua", root .. "/src/?/init.lua", root .. "/?.lua", root .. "/?/init.lua", package.path}, ";")
    -- lab-cli's native modules (lfs) are built for its own interpreter, ABI
    -- 5.1 (lab-cli/moonstone.toml). Ballad may run on another one (0.4.7 runs
    -- on Lua 5.4), and loading a 5.1 C module there segfaults. Its Lua sources
    -- work on any interpreter; the native lib/ only where the ABI matches.
    -- Elsewhere the planner uses ctx.fs (Ballad >= 0.5.1) and needs no lfs.
    if _VERSION == "Lua 5.1" then
      package.cpath = table.concat({payload .. "/lib/?.so", payload .. "/lib/?.dylib", payload .. "/lib/?.dll", package.cpath}, ";")
    end
  end
  local ok, planner = pcall(require, "hydronium_lab_cli.ballad")
  if not ok then ctx.fail("Lab pipeline preparation requires hydronium/lab-cli in the tool profile: " .. tostring(planner)) end
  return planner.prepare(ctx, inputs, opts)
end
return {
  name="hydronium_ballad.plugins.lab", version="0.1.0",
  methods={prepare={inputs={},outputs={"asset_set"},cacheable=false,parallel_safe=false}},
  prepare=prepare,
}
