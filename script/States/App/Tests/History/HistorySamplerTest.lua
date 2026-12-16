-- Checks what a long run of the history model logs (`Shared/History/Sampler`): the same seed gives the
-- same history with and without it, to the last bit; a shock that only watches changes nothing, one
-- that is applied does; every row has its five fields; and the shares and sums it writes are the
-- model's own. Logs each failed check and ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe History/HistorySamplerTest
local Application = require("States.Application")
local History = require("Shared.History")
local HistorySampler = require("Shared.History.Sampler")
local Shocks = require("Shared.History.Shocks")

---@class HistorySamplerTest: Application
local HistorySamplerTest = Subclass("HistorySamplerTest", Application)

local YEARS, SYSTEMS, SHOCK_YEAR = 600, 60, 400

function HistorySamplerTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("HistorySamplerTest: " .. what .. " failed", ...)
    end
end

---@param seed integer
---@param onStep (fun(model: CivModel))|nil
---@return string digest, CivModel model
local function run(seed, onStep)
    local model = History.runOnGalaxy(nil, seed, YEARS, { systems = SYSTEMS, onStep = onStep })
    return HistorySampler.digest(model), model
end

function HistorySamplerTest:onInit()
    self.passed, self.failed = 0, 0
    self:check(HistorySampler.gini({ 5, 5, 5, 5 }) == 0, "an even spread has no inequality")
    self:check(HistorySampler.gini({ 0, 0, 0, 8 }) == 0.75, "one of four that has it all is as uneven as four can be")

    local path = os.tmpname()
    for seed = 1, 3 do
        local plain = run(seed)
        local sampler = HistorySampler({ path = path, everyYears = 7 })
        local sampled, model = run(seed, function(m) sampler:update(m) end)
        sampler:sample(model)
        sampler:finish()
        self:check(plain == sampled, "seed %d is the same history when it is logged (%s, %s)", seed, plain, sampled)
        local last, rows, bad = {}, 0, 0
        for line in io.lines(path) do
            rows = rows + 1
            local _, commas = line:gsub(",", "")
            if commas ~= 4 then bad = bad + 1 end
            local kind, _, key, value = line:match("^[%d.]+,([^,]*),([^,]*),([^,]*),(.+)$")
            if kind == "total" then last[key] = tonumber(value) end
        end
        self:check(rows > 1000 and bad == 0, "every row has five fields (%d of %d have not)", bad, rows)
        local stations, credits = 0, 0
        for _, s in ipairs(model.systems) do stations, credits = stations + s.stations, credits + s.credits end
        self:check(math.abs(last.stations - stations) < 1e-4 * stations, "the stations are the model's (%s, %s)", last.stations, stations)
        self:check(math.abs(last.credits - credits) < 1e-4 * credits, "the credits are the model's (%s, %s)", last.credits, credits)
        self:check(last.largestShare > 0 and last.largestShare <= 1, "the largest faction's share is one (%s)", last.largestShare)

        for name, shock in pairs(Shocks) do
            local function shocked(dry)
                local hit
                return run(seed, function(m)
                    if m.year ~= SHOCK_YEAR then return end
                    hit = shock.pick(m)
                    if hit and not dry then shock.apply(m, hit) end
                end), hit
            end
            local watched, target = shocked(true)
            self:check(watched == plain, "seed %d: picking what %s hits changes nothing", seed, name)
            self:check(not target or shocked(false) ~= plain, "seed %d: %s changes the history", seed, name)
        end
    end
    os.remove(path)

    Log.Info("HistorySamplerTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return HistorySamplerTest
