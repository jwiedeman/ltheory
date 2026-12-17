-- Checks the rules of damage on every way a ship takes it: a bolt, a missile, a beam on its target, a
-- beam fired at nothing, a piece of debris, a star's heat and a virtual ship's fight. Each deals the
-- same amounts to the same targets through the system that owns it, and has to leave the same shield
-- and hull.
-- - The shield takes damage first, the hull what got through, and neither goes below zero.
-- - A hull is destroyed at zero, not before; its destruction is told once, and nothing hits it after.
-- - A shield recharges only once it has gone its delay without a hit, at its rate, up to its size.
-- - A shot's multipliers for shields and hulls count only for what each of them takes.
-- - A shot passes the ship that fired it and a ship already destroyed, and a shield doesn't stop what is
--   fired from inside it.
-- Needs no game: the targets are spheres in a physics world of the test's own. Logs each failed check and
-- ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe Constructs/DamageTest
local Application = require("States.Application")
local Registry = require("Core.ECS.Registry")
local CoreComponents = require("Modules.Core.Components")
local Constructs = require("Modules.Constructs.Components")
local Economy = require("Modules.Economy.Components")
local Factions = require("Modules.Factions.Components")
local PhysicsComponents = require("Modules.Physics.Components")
local PresenceComponents = require("Modules.Presence.Components")
local FactionManager = require("Modules.Factions.Managers.FactionManager")
local BeamSystem = require("Modules.Constructs.Systems.BeamSystem")
local ContactIndex = require("Modules.Constructs.Systems.ContactIndex")
local ProjectileSystem = require("Modules.Constructs.Systems.ProjectileSystem")
local ShieldSystem = require("Modules.Constructs.Systems.ShieldSystem")
local WeaponBattery = require("Modules.Constructs.Systems.WeaponBattery")
local DormantShipSystem = require("Modules.Presence.Systems.DormantShipSystem")
local StarHeatSystem = require("Modules.CelestialObjects.Systems.StarHeatSystem")
local DamageEvents = require("Shared.Helpers.DamageEvents")
local DebrisImpact = require("Shared.Helpers.DebrisImpact")
local BeamRegistry = require("Shared.Registries.BeamRegistry")
local ProjectileRegistry = require("Shared.Registries.ProjectileRegistry")
local ScaleConfig = require("Config.Gen.UniverseScaleConfig")
require("Shared.Definitions.WeaponDefs")

---@class DamageTest: Application
local DamageTest = Subclass("DamageTest", Application)

local RADIUS = ScaleConfig:toGameUnits(50, "starSystem")
local STEP = 1 / 60
-- A shot crosses three radii a step, from twenty away.
local SPEED, REACH = 3 * RADIUS / STEP, 20 * RADIUS
-- A hit lasts a second in four ticks, so the parts add up exactly.
local TICK, TICKS = 0.25, 4
local TOLERANCE = 1e-6

function DamageTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("DamageTest: FAILED: " .. what, ...)
    end
end

-- Targets and shooters -----------------------------------------------------------------------------------

