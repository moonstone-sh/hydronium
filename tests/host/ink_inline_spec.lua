--[[
  Inline mode (SessionOptions.inline): rows end with erase-to-end-of-line
  instead of padding to the session width, so the live region and the final
  receipt left in the scrollback carry no trailing blanks, while a repaint
  with shorter rows still clears what the longer paint left behind.
--]]

local runner = require("tests.runner")
local describe, it, assert = runner.describe, runner.it, runner.assert

local H = require("hydronium")
local ink = require("hydronium_ink")
local session = require("hydronium_ink.session")

--- A minimal terminal model, enough for what inline mode emits: printable
--- ASCII, CR, LF, cursor up (CSI n A), erase below (CSI J), erase to end of
--- line (CSI K). Every other CSI (SGR, private modes) and OSC is ignored.
local function newScreen(columns)
  local screen = { lines = {}, row = 1, col = 1, columns = columns }
  local function line(r)
    screen.lines[r] = screen.lines[r] or {}
    return screen.lines[r]
  end
  function screen:feed(bytes)
    local i = 1
    while i <= #bytes do
      local c = bytes:sub(i, i)
      if c == "\27" then
        local nextChar = bytes:sub(i + 1, i + 1)
        if nextChar == "[" then
          local params, final, stop = bytes:match("^%[([%d;?]*)([%a])()", i + 1)
          if final == "A" then
            self.row = math.max(1, self.row - (tonumber(params) or 1))
          elseif final == "J" then
            for x = self.col, self.columns do line(self.row)[x] = nil end
            for r = self.row + 1, #self.lines do self.lines[r] = {} end
          elseif final == "K" then
            for x = self.col, self.columns do line(self.row)[x] = nil end
          end
          i = stop
        elseif nextChar == "]" then
          local stop = bytes:find("\27\\", i + 2, true)
          i = stop and stop + 2 or #bytes + 1
        else
          i = i + 2
        end
      elseif c == "\r" then
        self.col = 1
        i = i + 1
      elseif c == "\n" then
        self.row = self.row + 1
        i = i + 1
      else
        line(self.row)[self.col] = c
        self.col = self.col + 1
        i = i + 1
      end
    end
  end
  --- Row `r` as text, unwritten cells read as spaces, trailing ones kept.
  function screen:text(r)
    local cells, out = self.lines[r] or {}, {}
    local last = 0
    for x in pairs(cells) do if x > last then last = x end end
    for x = 1, last do out[x] = cells[x] or " " end
    return table.concat(out)
  end
  return screen
end

local function stripEscapes(bytes)
  return (bytes:gsub("\27%[[%d;?]*%a", ""):gsub("\27%]8;;[^\27]*\27\\", ""))
end

describe("hydronium_ink inline mode -- no padding to the session width", function()
  it("ends every painted row with reset + erase-to-end-of-line, without trailing spaces", function()
    local writes = {}
    local element = H.h(ink.Box, { flexDirection = "column" },
      H.h(ink.Text, { color = "green" }, "ok"),
      H.h(ink.Text, {}, "a longer line"))
    local s = session.create(element, {
      columns = 40, rows = 10, inline = true, color = "ansi16",
      writeFn = function(bytes) writes[#writes + 1] = bytes end,
    })
    s:step()
    local painted = table.concat(writes)
    assert.truthy(painted:find("ok\27[0m\27[K\r\n", 1, true), painted)
    assert.truthy(painted:find("a longer line\27[0m\27[K\r\n", 1, true), painted)
    assert.falsy(stripEscapes(painted):find(" \r\n", 1, true), "no row ends in a blank")

    writes = {}
    s:close()
    local receipt = table.concat(writes)
    assert.truthy(receipt:find("a longer line\27[0m\27[K\r\n", 1, true), receipt)
    assert.falsy(stripEscapes(receipt):find(" \r\n", 1, true), "the receipt carries no trailing blanks")
  end)

  it("still writes trailing cells that show something (a background)", function()
    local writes = {}
    local element = H.h(ink.Box, { width = 6, backgroundColor = "blue" }, H.h(ink.Text, {}, "hi"))
    local s = session.create(element, {
      columns = 20, rows = 5, inline = true, color = "ansi16",
      writeFn = function(bytes) writes[#writes + 1] = bytes end,
    })
    s:step()
    local text = stripEscapes(table.concat(writes))
    assert.truthy(text:find("hi    \r\n", 1, true), "the box's 6 colored cells are all written: " .. text)
    s:close()
  end)

  it("a repaint with shorter rows leaves no stale characters on screen", function()
    local screen = newScreen(30)
    local label, setLabel = H.createSignal("a fairly long first line")
    local function App()
      return function()
        return H.h(ink.Box, { flexDirection = "column" },
          H.h(ink.Text, {}, label()),
          H.h(ink.Text, {}, "second"))
      end
    end
    local s = session.create(H.h(App), {
      columns = 30, rows = 10, inline = true, color = "ansi16",
      writeFn = function(bytes) screen:feed(bytes) end,
    })
    s:step()
    assert.equal(screen:text(1), "a fairly long first line")
    assert.equal(screen:text(2), "second")
    setLabel("short")
    s:step()
    assert.equal(screen:text(1), "short")
    assert.equal(screen:text(2), "second")
    s:close()
    assert.equal(screen:text(1), "short")
    assert.equal(screen:text(2), "second")
  end)
end)
