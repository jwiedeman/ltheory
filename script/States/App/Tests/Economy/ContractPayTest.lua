-- Checks what contracts pay (doc/script/projects.md, doc/script/player.md): a project's money goes to
-- whoever does its work, once, and what is left goes back to its owner. Through all of it the credits in
-- the accounts and in escrow add up to what there was.
-- - A haul contract pays its fee only for the units its project still wanted; a recovery contract only
--   for the units lost; neither past its escrow. Stolen goods move to the station that wants them.
-- - A scouting contract pays the first ship there, once. A bounty nobody may take goes back.
-- - A patrol the player took counts the time on post, pays once when it is served, out of the project's
--   escrow or, once the project has ended, out of its owner's account; given up, lapsed or with its
--   station gone it pays nothing, and the player can take another.
-- - A project the player calls off gives back its budget, once, and nobody else's can be called off.
-- Logs each failed check and ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe Economy/ContractPayTest
local Application = require("States.Application")
local Entity = require("Core.ECS.Entity")
local Registry = require("Core.ECS.Registry")
local CoreEntities = require("Modules.Core.Entities")
local Economy = require("Modules.Economy.Components")
local PhysicsComponents = require("Modules.Physics.Components")
local PlayerComponents = require("Modules.Player.Components")
local AccountManager = require("Modules.Economy.Managers.AccountManager")
local InventoryManager = require("Modules.Economy.Managers.InventoryManager")
local MarketplaceSystem = require("Modules.Economy.Systems.MarketplaceSystem")
local EconomyAgentSystem = require("Modules.Economy.Systems.EconomyAgentSystem")
local ThreatSystem = require("Modules.Factions.Systems.ThreatSystem")
local PlayerManager = require("Modules.Player.Managers.PlayerManager")
local PlayerContracts = require("Modules.Player.Managers.PlayerContracts")
local PlayerContractSystem = require("Modules.Player.Systems.PlayerContractSystem")
local PlayerTrade = require("Modules.Player.Managers.PlayerTrade")
local ProjectManager = require("Modules.Projects.Managers.ProjectManager")
local ProjectMethods = require("Modules.Projects.Managers.ProjectMethods")
local ProjectSystem = require("Modules.Projects.Systems.ProjectSystem")
local SecurityProjectSystem = require("Modules.Projects.Systems.SecurityProjectSystem")
local DamageEvents = require("Shared.Helpers.DamageEvents")
local Items = require("Shared.Registries.Items")
require("Shared.Definitions.ItemDefs")

---@class EconomyContractPayTest: Application
local ContractPayTest = Subclass("EconomyContractPayTest", Application)

local IRON = Items.RefinedMaterials.Iron.id
local RADIUS = 0.01

function ContractPayTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("EconomyContractPayTest: FAILED: " .. what, ...)
    end
end

-- Who there is -------------------------------------------------------------------------------------------

---Gives an entity a body at `x` on the x axis.
local function place(entity, x)
    local body = RigidBody.CreateSphere()
    body:setScale(RADIUS)
    body:setKinematic(true)
    body:setPos(Position(x, 0, 0))
    entity:add(PhysicsComponents.RigidBody()):setRigidBody(body)
    return entity
end

---An employer with `credits`, and everyone's accounts counted from now on (`checkTotals`).
function ContractPayTest:employer(credits)
    local employer = CoreEntities.Player("Employer", true)
    employer:get(Economy.PlayerBankAccount):setAccountBalance(credits)
    self.accounts = { employer, self.player, self.rival }
    self.total = self:credits()
    return employer
end

---The employer's station: a market without taxes that pays from the employer's account.
local function newStation(employer)
    local station = Entity.Create("Station", Economy.Inventory(1e9), Economy.Marketplace(), Economy.Ownership(employer.id))
    station:get(Economy.Marketplace):setTax(0)
    return place(station, 0)
end

