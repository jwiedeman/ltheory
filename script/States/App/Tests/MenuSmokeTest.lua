--[[
Menu smoke test: boots the real game (LTheoryRedux) and opens every screen a player can reach, for a
few frames each. It catches a screen that throws while it is built or drawn, like a setting that no
longer exists, and one that doesn't open or close (each screen says which view must show).

In order:
- the main menu: its views, each Settings tab, the HUD tab's pages and dialogs (a rule, a condition, a
  mode, export, import), the HUD editor with an element picked, dragged and sized, its Add and Replace
  lists, a mod's element (res/mods) with its options and the disclaimer, and the unsaved changes question;
- a new game: the HUD, its mode wheel, the cursor freed in flight with a thing's menu, the pause menu
  (also from the map) and what it leads to, photo mode, the cinematic camera, each tab of the game menu
  (with a drop and a vent from the hold);
- docked: the ship flies into a station's port and every docked screen is shown, then it leaves;
- game over (the player's ship at no health), then New Game as the menu starts it: the loading screen
  and the history's timelapse, then the galaxy map's modes, views and menu, a jump to the next system,
  and a save, both lists of saves and loading it;
- every scenario in New Game's Scenario list (Config/Scenarios), started from the main menu and
  regenerated once (B), so a scenario that throws while it is built, run, drawn or rebuilt fails too.

Run it from the repository root after a build:

    ./bin/ltr.exe MenuSmokeTest      (macOS/Linux: ./bin/ltr MenuSmokeTest)

Exit code 0 and "MenuSmokeTest: passed" = every screen built and drew without
a script error. A screen that throws stops the game with its error and
traceback and exit code 1 (`Core.Call`); the last "MenuSmokeTest: checking"
line names the screen.

The test uses a settings folder of its own (`MenuSmokeTest`, next to the
game's), emptied at start: it runs on the default settings and HUD, and never
reads or writes the player's user.ini or hud.toml (leaving the Settings screen
saves them).

It needs a GPU and a window, so CI does not run it.

With LTHEORY_MENU_SHOTS (a folder that exists) it also saves a screenshot of each screen there. Every
screen is then shown for about a second and a half first, so what slides or fades in is in place, and
what would differ from run to run is fixed (the random seeds, the date). To compare the shots of two
builds, take them with `tools/render_validation/capture.py --menus` (see its README), which also fixes
the time step, the window's size and the menu's star system.

Not covered, because nothing leads to them: the Ship_Creation and System_Map views of the Gameplay page
and the Loading_Screen and Example pages, which still use Legacy objects and are not wired into the new
game. Not covered, because only a click opens them: dropdown lists, tooltips, the docked screens' News
feed and the pickers of the project builder.
]]

local SHOTS = os.getenv('LTHEORY_MENU_SHOTS')
local GAME_SEED = 1

