-- Checks how missions end (doc/script/missions.md): each once, with one outcome and one notice, whatever
-- happens afterwards.
-- - A mission moves through its steps as their events come and is complete after the last; events that
--   come later, or a drop, change nothing. One event may move several missions.
-- - When the tracked mission ends the oldest still running is tracked; a thing offered once is not offered
--   again; of the ended missions the newest `keepEnded` are kept.
-- - Notices wait while the player is in a fight.
-- - A patrol the player takes is a mission that ends as its contract does: complete when it is served and
--   paid, dropped when it is given up, failed when it lapses. A mission to a place that is gone goes cold.
-- Logs each failed check and ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe Missions/MissionEndTest
local Application = require("States.Application")
local Entity = require("Core.ECS.Entity")
local Registry = require("Core.ECS.Registry")
local CoreEntities = require("Modules.Core.Entities")
local Constructs = require("Modules.Constructs.Components")
local Economy = require("Modules.Economy.Components")
local PhysicsComponents = require("Modules.Physics.Components")
local AccountManager = require("Modules.Economy.Managers.AccountManager")
local MarketplaceSystem = require("Modules.Economy.Systems.MarketplaceSystem")
local ThreatSystem = require("Modules.Factions.Systems.ThreatSystem")
local Missions = require("Modules.Missions")
local PlayerManager = require("Modules.Player.Managers.PlayerManager")
local PlayerContracts = require("Modules.Player.Managers.PlayerContracts")
local PlayerContractSystem = require("Modules.Player.Systems.PlayerContractSystem")
local ProjectManager = require("Modules.Projects.Managers.ProjectManager")
local ProjectMethods = require("Modules.Projects.Managers.ProjectMethods")
local ProjectSystem = require("Modules.Projects.Systems.ProjectSystem")
local MissionDefs = require("Shared.Definitions.MissionDefs")
local DamageEvents = require("Shared.Helpers.DamageEvents")
local WorldEvents = require("Shared.Helpers.WorldEvents")

local MissionManager, MissionSystem, MissionSources = Missions.Manager, Missions.System, Missions.Sources

---@class MissionEndTest: Application
local MissionEndTest = Subclass("MissionEndTest", Application)

local SOURCE = "TestErrands"

function MissionEndTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("MissionEndTest: FAILED: " .. what, ...)
    end
end

-- Helpers ------------------------------------------------------------------------------------------------

local function step(seconds)
    return { deltaTime = function() return seconds end }
end

---Runs the economy's clock, the player's contract and the missions for `seconds`, a second at a time.
local function run(seconds)
    for _ = 1, seconds do
        MarketplaceSystem:update(1)
        PlayerContractSystem:onPreSim(step(1))
        MissionSystem:onPreSim(step(1))
    end
end

local function use(action)
    WorldEvents:report("PlayerUsed", { action = action })
end

local function statusOf(mission)
    local data = mission and MissionManager:dataOf(mission)
    return data and data.status or "gone"
end

