-- Dynamic Racing Line – loader
-- Loads core.lua in protected mode so that any error is shown in the app window
-- instead of leaving an empty window.

local function appDir()
  local d
  pcall(function() d = __dirname end)
  if d and d ~= '' then return d end
  local root
  pcall(function() root = ac.getFolder(ac.FolderID.Root) end)
  return (root or '.') .. '/apps/lua/DynamicRacingLine'
end

local loadError
local ok, err = pcall(function()
  local src = io.load(appDir() .. '/core.lua')
  if not src then error('core.lua not found in ' .. appDir()) end
  local chunk, perr = load(src, '@core.lua')
  if not chunk then error(perr) end
  chunk()
end)
if not ok then loadError = tostring(err) end

local coreWindow = script.windowMain
local coreUpdate = script.update
local coreDraw = script.Draw3D
local lastError

function script.update(dt)
  if coreUpdate then
    local o, e = pcall(coreUpdate, dt)
    if not o then lastError = 'update: ' .. tostring(e) end
  end
end

function script.Draw3D(dt)
  if coreDraw then
    local o, e = pcall(coreDraw, dt)
    if not o then lastError = 'draw: ' .. tostring(e) end
  end
end

function script.windowMain(dt)
  if loadError then
    ui.text('Dynamic Racing Line could not start:')
    ui.textWrapped(loadError)
    return
  end
  if coreWindow then
    local o, e = pcall(coreWindow, dt)
    if not o then lastError = 'window: ' .. tostring(e) end
  else
    ui.text('core.lua has no window function')
  end
  if lastError then
    ui.text(' ')
    ui.text('Error (please send a screenshot):')
    pcall(function() ui.textWrapped(lastError) end)
  end
end