---Every credit there is: in the accounts, in the projects' escrow and in the markets' bids.
function ContractPayTest:credits()
    local total = 0
    for _, account in ipairs(self.accounts) do total = total + AccountManager:balanceOf(account) end
    for _, project in ipairs(ProjectManager:all()) do total = total + ProjectManager:dataOf(project).escrow end
    for _, market in Registry:iterEntities(Economy.Marketplace) do
        for _, bid in ipairs(market:getBids()) do
            total = total + bid:get(Economy.Quantity):getQuantity() * bid:get(Economy.Price):getPrice()
        end
    end
    return total
end

function ContractPayTest:checkTotals(when)
    local total = self:credits()
    self:check(total == self.total, "%s no credit is made or lost (%d, not %d)", when, total, self.total)
end

local function balance(who)
    return AccountManager:balanceOf(who)
end

local function goods(who)
    return InventoryManager:count(who:get(Economy.Inventory), IRON)
end

local function give(who, count)
    assert(InventoryManager:add(who:get(Economy.Inventory), IRON, count))
end

---Opens a project of the employer's and has it post its contract.
---@return Entity project, ProjectComponent data
local function open(employer, kind, budget, target, takers)
    local project = ProjectManager:create({ kind = kind, ownerId = employer.id, budget = budget, target = target,
        takers = takers })
    ProjectSystem:check()
    return project, ProjectManager:dataOf(project)
end

-- Hauls, recoveries, stolen goods ----------------------------------------------------------------------------

function ContractPayTest:checkHaul()
    local employer = self:employer(10000)
    local station = newStation(employer)
    local project, data = open(employer, "Supply", 1000, { station = station.id, item = IRON, quantity = 10 })
    local fee = data.contract and data.contract.fee or 0
    self:check(fee > 0 and fee * 10 <= 1000, "a Supply project pays a fee a unit (%d)", fee)
    MarketplaceSystem:postBid(station, station, IRON, 30, 50)
    give(self.ship, 25)

    local before = balance(self.player)
    local _, paid = PlayerTrade:place(station, IRON, "sell", 4, 50)
    self:check(goods(station) == 4 and paid == 4 * fee and balance(self.player) == before + 4 * 50 + paid,
        "a sale into the contract earns its fee on top (%d)", paid)
    before = balance(self.player)
    _, paid = PlayerTrade:place(station, IRON, "sell", 16, 50)
    self:check(goods(station) == 20 and balance(self.player) == before + 16 * 50 + paid, "the rest sells too")
    self:check(paid == 6 * ProjectMethods.contracts("haul")[station.id .. ":" .. IRON].fee,
        "with the fee only for the units still wanted (%d)", paid)
    _, paid = PlayerTrade:place(station, IRON, "sell", 5, 50)
    self:check(paid == 0, "a station that has what it wanted pays no fee (%d)", paid)
    self:checkTotals("while hauling")
    local escrow = data.escrow
    before = balance(employer)
    ProjectSystem:check()
    self:check(data.status == "done" and data.escrow == 0 and balance(employer) == before + escrow,
        "supplied, the project gives its owner the rest back (%d)", balance(employer) - before)
    ProjectManager:finish(project, "cancelled")
    self:check(data.status == "done", "a project ends once (%s)", data.status)
    self:checkTotals("after the haul")
    MarketplaceSystem:cancelOrdersOf(station, station)

    -- The escrow holds less than the fee: that much is paid, and no more.
    project, data = open(employer, "Supply", 100, { station = station.id, item = IRON, quantity = 45 })
    local spare = data.escrow - 3
    self:check(ProjectManager:pay(project, self.rival, spare, "test") == spare and data.escrow == 3, "an escrow runs low")
    give(station, 10)
    data.contract.fee = 2
    paid = ProjectMethods.payHaul(self.ship, station.id, IRON, 10)
    self:check(paid == 3 and data.escrow == 0, "a contract pays no more than its escrow holds (%d)", paid)
    self:check(ProjectMethods.payHaul(self.ship, station.id, IRON, 10) == 0, "and then nothing")
    self:checkTotals("with the escrow paid out")
    ProjectManager:finish(project, "cancelled")