---The outcomes told of `mission` since the last look, as "complete,dropped".
function MissionEndTest:ends(mission)
    local outcomes = {}
    for _, notice in ipairs(MissionSystem.notices) do
        if notice.kind == "end" and notice.mission == mission then outcomes[#outcomes + 1] = notice.outcome end
    end
    return table.concat(outcomes, ",")
end

---Offers an errand: to use the actions `one` and then `two`.
local function errand(key)
    return MissionSources:offer(SOURCE, { kind = "TestErrand", key = key })
end

local function place(entity, x)
    local body = RigidBody.CreateSphere()
    body:setScale(0.01)
    body:setKinematic(true)
    body:setPos(Position(x, 0, 0))
    entity:add(PhysicsComponents.RigidBody()):setRigidBody(body)
    return entity
end

-- The checks -----------------------------------------------------------------------------------------------

function MissionEndTest:checkSteps()
    local first, second = errand("first"), errand("second")
    self:check(first ~= nil and second ~= nil and errand("first") == nil, "a thing is offered once")
    self:check(MissionSystem:tracked() == first, "the first mission is tracked")
    use("two")
    self:check(MissionManager:dataOf(first).current == 1, "a step waits for its own event")
    use("one")
    self:check(MissionManager:dataOf(first).current == 2 and MissionManager:dataOf(second).current == 2,
        "an event moves every mission that waits for it")
    self:check(MissionSystem:track(second), "the player can track another")
    MissionSystem:drop(second)
    self:check(statusOf(second) == "dropped" and MissionSystem:tracked() == first,
        "dropped, the oldest running is tracked (%s)", statusOf(second))
    local third = errand("third")
    use("two")
    self:check(statusOf(first) == "complete" and statusOf(second) == "dropped" and statusOf(third) == "active",
        "the last step completes a mission, and none that has ended (%s, %s, %s)", statusOf(first), statusOf(second),
        statusOf(third))
    self:check(MissionSystem:tracked() == third and not MissionSystem:track(first), "an ended one can't be tracked")

    -- Nothing that comes later ends it again.
    local endedAt = MissionManager:dataOf(first).endedAt
    run(10)
    use("one")
    use("two")
    MissionSystem:drop(first)
    MissionManager:finish(first, "failed")
    self:check(statusOf(first) == "complete" and MissionManager:dataOf(first).endedAt == endedAt,
        "a complete mission stays so (%s)", statusOf(first))
    self:check(self:ends(first) == "complete" and self:ends(second) == "dropped", "each end is told once (%s; %s)",
        self:ends(first), self:ends(second))
    self:check(statusOf(third) == "complete" and MissionSystem:tracked() == nil and #MissionManager:active() == 0,
        "with none running none is tracked (%s)", statusOf(third))
end

function MissionEndTest:checkKept()
    local keep = MissionManager.keepEnded
    local last
    for i = 1, keep + 5 do
        last = errand("kept " .. i)
        MissionSystem:drop(last)
        run(1)
    end
    local ended = MissionManager:all(false)
    self:check(#ended == keep, "only the newest ended missions are kept (%d)", #ended)
    self:check(ended[#ended] == last and MissionManager:find("kept 5") == nil and MissionManager:find("kept 6") ~= nil,
        "the oldest are forgotten first")
    local running = errand("running")
    MissionSystem:drop(errand("one more"))
    self:check(statusOf(running) == "active", "and never one still running (%s)", statusOf(running))
    MissionSystem:drop(running)
end

function MissionEndTest:checkNotices()
    MissionSystem.notices = {}
    local mission = errand("fight")
    DamageEvents:report(self.ship.id, nil, 5)
    self:check(MissionSystem:nextNotice() == nil, "notices wait while the player is hit")
    run(MissionSystem.fightHoldS + 1)
    local notice = MissionSystem:nextNotice()
    self:check(notice ~= nil and notice.kind == "new" and notice.mission == mission, "they come after the fight")
    self:check(MissionSystem:nextNotice() == nil, "each once")
    MissionSystem:drop(mission)
end

---An employer whose station is under threat, and the mission of its patrol contract, taken by the player.
function MissionEndTest:takePatrol()
    local employer = CoreEntities.Player("Employer", true)
    employer:get(Economy.PlayerBankAccount):setAccountBalance(1000)
    local station = place(Entity.Create("Station", Economy.Inventory(1e9), Economy.Marketplace(),
        Economy.Ownership(employer.id), Constructs.SpaceStation()), 0)
    ThreatSystem.threat[station.id] = 2
    local project = ProjectManager:create({ kind = "Secure", ownerId = employer.id, budget = 1000,
        target = { station = station.id, level = 1, calmS = 0 } })
    ProjectSystem:check()
    local row
    for _, r in ipairs(PlayerContracts:open()) do if r.project == project then row = r end end
    self:check(row ~= nil and PlayerContracts:accept(row), "the player takes a patrol")
    local mission = Missions.Contracts.missionOf(project)
    self:check(mission ~= nil and MissionSystem:tracked() == mission, "it is the tracked mission")
    self.over = function()
        ThreatSystem.threat[station.id] = nil
        ProjectManager:finish(project, "cancelled")
        Registry:destroyEntity(station)
    end
    return mission, PlayerContracts:current(), row and row.pay or 0, project
end

function MissionEndTest:checkContracts()
    local function balance() return AccountManager:balanceOf(self.player) end

    local mission, contract, pay = self:takePatrol()
    local before = balance()
    run(contract.duration - 5)
    self:check(statusOf(mission) == "active" and balance() == before, "a patrol under way is a mission under way (%s)",
        statusOf(mission))
    run(10)
    self:check(statusOf(mission) == "complete" and balance() == before + pay, "served and paid, it is complete (%s, %d)",
        statusOf(mission), balance() - before)
    run(contract.duration + 10)
    self:check(self:ends(mission) == "complete" and balance() == before + pay, "once (%s, %d)", self:ends(mission),
        balance() - before)
    self.over()
    self:check(self:ends(mission) == "complete", "its project's end is none of its (%s)", self:ends(mission))

    mission = self:takePatrol()
    before = balance()
    run(5)
    PlayerContracts:abandon()
    run(5)
    self:check(self:ends(mission) == "dropped" and balance() == before, "given up, it is dropped (%s, %d)",
        self:ends(mission), balance() - before)
    self.over()

    mission, contract = self:takePatrol()
    before = balance()
    run(5)
    self.body:setPos(Position(1e6, 0, 0))
    run(math.ceil(contract.expiresAt - MarketplaceSystem:now()) + 2)
    self:check(self:ends(mission) == "failed" and balance() == before, "lapsed, it failed (%s, %d)", self:ends(mission),
        balance() - before)
    self.body:setPos(Position(0, 0, 0))
    self.over()
end

function MissionEndTest:checkLost()
    local station = place(Entity.Create("Depot", Economy.Marketplace()), 5000)
    local mission = MissionSources:offer(SOURCE, { kind = "TestVisit", key = station, given = { place = station } })
    run(10)
    self:check(statusOf(mission) == "active", "a place to visit is a mission (%s)", statusOf(mission))
    Registry:destroyEntity(station)
    run(10)
    self:check(self:ends(mission) == "cold", "with the place gone it goes cold (%s)", self:ends(mission))
end

function MissionEndTest:onInit()
    self.passed, self.failed = 0, 0
    ProjectSystem:setPlanner(ProjectMethods)
    MissionDefs.register({
        id = "TestErrand", source = "lead", title = "An errand", roles = {},
        steps = { { kind = "Use", action = "one" }, { kind = "Use", action = "two" } },
    })
    MissionDefs.register({
        id = "TestVisit", source = "lead", title = "A visit",
        roles = { { name = "place", keep = true, select = { kind = "station" } } },
        steps = { { kind = "Reach", role = "place" } },
    })
    MissionSources:register(SOURCE, { events = {}, heard = function() end })
    -- The tutorials a first contract hands out are not what is checked here.
    GameState.ui.tutorials = false
    self.ship = place(Entity.Create("Player's ship"), 0)
    self.body = self.ship:get(PhysicsComponents.RigidBody):getRigidBody()
    self.player = PlayerManager:begin(self.ship, { name = "Player", credits = 500, holdCapacity = 1e6 })

    self:checkSteps()
    self:checkKept()
    self:checkNotices()
    self:checkContracts()
    self:checkLost()

    Log.Info("MissionEndTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return MissionEndTest