---A sphere of `RADIUS` at `position`, at rest, owned by `owner` and armed, so a virtual ship fights it.
function DamageTest:ship(position, owner)
    local entity = Registry:createEntity()
    local body = RigidBody.CreateSphere()
    body:setScale(RADIUS)
    body:setKinematic(true)
    entity:add(PhysicsComponents.RigidBody()):setRigidBody(body)
    self.world:addRigidBody(body)
    body:setPos(position)
    entity:add(Constructs.Targetable(owner.name, "medium"))
    entity:add(Constructs.WeaponControl())
    entity:add(Economy.Ownership(owner.faction.id))
    self.ships[#self.ships + 1] = { entity = entity, body = body }
    return entity, body
end

---A target away from every other, with a shield of `shield` (nil: it has none) and a hull of `hull`.
---@return table target { entity, body, position, health, defense }
function DamageTest:target(shield, hull)
    self.row = self.row + 1
    local position = Position(0, self.row * 100 * RADIUS, 0)
    local entity, body = self:ship(position, self.defender)
    local health = entity:add(CoreComponents.Health(hull))
    local defense = shield and entity:add(Constructs.Defense(hull, shield, 0, 0)) or nil
    return { entity = entity, body = body, position = position, health = health, defense = defense }
end

---The ship that attacks `target`, `distance` away from it (`REACH` by default).
function DamageTest:attacker(target, distance)
    local p = target.position
    return self:ship(Position(p.x - (distance or REACH), p.y, p.z), self.raider)
end

---Takes the ships of the case before out of the world, so nothing but the next one's is hit.
function DamageTest:reset()
    for _, ship in ipairs(self.ships) do
        self.world:removeRigidBody(ship.body)
        Registry:destroyEntity(ship.entity)
    end
    self.ships = {}
end

---A battery standing in for a ship's: the real one's callbacks, and a count of the kills it heard of.
function DamageTest:battery(shooter, target)
    return {
        ship = shooter, world = self.world, projectiles = {}, beams = {}, kills = 0,
        weaponTargetEntity = target.entity, weaponTargetBody = target.body,
        spawnBeam = WeaponBattery.spawnBeam, removeBeam = WeaponBattery.removeBeam,
        getMountTarget = WeaponBattery.getMountTarget, removeProjectile = WeaponBattery.removeProjectile,
        removeProjectileRecord = WeaponBattery.removeProjectileRecord,
        onTargetDestroyed = function(battery) battery.kills = battery.kills + 1 end,
    }
end

-- The ways to deal damage ----------------------------------------------------------------------------------

---Flies `battery`'s shots until each has struck or run out.
function DamageTest:fly(battery)
    for _ = 1, 60 do
        ContactIndex:invalidate()
        ProjectileSystem:refreshContacts(STEP)
        ProjectileSystem:step(STEP)
        ProjectileSystem:update(battery, STEP)
        if #battery.projectiles == 0 then return end
    end
    self:check(false, "every shot ends")
end

---Fires a shot along x at `target` from `distance` away. `spec` may name its `sourceShip`, `guidance`,
---`shieldMultiplier` and `hullMultiplier`.
function DamageTest:shoot(battery, target, amount, spec)
    spec = spec or {}
    local p = target.position
    local record = ProjectileSystem:newShot({
        source = battery.ship, sourceShip = spec.sourceShip or battery.ship, damage = amount,
        position = Position(p.x - (spec.distance or REACH), p.y, p.z), velocity = Vec3f(SPEED, 0, 0),
        lifetime = 30 * STEP, guidance = spec.guidance, targetEntity = spec.guidance and target.entity or nil,
        shieldMultiplier = spec.shieldMultiplier, hullMultiplier = spec.hullMultiplier,
    })
    battery.projectiles[#battery.projectiles + 1] = record
    ProjectileSystem:launch(battery, record)
end

---A beam of `amount` a second for a second, from `battery`'s ship.
function DamageTest:beam(battery, body, target, amount)
    self.world:update(STEP)
    ContactIndex:invalidate()
    ProjectileSystem:refreshContacts(STEP)
    local effect = setmetatable({ tickInterval = TICK, duration = TICK * TICKS },
        { __index = BeamRegistry:get(Enums.Weapon.Beam.Laser) })
    battery:spawnBeam({ entity = battery.ship, body = body, mountId = "mount" },
        { position = target.position, fireDirection = Vec3f(1, 0, 0) },
        { effect = effect, damagePerSecond = amount, range = 2 * REACH }, 1)
    for _ = 1, TICKS do BeamSystem:update(battery, TICK) end
    self:check(#battery.beams == 0, "a beam ends with its duration")
end

local SPARK = { color = { 1, 1, 1 }, intensity = 1, radius = 1, duration = 0.1 }

---Each deals `amount` to the target from outside its shield, and returns the battery that did, if one did.
---@type { name: string, deal: fun(test: DamageTest, target: table, amount: number, shooter: Entity, body: RigidBody): table|nil }[]
local WAYS = {
    { name = "a bolt", deal = function(test, target, amount, shooter)
        local battery = test:battery(shooter, target)
        test:shoot(battery, target, amount)
        test:fly(battery)
        return battery
    end },
    { name = "a missile", deal = function(test, target, amount, shooter)
        local battery = test:battery(shooter, target)
        local guidance = ProjectileRegistry:get(Enums.Weapon.Projectile.SwarmMissile).guidance
        test:shoot(battery, target, amount, { guidance = guidance })
        test:fly(battery)
        return battery
    end },
    { name = "a beam", deal = function(test, target, amount, shooter, body)
        local battery = test:battery(shooter, target)
        test:beam(battery, body, target, amount)
        return battery
    end },
    { name = "a free beam", deal = function(test, target, amount, shooter, body)
        local battery = test:battery(shooter, target)
        battery.manualAim = {}
        test:beam(battery, body, target, amount)
        return battery
    end },
    { name = "debris", deal = function(_, target, amount)
        DebrisImpact.strike(target.entity, amount, target.position, SPARK)
    end },
    { name = "a star's heat", deal = function(_, target, amount)
        StarHeatSystem:burn(target.entity, amount)
    end },
    { name = "a virtual ship", deal = function(_, target, amount, shooter)
        local combat = shooter:get(Factions.CombatAgent) or shooter:add(Factions.CombatAgent(Enums.CombatTask.Patrol, {}))
        combat.target = target.entity.id
        local dormant = PresenceComponents.Dormant()
        dormant.luck, dormant.kindDef = 1, { virtualDps = amount }
        DormantShipSystem:fight(shooter, dormant, 1)
    end },
}

---What `target` has left: its shield (0 without one) and its hull.
local function left(target)
    return target.defense and target.defense:getCurrentShield() or 0, target.health:getCurrentHealth()
end

local function near(a, b)
    return math.abs(a - b) <= TOLERANCE
end

-- The checks -------------------------------------------------------------------------------------------------

-- { shield, hull, damage, shield left, hull left }: nothing, some of the shield, all of it, past it, to the
-- last of the hull but one, to exactly zero, and far past it. A shield of false: the ship has none.
local CASES = {
    { 100, 200, 0, 100, 200 },
    { 100, 200, 40, 60, 200 },
    { 100, 200, 100, 0, 200 },
    { 100, 200, 130, 0, 170 },
    { 100, 200, 299, 0, 1 },
    { 100, 200, 300, 0, 0 },
    { 100, 200, 1e9, 0, 0 },
    { 0, 200, 50, 0, 150 },
    { false, 200, 50, 0, 150 },
    { false, 200, 200, 0, 0 },
}

---Every way leaves the same shield and hull, tells of a destruction once, and leaves a destroyed hull be.
function DamageTest:checkWays()
    for _, way in ipairs(WAYS) do
        for _, case in ipairs(CASES) do
            local target = self:target(case[1] or nil, case[2])
            local shooter, body = self:attacker(target)
            local reports, deaths = 0, 0
            local unsubscribe = DamageEvents:subscribe(function(victim)
                if victim ~= target.entity then return end
                reports = reports + 1
                if target.health:isDestroyed() then deaths = deaths + 1 end
            end)
            local what = string.format("%s of %g on a shield of %s and a hull of %g", way.name, case[3],
                tostring(case[1]), case[2])
            local battery = way.deal(self, target, case[3], shooter, body)
            local shield, hull = left(target)
            self:check(near(shield, case[4]) and near(hull, case[5]), "%s leaves %g and %g (not %g and %g)", what,
                case[4], case[5], shield, hull)
            local destroyed = case[5] == 0
            self:check(target.health:isDestroyed() == destroyed, "%s: destroyed is %s", what, tostring(not destroyed))
            self:check(deaths == (destroyed and 1 or 0), "%s is told %d times as a kill", what, deaths)
            self:check(not battery or battery.kills == (destroyed and 1 or 0), "%s: its battery hears of %d kills", what,
                battery and battery.kills or 0)
            if hull < case[2] then self:check(reports > 0, "%s is told", what) end
            if destroyed then
                local before = reports
                local again = way.deal(self, target, 10, shooter, body)
                self:check(target.health:getCurrentHealth() == 0 and reports == before and (not again or again.kills == 0),
                    "%s: a second hit on the wreck is no hit", what)
            end
            unsubscribe()
            self:reset()
        end
    end
end

---A hit in two parts does what it does in one.
function DamageTest:checkParts()
    for _, way in ipairs(WAYS) do
        local target = self:target(100, 200)
        local shooter, body = self:attacker(target)
        way.deal(self, target, 80, shooter, body)
        way.deal(self, target, 50, shooter, body)
        local shield, hull = left(target)
        self:check(near(shield, 0) and near(hull, 170), "%s of 80 and then 50 leaves 0 and 170 (not %g and %g)",
            way.name, shield, hull)
        self:reset()
    end
end

---The recharge: held off by a hit for its delay (four seconds), then at its rate, up to its size.
function DamageTest:checkRecharge()
    local function wait(seconds)
        ShieldSystem:onPreSim({ deltaTime = function() return seconds end })
    end
    for _, way in ipairs(WAYS) do
        local target = self:target(100, 200)
        target.defense:setShieldRegen(10)
        local shooter, body = self:attacker(target)
        way.deal(self, target, 60, shooter, body)
        wait(3.5)
        self:check(near(left(target), 40), "%s holds the recharge off (%g)", way.name, (left(target)))
        way.deal(self, target, 10, shooter, body)
        wait(3.5)
        self:check(near(left(target), 30), "a second hit by %s holds it off anew (%g)", way.name, (left(target)))
        wait(0.5)
        wait(1)
        self:check(near(left(target), 45), "it recharges at its rate after %s (%g)", way.name, (left(target)))
        wait(100)
        self:check(near(left(target), 100), "it recharges to its size after %s (%g)", way.name, (left(target)))
        local _, hull = left(target)
        self:check(hull == 200, "a recharge leaves the hull be (%g)", hull)
        self:reset()
    end
end

---A shot's multipliers: what the shield takes is by the one, what the hull takes by the other.
function DamageTest:checkMultipliers()
    -- { damage, shield multiplier, hull multiplier, shield left, hull left } on a shield of 100, a hull of 200.
    for _, case in ipairs({
        { 20, 2, 0.5, 60, 200 },
        { 50, 2, 0.5, 0, 200 },
        { 90, 2, 0.5, 0, 180 },
        { 100, 0.5, 2, 50, 200 },
        { 210, 0.5, 2, 0, 180 },
    }) do
        local target = self:target(100, 200)
        local battery = self:battery(self:attacker(target), target)
        self:shoot(battery, target, case[1], { shieldMultiplier = case[2], hullMultiplier = case[3] })
        self:fly(battery)
        local shield, hull = left(target)
        self:check(near(shield, case[4]) and near(hull, case[5]),
            "a shot of %g, %g to shields and %g to hulls, leaves %g and %g (not %g and %g)", case[1], case[2], case[3],
            case[4], case[5], shield, hull)
        self:reset()
    end
end

---What a shot passes: its own ship, a ship destroyed before, and a shield it was fired inside of.
function DamageTest:checkPasses()
    local target = self:target(100, 200)
    local battery = self:battery(self:attacker(target), target)
    self:shoot(battery, target, 50, { sourceShip = target.entity })
    self:fly(battery)
    local shield, hull = left(target)
    self:check(shield == 100 and hull == 200, "a shot passes the ship that fired it (%g, %g)", shield, hull)
    self:reset()

    -- Two shots at once that would each destroy the target: the first does, the second flies on to the
    -- ship behind it.
    target = self:target(nil, 50)
    local behind = self:ship(Position(target.position.x + 6 * RADIUS, target.position.y, target.position.z), self.defender)
    local behindHealth = behind:add(CoreComponents.Health(200))
    battery = self:battery(self:attacker(target), target)
    self:shoot(battery, target, 60)
    self:shoot(battery, target, 60)
    self:fly(battery)
    self:check(target.health:isDestroyed() and battery.kills == 1, "two shots destroy a ship once (%d)", battery.kills)
    self:check(near(behindHealth:getCurrentHealth(), 140), "the shot the wreck didn't stop hits the ship behind (%g)",
        behindHealth:getCurrentHealth())
    self:reset()

    -- From between the hull and the shield's bubble, the shield doesn't stop it: a bolt, then a beam.
    target = self:target(100, 200)
    local reach = ShieldSystem:bubbleReach(target.entity, Vec3f(1, 0, 0))
    self:check(reach ~= nil and reach > 1.2 * RADIUS, "the shield's bubble is round the hull (%s)", tostring(reach))
    local inside = reach and (reach + RADIUS) / 2 or RADIUS
    local shooter, body = self:ship(Position(target.position.x - inside, target.position.y, target.position.z), self.raider)
    body:setScale(0.01 * RADIUS)
    battery = self:battery(shooter, target)
    self:shoot(battery, target, 30, { distance = inside })
    self:fly(battery)
    shield, hull = left(target)
    self:check(shield == 100 and near(hull, 170), "a bolt from inside the shield hits the hull (%g, %g)", shield, hull)
    self:beam(battery, body, target, 30)
    shield, hull = left(target)
    self:check(shield == 100 and near(hull, 140), "a beam from inside the shield hits the hull (%g, %g)", shield, hull)
    self:reset()
end

---A virtual ship holds its fire at a target out of its range, unarmed, or not its enemy's.
function DamageTest:checkVirtualFire()
    local virtual = WAYS[#WAYS]
    local function hits(change)
        local target = self:target(nil, 200)
        local shooter, body = self:attacker(target)
        if change then change(target, shooter, body) end
        virtual.deal(self, target, 50, shooter, body)
        local _, hull = left(target)
        self:reset()
        return hull < 200
    end
    self:check(hits(), "a virtual ship hits its target")
    self:check(not hits(function(target)
        target.body:setPos(Position(2 * DormantShipSystem.fightRange, target.position.y, 0))
    end), "not one out of its range")
    self:check(not hits(function(target) target.entity:remove(Constructs.WeaponControl) end), "not an unarmed one")
    self:check(not hits(function(_, shooter)
        shooter:get(Economy.Ownership):setOwner(self.defender.faction.id)
    end), "not one of its own side")
end

function DamageTest:onInit()
    self.passed, self.failed, self.row = 0, 0, 0
    self.ships = {}
    local tuning = Config.game.physics
    self.world = Physics.Create()
    self.world:setLengthUnit(tuning.lengthUnit)
    self.world:setContactNaturalFrequency(tuning.contactNaturalFrequency)
    self.defender = { name = "defender",
        faction = FactionManager:create({ type = Enums.FactionType.Corporation, name = "Defenders", seed = 1 }) }
    self.raider = { name = "raider",
        faction = FactionManager:create({ type = Enums.FactionType.Marauders, name = "Raiders", seed = 2 }) }
    -- A virtual ship's damage varies from one decision to the next; here it is its rate.
    local spread = DormantShipSystem.burstSpread
    DormantShipSystem.burstSpread = 0

    self:checkWays()
    self:checkParts()
    self:checkRecharge()
    self:checkMultipliers()
    self:checkPasses()
    self:checkVirtualFire()

    DormantShipSystem.burstSpread = spread
    Log.Info("DamageTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return DamageTest