end

function ContractPayTest:checkRecovery()
    local employer = self:employer(10000)
    local station = newStation(employer)
    local project, data = open(employer, "Recover", 103, { station = station.id, item = IRON, quantity = 5,
        x = 0, y = 0, z = 0, radius = 1 })
    local fee = data.contract and data.contract.fee or 0
    self:check(fee == 20, "a recovery shares its escrow over the units lost (%d)", fee)
    self:check(ProjectMethods.payRecover(self.ship, station.id, IRON, 3) == 3 * fee, "it pays for units brought in")
    ProjectSystem:check()
    self:check(data:isOpen(), "and waits for the rest")
    self:check(ProjectMethods.payRecover(self.ship, station.id, IRON, 9) == 2 * fee, "but only for as many as were lost")
    self:check(ProjectMethods.payRecover(self.ship, station.id, IRON, 9) == 0, "then for none")
    local before = balance(employer)
    ProjectSystem:check()
    self:check(data.status == "done" and balance(employer) == before + 3, "the rest of its escrow goes back")
    self:check(ProjectMethods.payRecover(self.ship, station.id, IRON, 1) == 0, "an ended recovery pays nothing")
    self:checkTotals("after a recovery")
    self:check(ProjectManager:dataOf(project).spent == 100, "it spent what it paid")
end

function ContractPayTest:checkStolen()
    local employer = self:employer(10000)
    local station = newStation(employer)
    local raider = Entity.Create("Raider", Economy.Inventory(1e6), Economy.Ownership(employer.id))
    give(raider, 8)
    local project, data = open(employer, "Acquire", 500, { station = station.id, item = IRON, quantity = 20 })
    -- As the Steal method posts it, for an owner with raiders and the character for it.
    data.contract = { kind = "steal", station = station.id, item = IRON, fee = 10, takers = "own" }
    local before = balance(employer)
    self:check(ProjectMethods.payStolen(self.ship, IRON, 3) == 0, "only the owner's ships steal for it")
    self:check(ProjectMethods.payStolen(raider, IRON, 9) == 0 and goods(raider) == 8, "a raider hands over what it has")
    self:check(ProjectMethods.payStolen(raider, IRON, 5) == 5 and goods(raider) == 3 and goods(station) == 5,
        "stolen goods go to the station (%d, %d)", goods(raider), goods(station))
    self:check(balance(employer) == before + 50, "the raider is paid for them (%d)", balance(employer) - before)
    ProjectManager:finish(project, "cancelled")
    self:check(ProjectMethods.payStolen(raider, IRON, 3) == 0 and goods(raider) == 3, "an ended project wants nothing")
    self:checkTotals("after a theft")
end

-- Scouting and bounties ------------------------------------------------------------------------------------------

function ContractPayTest:checkScout()
    local employer = self:employer(1000)
    local project, data = open(employer, "Explore", 400, { x = 1000, y = 0, z = 0, radius = 10 })
    local before = balance(self.player)
    ProjectSystem:check()
    self:check(data:isOpen() and balance(self.player) == before, "nobody is paid for a region not reached")
    self.body:setPos(Position(995, 0, 0))
    ProjectMethods.step(project, data)
    ProjectMethods.step(project, data)
    self:check(balance(self.player) == before + 400, "the first one there is paid, once (%d)",
        balance(self.player) - before)
    ProjectSystem:check()
    ProjectSystem:check()
    self:check(data.status == "done" and balance(self.player) == before + 400, "and the project is done")
    self:checkTotals("after scouting")
    self.body:setPos(Position(0, 0, 0))
end