if SHOTS then
    -- What differs from run to run, fixed before the game's modules read it: the seeds they draw from
    -- the clock (New Game's seed among them), and the date on the idle screen and the saves.
    RNG.FromTime = function() return RNG.Create(GAME_SEED) end
    local date, now = os.date, os.time({ year = 2025, month = 1, day = 2, hour = 12 })
    ---@diagnostic disable-next-line: duplicate-set-field
    os.date = function(format) return date(format, now) end
end

local Game = require('States.App.LTheoryRedux')
local UIRouter = require('UI.HmGui.UICore.UIRouter')
local UIPageMainMenu = require('UI.HmGui.Pages.MainMenu')
local UIPageGameplay = require('UI.HmGui.Pages.Gameplay')
local InGameView = require('UI.HmGui.Views.Gameplay.InGame')
local PhotoView = require('UI.HmGui.Views.Gameplay.Photo')
local NewgameView = require('UI.HmGui.Views.MainMenu.Newgame')
local SettingsView = require('UI.HmGui.Views.MainMenu.Settings')
local HudModeDialog = require('UI.HmGui.Views.MainMenu.HudModeDialog')
local HudRuleDialog = require('UI.HmGui.Views.MainMenu.HudRuleDialog')
local HudExportDialog = require('UI.HmGui.Views.MainMenu.HudExportDialog')
local HudImportDialog = require('UI.HmGui.Views.MainMenu.HudImportDialog')
local HudLayoutEditor = require('UI.HmGui.Views.MainMenu.HudLayoutEditor')
local HudMods = require('UI.HmGui.Components.Hud.HudMods')
local SettingsHudElements = require('UI.HmGui.Views.MainMenu.SettingsHudElements')
local HudProfile = require('UI.HmGui.Components.Hud.HudProfile')
local Scenarios = require('Config.Scenarios')
local CoreComponents = require('Modules.Core.Components')
local Economy = require('Modules.Economy.Components')
local InventoryManager = require('Modules.Economy.Managers.InventoryManager')
local GameMenu = require('Modules.Map.GameMenu')
local Items = require('Shared.Registries.Items')
local PlayerCargo = require('Modules.Player.Managers.PlayerCargo')
local CanisterSystem = require('Modules.Salvage.Systems.CanisterSystem')
local PhysicsComponents = require('Modules.Physics.Components')
local SpawnerSystem = require('Modules.Spawning.Systems.SpawnerSystem')
local DockedScreen = require('UI.HmGui.Views.Gameplay.Docked.DockedScreen')
local DockedProjects = require('UI.HmGui.Views.Gameplay.Docked.Projects')
local PlayerManager = require('Modules.Player.Managers.PlayerManager')
local PlayerFleet = require('Modules.Player.Managers.PlayerFleet')
local PlayerOperations = require('Modules.Player.Managers.PlayerOperations')
local PlayerDockingSystem = require('Modules.Player.Systems.PlayerDockingSystem')
local FlightPointer = require('Modules.Player.Managers.FlightPointer')
local PhotoModeSystem = require('Modules.Cameras.Systems.PhotoModeSystem')
local CinematicDirector = require('Modules.Cameras.Systems.CinematicDirector')
local GameSave = require('States.GameSave')

local FRAMES_PER_SCREEN = 5
-- For the shots: frames a screen is shown before its shot, and how long a frame takes at least. What
-- moves by the time step, by frames or by the clock has then moved the same in every run.
local SHOT_FRAMES, SHOT_FRAME_S = 90, 1 / 60
-- Seconds a screen may take to be ready (a docking, a jump, a load).
local READY_S = 600
local SAVE_SLOT = 'menu-smoke-test'

-- A settings folder of its own, emptied: default settings and HUD, and the
-- player's user.ini and hud.toml stay untouched.
Config.paths.files = Directory.GetPrefPath(Config.org, 'MenuSmokeTest')
os.remove(Config.paths.files .. Config.userInitFilename .. Config.userInitFiletype)
os.remove(Config.paths.files .. Config.userInitFilename .. '_backup' .. Config.userInitFiletype)
os.remove(HudProfile.path())
os.remove(GameSave.path(SAVE_SLOT))

---@class SmokeScreen
---@field name string
---@field open fun() Opens it, as the player's click or key does
---@field frames integer|nil Frames it is shown (default `FRAMES_PER_SCREEN`)
---@field ready (fun(): boolean)|nil Checked each frame until it holds; only then do the frames count
---@field shows string[]|nil The page and the view that must be up at the end
---@field check (fun())|nil Asserts of its own at the end
---@field shot boolean|nil False for a step that shows nothing new, so it gets no screenshot

--- The screens in the order they are opened.
---@type SmokeScreen[]
local screens = {}

---@param options table|nil `SmokeScreen`'s other fields
local function screen(name, open, options)
    local s = { name = name, open = open }
    for key, value in pairs(options or {}) do s[key] = value end
    screens[#screens + 1] = s
end

local STEP = { shot = false }

---A view of the main menu or of the Gameplay page, which must be up at the end.
local function mainMenu(view) return { shows = { 'Main_Menu', view } } end
local function gameplay(view) return { shows = { 'Gameplay', view } } end

for _, view in ipairs({ 'Title', 'Main', 'Newgame' }) do
    screen('Main menu > ' .. view, function() UIPageMainMenu:setView(view) end, mainMenu(view))
end
screen('Main menu > Newgame > Galaxy', function()
    NewgameView.setScenarioIndex(Scenarios.indexOf(Scenarios.newGame))
    UIPageMainMenu:setView('NewgameGalaxy')
end, mainMenu('NewgameGalaxy'))
screen('Main menu > Loadgame', function() UIPageMainMenu:setView('Loadgame') end, mainMenu('Loadgame'))

for tab = 1, SettingsView:getCategoryCount() do
    screen('Main menu > Settings > ' .. SettingsView:getCategoryName(tab), function()
        SettingsView:setCategory(tab)
        if UIPageMainMenu:getCurrentView() ~= SettingsView then
            UIPageMainMenu:setView('Settings')
        end
    end, mainMenu('Settings'))
end

-- The HUD tab's second page, and its dialogs for a rule and a condition.
screen('Main menu > Settings > HUD > Switching', function()
    SettingsView:setCategory(2)
    SettingsView:setHudPage(2)
end)
screen('Main menu > Settings > HUD > Rule', function() HudRuleDialog.editRule(1) end)
screen('Main menu > Settings > HUD > New condition', function() HudRuleDialog.editCondition(nil) end)
screen('Main menu > Settings > HUD > Condition', function() HudRuleDialog.editCondition(1) end)
screen('Main menu > Settings > HUD (dialog closed)', function()
    HudRuleDialog.close()
    SettingsView:setHudPage(1)
end, STEP)
-- The first page's dialogs for a new mode and a mode.
screen('Main menu > Settings > HUD > New mode', function() HudModeDialog.newMode(nil) end)
screen('Main menu > Settings > HUD > Mode', function() HudModeDialog.editMode(HudProfile.modeIds()[1]) end)
screen('Main menu > Settings > HUD (mode dialog closed)', function() HudModeDialog.close() end, STEP)
-- Sharing the HUD: the export dialog, and the import dialog with that export pasted.
local exported
screen('Main menu > Settings > HUD > Export', function()
    HudExportDialog.open()
    exported = HudExportDialog.text()
end, { check = function() assert(HudExportDialog.isOpen(), "the export dialog is open") end })
screen('Main menu > Settings > HUD > Import', function()
    HudExportDialog.close()
    HudImportDialog.open()
end, { check = function() assert(HudImportDialog.isOpen(), "the import dialog is open") end })
screen('Main menu > Settings > HUD > Import > Pasted', function() HudImportDialog.useText(exported) end,
    { check = function() assert(HudImportDialog.picked(), "the exported HUD reads as an import") end })
screen('Main menu > Settings > HUD (import dialog closed)', function() HudImportDialog.close() end, STEP)
-- The HUD editor on the first mode: an element picked, then dragged with the
-- panels faded, then sized from a corner, the panels hidden, and Cancel.
screen('Main menu > Settings > HUD > Edit HUD', function()
    HudLayoutEditor.open(HudProfile.modeIds()[1])
    HudLayoutEditor.select('target-panel')
end)
screen('Main menu > Settings > HUD > Edit HUD > Move', function()
    local l, t, r, b = HudLayoutEditor.layout():box('target-panel')
    HudLayoutEditor.press((l + r) / 2, (t + b) / 2)
    HudLayoutEditor.moveTo((l + r) / 2 - 300, (t + b) / 2 + 10)
end)
screen('Main menu > Settings > HUD > Edit HUD > Size', function()
    HudLayoutEditor.release()
    local corner = HudLayoutEditor.layout():corners('target-panel').tl
    HudLayoutEditor.press(corner[1], corner[2])
    HudLayoutEditor.moveTo(corner[1] - 40, corner[2] - 40)
end)
screen('Main menu > Settings > HUD > Edit HUD (panels hidden)', function()
    HudLayoutEditor.release()
    HudLayoutEditor.togglePanels()
end)
screen('Main menu > Settings > HUD (editor cancelled)', function() HudLayoutEditor.cancel() end, STEP)
-- The Elements page with the example mod and the disclaimer; then Edit HUD's
-- Add list, the mod's element added with its options, and the Replace list.
-- The element stays in the mode (Done), so the new game draws it.
screen('Main menu > Settings > HUD > Elements', function()
    HudMods.load { root = 'res/mods/', switches = Config.paths.files .. 'mods.toml' }
    SettingsView:setHudPage(3)
end)
screen('Main menu > Settings > HUD > Elements > Turn on', function()
    SettingsHudElements.ask('example.bar-speedometer')
end)
screen('Main menu > Settings > HUD > Elements (mod on)', function() SettingsHudElements.answer(true) end)
screen('Main menu > Settings > HUD > Edit HUD > Add', function()
    HudLayoutEditor.open(HudProfile.modeIds()[1])
    HudLayoutEditor.openPicker('add')
end)
screen('Main menu > Settings > HUD > Edit HUD > Options', function()
    HudLayoutEditor.add('example.bar-speedometer')
end)
screen('Main menu > Settings > HUD > Edit HUD > Replace', function()
    HudLayoutEditor.select('speed-tape')
    HudLayoutEditor.openPicker('replace')
end)
screen('Main menu > Settings > HUD (editor done)', function()
    HudLayoutEditor.close()
    SettingsView:setHudPage(1)
end)
-- Back with a setting changed (the HUD's mode, above) asks first; asked again, the question closes.
screen('Main menu > Settings > Unsaved changes', function() SettingsView:back() end, mainMenu('Settings'))
screen('Main menu > Settings (question closed)', function() SettingsView:back() end,
    { shot = false, shows = { 'Main_Menu', 'Settings' } })

-- Leaving Settings for Credits also saves the settings (into the test's folder).
for _, view in ipairs({ 'Credits', 'Background' }) do
    screen('Main menu > ' .. view, function() UIPageMainMenu:setView(view) end, mainMenu(view))
end

screen('Game > HUD', function()
    Game.autosaveOff = true
    Game:startGame(GAME_SEED, nil, { newGame = true })
end, gameplay('In_Game'))
screen('Game > HUD > Paused', function() Game:togglePause() end, gameplay('In_Game'))
-- The quick switcher's wheel, as while its key is held.
local switcher = InGameView.contents[#InGameView.contents]
local switcherInput = switcher.input
screen('Game > HUD > Mode wheel', function()
    Game:togglePause()
    switcher.input = function(self) self:update(1 / 60, true, 0, 0) end
end, { check = function()
    assert(switcher.open, "the mode wheel is open")
    switcher.input = switcherInput
    switcher:cancel()
end })
-- The cursor freed in flight (right click), with a station's menu.
screen('Game > HUD > Pointer menu', function()
    assert(Game.player:freeCursor(), "the cursor is freed in flight")
    local station = SpawnerSystem:getStations()[1].entity
    FlightPointer:openMenu({ entity = station, name = "Station" }, Window:width() * 0.6, Window:height() * 0.4,
        Game:pointerActions())
end, { check = function()
    assert(FlightPointer.menu, "the pointer's menu is open")
    FlightPointer:close(Game.player)
end })
screen('Game > Photo mode', function() PhotoModeSystem:toggle(Game.playerShip) end, gameplay('Photo'))
screen('Game > Photo mode > All sections', function() PhotoView:setSectionsOpen(true) end, gameplay('Photo'))
screen('Game > Photo mode > Back', function()
    PhotoView:setSectionsOpen(false)
    PhotoModeSystem:exit()
    Game:resumeFlightCamera()
end, { shot = false, shows = { 'Gameplay', 'In_Game' } })
screen('Game > Cinematic camera', function() CinematicDirector:start() end)
screen('Game > Cinematic camera > Back', function()
    CinematicDirector:stop()
    Game:resumeFlightCamera()
end, STEP)
screen('Game > Pause menu', function() Game:openPauseMenu() end, gameplay('Paused'))
screen('Game > Controls', function() Game:openControls() end, gameplay('Controls'))
screen('Game > Load game (no saves)', function()
    Game:closeControls()
    Game:openSaves()
end, gameplay('Saves'))
screen('Game > Pause menu > Developer tools', function()
    Game:closeSaves()
    GameState.ui.devTools = true
end, gameplay('Paused'))
screen('Game > Debug', function() Game:openDebug() end, gameplay('Debug'))
screen('Game > Settings', function()
    Game:closeDebug()
    GameState.ui.devTools = false
    Game:openSettings()
end, gameplay('Settings'))
screen('Game > Settings > Back', function() Game:closeSettings() end,
    { shot = false, shows = { 'Gameplay', 'Paused' } })
-- Escape from the map opens the pause menu, and closing it goes back to the map.
screen('Game > Map', function()
    Game:closePauseMenu()
    Game:setMapMode(2)
end)
screen('Game > Map > Pause menu', function()
    assert(Game.mapMode == 2, "the map is open")
    Game:openPauseMenu()
    assert(Game.mapMode == 0 and Game.pauseMenuOpen, "the pause menu opens over the map, closing it")
end)
screen('Game > Map > Pause menu > Back', function()
    Game:closePauseMenu()
    assert(Game.mapMode == 2, "closing the pause menu goes back to the map")
end, STEP)
-- The game menu's tabs, each opened by its key's action and shown over the map.
for _, tab in ipairs({ "ship", "command", "missions", "codex", "map" }) do
    screen('Game > Menu > ' .. tab, function()
        if Game.mapMode ~= 2 or GameMenu.current ~= tab then Game:toggleMenu(tab) end
        assert(Game.mapMode == 2 and GameMenu.current == tab, "the menu shows the " .. tab .. " tab")
    end)
end
screen('Game > Menu > Ship > drop and vent', function()
    GameMenu.show("ship")
    local ship = Game.playerShip
    local inventory = ship:get(Economy.Inventory)
    -- A light good the hold has room for.
    local itemId
    for id = 1, Items:getItemCount() do
        local definition = Items:getDefinition(id)
        if definition and (definition.mass or 0) > 0 and InventoryManager:getRoomFor(inventory, id) >= 3 then
            itemId = id
            break
        end
    end
    assert(itemId, "a good fits in the hold")
    InventoryManager:add(inventory, itemId, 3)
    local before = InventoryManager:count(inventory, itemId)
    assert(PlayerCargo:drop(itemId, 1), "dropping a unit makes a canister")
    assert(PlayerCargo:vent(itemId, 1), "venting a unit")
    assert(InventoryManager:count(inventory, itemId) == before - 2, "the hold lost the dropped and the vented unit")
    assert(#CanisterSystem.canisters >= 1, "the dropped unit drifts in a canister")
end)
screen('Game > Menu > close', function()
    GameMenu.show("map")
    Game:toggleMenu("map")
    assert(Game.mapMode == 0, "the map's key on the map tab closes the menu")
end, STEP)

-- The docked screens: the ship is put near a station and flies into a port, as with the dock key.
screen('Game > Docking', function()
    local station
    for _, s in ipairs(SpawnerSystem:getStations()) do
        if not station or s.kind == "Shipyard" then station = s.entity end
    end
    local body = station:get(PhysicsComponents.RigidBody):getRigidBody()
    local p, r = body:getPos(), body:getBoundingRadius()
    Game.playerShip:get(PhysicsComponents.RigidBody):getRigidBody():setPos(Position(p.x + r * 3, p.y + r * 0.5, p.z))
end, { shot = false, ready = function()
    if PlayerDockingSystem:isDocked() then return true end
    if PlayerDockingSystem.inReach then PlayerDockingSystem:dock() end
    return false
end })
local run
screen('Game > Docked > Commodities', function()
    -- A ship of one's own and an operation that runs, for the screens that list them.
    local station = PlayerDockingSystem:station()
    PlayerManager:getPlayer():get(Economy.PlayerBankAccount):setAccountBalance(100000)
    InventoryManager:add(station:get(Economy.Inventory), Items.Constructs["ShipHull,Solo"].id, 1)
    PlayerFleet:buy(station, "Hauler")
    local task = PlayerOperations:newTask("Guard")
    task.station, task.budget = station.id, 500
    run = PlayerOperations:start(PlayerOperations:newOperation(task))
    assert(DockedScreen.show("Commodities"), "the docked Commodities screen opens")
end)
for _, name in ipairs({ "Cargo hold", "Loadout", "Ship overview", "Fleets", "Projects", "Contracts", "Factions",
    "Global market", "Finances", "Data & intel", "Cartographic Agency", "Shipyard" }) do
    screen('Game > Docked > ' .. name, function()
        assert(DockedScreen.show(name), "the docked " .. name .. " screen opens")
    end, { check = function() assert(PlayerDockingSystem:isDocked(), "the ship is still docked") end })
    if name == "Projects" then
        for _, view in ipairs({ "running", "funds" }) do
            screen('Game > Docked > Projects > ' .. view, function() DockedProjects.show(view) end)
        end
    end
end
screen('Game > Undocking', function()
    if run then PlayerOperations:stop(run) end
    assert(PlayerDockingSystem:undock(), "the ship leaves the port")
end, { shot = false, ready = function() return PlayerDockingSystem:station() == nil end,
    check = function() assert(not Game.dockedView, "the docked screens close") end })

screen('Game > Game over', function()
    Game:setMapMode(0)
    Game.playerShip:get(CoreComponents.Health):setCurrentHealth(0)
end)

-- New Game as the menu starts it: built over frames behind the loading screen, then the history's
-- timelapse, which a key skips.
screen('New game > Main menu', function() Game:returnToMainMenu() end, STEP)
screen('New game > Loading', function() Game:newGame(GAME_SEED, Scenarios.newGame) end, {
    ready = function() return Game.loadJob.backdrop ~= nil end, frames = FRAMES_PER_SCREEN, shows = { 'Loading_Game' } })
screen('New game > History timelapse', function() end, {
    ready = function() return Game.historyTimelapse ~= nil and Game.historyTimelapse:position() ~= nil end,
    shows = { 'Loading_Game' } })
screen('New game > HUD', function() end, {
    ready = function()
        if Game.historyTimelapse then Game.historyTimelapse:skip() end
        return Game.loadJob == nil
    end, shows = { 'Gameplay', 'In_Game' } })

-- The galaxy and system map: each of its modes over the galaxy, its views, a system's menu, the search.
screen('New game > Map > System', function() Game:toggleMenu("map") end)
for view, name in ipairs({ "hologram", "overlay", "rendered" }) do
    screen('New game > Map > View ' .. name, function() Game:map():setView(view) end,
        { check = function() assert(Game:map().view == view, "the map shows its " .. name .. " view") end })
end
screen('New game > Map > Flat', function()
    Game:map():setView(1)
    Game:map():setFlat(true)
end)
screen('New game > Map > Galaxy', function()
    Game:map():setFlat(false)
    Game:map():overview()
end, { frames = 5 })
for i, mode in ipairs(require('Modules.Map.Modes')) do
    screen('New game > Map > Mode ' .. mode.name, function() Game:map():setMode(i) end)
end
screen('New game > Map > Search', function()
    Game:map():setMode(1)
    Game:map():beginSearch()
    Game:map():setSearch("a")
end)
screen('New game > Map > Menu', function()
    local map = Game:map()
    map:endSearch(true)
    map:openMenu({ system = Game.galaxy.systems[Game.galaxySystem].links[1] }, Window:width() * 0.5, Window:height() * 0.5)
end, { check = function() assert(Game:map().menu, "the map's menu is open") end })
for i, mode in ipairs(require('Modules.Map.Command')) do
    screen('New game > Command > Mode ' .. mode.name, function()
        if GameMenu.current ~= "command" then Game:toggleMenu("command") end
        Game:map():setMode(i)
    end)
end

-- A jump to a linked system, then a save, both lists of saves, and loading it from the main menu.
screen('Jump > Spooling', function()
    Game:setMapMode(0)
    assert(Game:switchSystem(Game.galaxy.systems[Game.galaxySystem].links[1]))
end, { frames = FRAMES_PER_SCREEN })
screen('Jump > Lane', function() end, {
    ready = function() return Game.loadJob.started and Game.lane ~= nil end, shows = { 'Jump_Transit' } })
screen('Jump > Arrived', function() end,
    { ready = function() return Game.loadJob == nil end, shows = { 'Gameplay', 'In_Game' } })
screen('Saves > Saving', function() assert(Game:saveGame(SAVE_SLOT, { name = "Menu smoke test" })) end,
    { shot = false, ready = function() return Game.saveJob == nil end,
        check = function() assert(#GameSave.list() > 0, "the save is listed") end })
screen('Saves > Pause menu > Load game', function()
    Game:openPauseMenu()
    Game:openSaves()
end, gameplay('Saves'))
screen('Saves > Main menu', function() Game:returnToMainMenu() end, STEP)
screen('Saves > Main menu > Load game', function() UIPageMainMenu:setView('Loadgame') end, mainMenu('Loadgame'))
screen('Saves > Loading', function() assert(Game:requestLoad(GameSave.path(SAVE_SLOT))) end, {
    ready = function() return Game.loadJob.started end, frames = FRAMES_PER_SCREEN, shows = { 'Loading_Game' } })
screen('Saves > Loaded', function() end, {
    ready = function() return Game.loadJob == nil end, shows = { 'Gameplay', 'In_Game' } })

-- From the main menu, as a player would (a frame or more apart: tearing a
-- big star system down and building the next one in one frame needs GPU
-- memory for both). Regenerate gets more frames: it builds a few frames after
-- tearing down.
for _, scenario in ipairs(Scenarios) do
    screen('Scenario > ' .. scenario.name .. ' > Main menu', function() Game:returnToMainMenu() end, STEP)
    screen('Scenario > ' .. scenario.name, function() Game:startGame(GAME_SEED, scenario, { newGame = true }) end)
    screen('Scenario > ' .. scenario.name .. ' > Regenerate', function() Game:regenerateScenario() end,
        { shot = false, frames = 12 })
end

---A screen's file in the shots folder, without the extension.
---@param name string
---@return string
local function shotName(name)
    return (name:gsub('[^%w]+', '-'):gsub('-$', ''))
end

-- Two screens with one file name would overwrite each other's shot (Windows and macOS ignore case).
local names = {}
for _, s in ipairs(screens) do
    local key = shotName(s.name):lower()
    assert(not names[key], "two screens share the name " .. s.name)
    names[key] = true
end

local current = 0
local framesOnScreen = 0
local ready = false
local openedAt = 0
local lastFrame = 0

---Whether a screenshot of `s` is taken.
local function shoots(s)
    return SHOTS ~= nil and s ~= nil and s.shot ~= false
end

--- Asserts that `s` shows what it should: its page and view, and its own check.
---@param s SmokeScreen
local function checkShown(s)
    if s.shows then
        local page = UIRouter:getCurrentPage()
        local view = page and page:getCurrentView()
        assert(page and page.name == s.shows[1], s.name .. ": the page is " .. tostring(page and page.name))
        assert(not s.shows[2] or (view and view.name == s.shows[2]), s.name .. ": the view is " .. tostring(view and view.name))
    end
    if s.check then s.check() end
end

--- Called once per frame: after a screen's frames (`FRAMES_PER_SCREEN`, counted once it is ready), check
--- it and open the next one; after the last one, report the pass and quit.
local function advance()
    framesOnScreen = framesOnScreen + 1
    if current > #screens then
        return -- passed; the engine stops after this frame
    end
    local shown = screens[current]
    if shown then
        if not ready then
            ready = shown.ready == nil or shown.ready()
            if not ready then
                assert(Engine:getTime() - openedAt < READY_S, shown.name .. " took too long")
                return
            end
            framesOnScreen = 0
        end
        if framesOnScreen < (shown.frames or (shoots(shown) and SHOT_FRAMES) or FRAMES_PER_SCREEN) then
            -- For a shot, no frame is shorter than its time step: the clock keeps up with the frames.
            while shoots(shown) and Engine:getTime() - lastFrame < SHOT_FRAME_S do end
            lastFrame = Engine:getTime()
            return
        end
        -- The shot first: a check may close what it checked.
        if shoots(shown) then Game:captureSave(string.format('%s/%s.png', SHOTS, shotName(shown.name))) end
        checkShown(shown)
    end

    current = current + 1
    framesOnScreen, ready, openedAt = 0, false, Engine:getTime()

    local nextScreen = screens[current]
    if not nextScreen then
        Log.Info('MenuSmokeTest: passed, %d screens', #screens)
        Engine:exit()
        return
    end

    Log.Info('MenuSmokeTest: checking %s (%d/%d)', nextScreen.name, current, #screens)
    nextScreen.open()
end

local gameOnInit = Game.onInit
function Game:onInit()
    gameOnInit(self)

    -- A window instead of the game's borderless fullscreen, and no music.
    GameState.render.fullscreen = false
    Window:setFullscreen(false, false)
    self:soundOff()
end

-- `LTHEORY_CAPTURE` (a fixed time step and window size, for the shots) also asks for one picture after
-- some frames and an exit; this test takes its own.
function Game:captureTick() end

-- Wrapped before `appInit` subscribes `onPreRender` to the frame event.
local gameOnPreRender = Game.onPreRender
function Game:onPreRender(data)
    gameOnPreRender(self, data)
    advance()
end

return Game