function ContractPayTest:checkBounty()
    local employer = self:employer(1000)
    local function bounty(takers, killer)
        local target = Entity.Create("Target")
        local _, data = open(employer, "Destroy", 300, { entity = target.id }, takers)
        SecurityProjectSystem:check()
        if killer then DamageEvents:report(target.id, killer, 10) end
        Registry:destroyEntity(target)
        ProjectSystem:check()
        ProjectSystem:check()
        return data
    end
    local before = balance(self.player)
    local data = bounty("anyone", self.ship)
    self:check(data.status == "done" and balance(self.player) == before + 300 and balance(employer) == 700,
        "a bounty is paid once (%d)", balance(self.player) - before)
    data = bounty("own", self.ship)
    self:check(data.status == "done" and balance(self.player) == before + 300 and balance(employer) == 700,
        "one the killer may not take goes back (%d, %d)", balance(self.player) - before, balance(employer))
    data = bounty("anyone", nil)
    self:check(data.status == "done" and balance(employer) == 700, "as does one nobody earned (%d)", balance(employer))
    self:checkTotals("after the bounties")
end

-- Patrols the player takes -------------------------------------------------------------------------------------------

---Runs the player's contract for `seconds`, half a second at a time.
local function serve(seconds)
    for _ = 1, seconds * 2 do PlayerContractSystem:onPreSim({ deltaTime = function() return 0.5 end }) end
end

---A station under threat whose patrol contract the player has taken.
function ContractPayTest:takePatrol(budget)
    local employer = self:employer(budget)
    local station = newStation(employer)
    ThreatSystem.threat[station.id] = 2
    local project, data = open(employer, "Secure", budget, { station = station.id, level = 1, calmS = 0 })
    local row
    for _, r in ipairs(PlayerContracts:open()) do if r.project == project then row = r end end
    self:check(row ~= nil and row.kind == "patrol" and row.pay > 0, "a threatened station hires a patrol")
    self:check(row ~= nil and PlayerContracts:accept(row), "the player takes it")
    return { employer = employer, station = station, project = project, data = data, row = row,
        contract = PlayerContracts:current(), before = balance(self.player), pay = row and row.pay or 0 }
end

---The patrol is over: the player has been paid `paid`, and holds no contract any more.
function ContractPayTest:checkPatrolOver(patrol, paid, what)
    local claims = EconomyAgentSystem.externalClaims or {}
    self:check(PlayerContracts:current() == nil and claims.player == nil, "%s: the contract and its slot are let go", what)
    self:check(balance(self.player) == patrol.before + paid, "%s: it pays %d (%d)", what, paid,
        balance(self.player) - patrol.before)
    serve(400)
    self:check(balance(self.player) == patrol.before + paid, "%s: and nothing more later (%d)", what,
        balance(self.player) - patrol.before)
    self:checkTotals(what)
    ThreatSystem.threat[patrol.station.id] = nil
    ProjectManager:finish(patrol.project, "cancelled")
    self:checkTotals(what .. ", its project over,")
    if Registry:hasEntity(patrol.station) then Registry:destroyEntity(patrol.station) end
end

function ContractPayTest:checkPatrols()
    local patrol = self:takePatrol(1000)
    local contract = patrol.contract
    self:check(not PlayerContracts:accept(patrol.row), "one contract at a time")
    self:check(EconomyAgentSystem.externalClaims.player ~= nil, "it holds its slot on the board")
    self.body:setPos(Position(1000, 0, 0))
    serve(20)
    self:check(contract.onPost == 0, "time away from the post doesn't count (%g)", contract.onPost)
    self.body:setPos(Position(0, 0, 0))
    serve(contract.duration - 1)
    self:check(PlayerContracts:current() ~= nil and balance(self.player) == patrol.before, "it isn't paid before it is served")
    serve(2)
    self:check(patrol.data.escrow == 1000 - patrol.pay, "it is paid out of the escrow (%d left)", patrol.data.escrow)
    self:checkPatrolOver(patrol, patrol.pay, "served")

    patrol = self:takePatrol(1000)
    serve(20)
    self:check(PlayerContracts:abandon() and not PlayerContracts:abandon(), "a contract can be given up, once")
    self:checkPatrolOver(patrol, 0, "given up")

    patrol = self:takePatrol(1000)
    self.body:setPos(Position(1000, 0, 0))
    MarketplaceSystem:update(patrol.contract.expiresAt - MarketplaceSystem:now())
    self.body:setPos(Position(0, 0, 0))
    serve(1)
    self:checkPatrolOver(patrol, 0, "lapsed")

    patrol = self:takePatrol(1000)
    serve(20)
    Registry:destroyEntity(patrol.station)
    serve(1)
    self:checkPatrolOver(patrol, 0, "its station gone")

    -- The project ends first: its owner pays for the patrol, as far as it can.
    patrol = self:takePatrol(1000)
    ProjectManager:finish(patrol.project, "done")
    self:check(balance(patrol.employer) == 1000, "an ended project gives its escrow back")
    serve(patrol.contract.duration + 1)
    self:check(balance(patrol.employer) == 1000 - patrol.pay, "its owner pays what it owed (%d)", balance(patrol.employer))
    self:checkPatrolOver(patrol, patrol.pay, "served after its project")

    patrol = self:takePatrol(1000)
    ProjectManager:finish(patrol.project, "done")
    AccountManager:payUpTo(patrol.employer, self.rival, 1000 - 7)
    serve(patrol.contract.duration + 1)
    self:checkPatrolOver(patrol, 7, "served for an owner with 7 left")
end

-- The player's own projects ----------------------------------------------------------------------------------------------

function ContractPayTest:checkOwnProjects()
    local employer = self:employer(1000)
    local before = balance(self.player)
    local target = { x = 5000, y = 0, z = 0, radius = 1 }
    local project = PlayerContracts:create({ kind = "Explore", target = target, budget = 250 })
    self:check(project ~= nil and balance(self.player) == before - 250 and #PlayerContracts:own() == 1,
        "the player's project holds its budget (%d)", before - balance(self.player))
    self:check(PlayerContracts:cancel(project) and balance(self.player) == before, "called off, it comes back (%d)",
        balance(self.player) - before)
    self:check(not PlayerContracts:cancel(project) and balance(self.player) == before, "once (%d)",
        balance(self.player) - before)
    local other = open(employer, "Explore", 250, target)
    self:check(not PlayerContracts:cancel(other) and ProjectManager:dataOf(other):isOpen(),
        "the player can't call off another's")
    project = PlayerContracts:create({ kind = "Explore", target = target, budget = before + 1000 })
    self:check(ProjectManager:dataOf(project).escrow == before and balance(self.player) == 0,
        "a budget is at most what the player has (%d)", balance(self.player))
    self:checkTotals("with projects open")
    PlayerContracts:cancel(project)
    ProjectManager:finish(other, "cancelled")
    self:checkTotals("with projects called off")
end

function ContractPayTest:onInit()
    self.passed, self.failed = 0, 0
    ProjectSystem:setPlanner(ProjectMethods)
    self.ship = place(Entity.Create("Player's ship"), 0)
    self.body = self.ship:get(PhysicsComponents.RigidBody):getRigidBody()
    self.player = PlayerManager:begin(self.ship, { name = "Player", credits = 500, holdCapacity = 1e6 })
    self.rival = CoreEntities.Player("Rival", true)
    self.rival:get(Economy.PlayerBankAccount):setAccountBalance(0)

    self:checkHaul()
    self:checkRecovery()
    self:checkStolen()
    self:checkScout()
    self:checkBounty()
    self:checkPatrols()
    self:checkOwnProjects()

    self:check(self.ship:get(PlayerComponents.Contract) == nil, "no contract is left")
    Log.Info("EconomyContractPayTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return ContractPayTest
