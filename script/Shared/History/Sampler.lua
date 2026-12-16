local MarketProcess = require("Shared.History.Civ.MarketProcess")

-- Design: doc/script/history.md ("Long runs")

---Watches a history's economy over the years (`CivModel`): every `everyYears` it writes what the galaxy
---is as rows of `time,kind,name,key,value`, the same table `EconomySampler` writes for one system in
---detail, with the year as its time, so the same tools read both (`tools/economy`). The kinds:
---
--- - `good`: each good over the settled systems: its `price` (mean, against its base), the share of
---   them where it is at its dearest (`dear`) or cheapest (`cheap`), what they hold (`stock`), make
---   (`made`) and use (`used`) a year;
--- - `total`: the galaxy's systems, stations, people, ships, credits and treasuries, how well its
---   systems are fed, its wars, and how evenly all that is spread;
--- - `faction`: each living faction's systems, stations, ships, treasury and era;
--- - `watched`: one system's stations, people, credits and prosperity, when `watch` names one;
--- - `events`: how many events of each kind the years since the last sample had.
---
---It only reads the model, and draws no random number: a history is the same with and without it
---(`digest` tells whether two are).
---@class HistorySampler
---@overload fun(self: HistorySampler, options: table): HistorySampler class internal
---@overload fun(options: { path: string, everyYears: number|nil }): HistorySampler class external
local HistorySampler = Class("HistorySampler", function(self, options)
    self.everyYears = options.everyYears or 10
    self.nextYear = 0
    -- The last event counted.
    self.eventsSeen = 0
    ---@type integer|nil The system whose own rows are written
    self.watch = nil
    -- Until this year every year is sampled.
    self.closeUntil = 0
    self.file = assert(io.open(options.path, "w"))
    self.file:write("time,kind,name,key,value\n")
end)

---How unevenly something is spread: 0 when all have the same, near 1 when one has it all.
---@param values number[] None below 0; sorted in place
---@return number gini
function HistorySampler.gini(values)
    table.sort(values)
    local n, sum, weighted = #values, 0, 0
    for i, v in ipairs(values) do sum, weighted = sum + v, weighted + i * v end
    if n == 0 or sum <= 0 then return 0 end
    return 2 * weighted / (n * sum) - (n + 1) / n
end

---@param model CivModel
---@param kind string
---@param name string
---@param key string
---@param value number
function HistorySampler:row(model, kind, name, key, value)
    self.file:write(string.format("%g,%s,%s,%s,%.6g\n", model.year, kind, (name:gsub("[,\"\n]", " ")), key, value))
end

---Takes a sample when one is due.
---@param model CivModel
function HistorySampler:update(model)
    if model.year < self.nextYear then return end
    self.nextYear = model.year < self.closeUntil and model.year + 1
        or (math.floor(model.year / self.everyYears) + 1) * self.everyYears
    self:sample(model)
end

---Writes a system's own rows from now on, and samples every year until `year`, this one first.
---@param system integer
---@param year number
function HistorySampler:watchClosely(system, year)
    self.watch, self.closeUntil, self.nextYear = system, year, 0
end

---Takes a sample now.
---@param model CivModel
function HistorySampler:sample(model)
    self:sampleGoods(model)
    self:sampleGalaxy(model)
    local counts, kinds = {}, {}
    for i = self.eventsSeen + 1, #model.events do
        local kind = model.events[i].kind
        if not counts[kind] then kinds[#kinds + 1] = kind end
        counts[kind] = (counts[kind] or 0) + 1
    end
    self.eventsSeen = #model.events
    table.sort(kinds)
    for _, kind in ipairs(kinds) do self:row(model, "events", "galaxy", kind, counts[kind]) end
    if self.watch then
        local s = model.systems[self.watch]
        local name = s.name or ("system " .. s.id)
        self:row(model, "watched", name, "stations", s.stations)
        self:row(model, "watched", name, "people", s.pop)
        self:row(model, "watched", name, "credits", s.credits)
        self:row(model, "watched", name, "owner", s.owner or 0)
        self:row(model, "watched", name, "prosperity", model.market and model.market.prosperity[s.id] or 1)
    end
end

---@param model CivModel
function HistorySampler:sampleGoods(model)
    local m = model.market
    if not m then return end
    local goods = MarketProcess.Goods
    for g, good in ipairs(goods) do
        local n, price, dear, cheap, stock, made, used = 0, 0, 0, 0, 0, 0, 0
        for id, s in ipairs(model.systems) do
            -- Where nobody lives there is a price but no market.
            if s.stations > 0 and id <= m.systems then
                local i = (id - 1) * #goods + g
                local p = m.price[i] / good.base
                n, price, stock = n + 1, price + p, stock + m.stock[i]
                made, used = made + m.made[i], used + m.used[i]
                if p >= MarketProcess.PriceMax then dear = dear + 1 end
                if p <= MarketProcess.PriceMin then cheap = cheap + 1 end
            end
        end
        n = math.max(n, 1)
        self:row(model, "good", good.name, "price", price / n)
        self:row(model, "good", good.name, "dear", dear / n)
        self:row(model, "good", good.name, "cheap", cheap / n)
        self:row(model, "good", good.name, "stock", stock)
        self:row(model, "good", good.name, "made", made)
        self:row(model, "good", good.name, "used", used)
    end
end

---@param model CivModel
function HistorySampler:sampleGalaxy(model)
    local function total(key, value) self:row(model, "total", "galaxy", key, value) end
    -- Counted here, not asked of `territory`: that keeps what it finds, and a sampler leaves no trace.
    local alive, owned = {}, {}
    for _, f in ipairs(model.factions) do if f.alive then alive[#alive + 1] = f end end
    local systems, stations, people, credits, strandedCredits = 0, 0, 0, 0, 0
    local contested, fed, lean, wealth = 0, 0, 0, {}
    local stationsOf = {}
    for _, s in ipairs(model.systems) do
        stations, people, credits = stations + s.stations, people + s.pop, credits + s.credits
        if s.stations > 0 then
            systems = systems + 1
            wealth[#wealth + 1] = s.credits
            local prosperity = model.market and model.market.prosperity[s.id] or 1
            fed = fed + prosperity
            if prosperity < 0.5 then lean = lean + 1 end
        else
            strandedCredits = strandedCredits + s.credits
        end
        if s.contested then contested = contested + 1 end
        if s.owner then owned[s.owner] = (owned[s.owner] or 0) + 1 end
        for _, h in ipairs(s.holdings) do stationsOf[h.faction] = (stationsOf[h.faction] or 0) + h.stations end
    end
    local ships, treasuries, held, most, treasury = 0, 0, 0, 0, {}
    for _, f in ipairs(alive) do
        ships, treasuries = ships + f.fleet, treasuries + f.treasury
        treasury[#treasury + 1] = math.max(0, f.treasury)
        local mine = stationsOf[f.id] or 0
        held, most = held + mine, math.max(most, mine)
        local name = string.format("%s #%d", f.name, f.id)
        self:row(model, "faction", name, "systems", owned[f.id] or 0)
        self:row(model, "faction", name, "stations", mine)
        self:row(model, "faction", name, "ships", f.fleet)
        self:row(model, "faction", name, "treasury", f.treasury)
        self:row(model, "faction", name, "era", f.era)
    end
    local wars = 0
    for _ in pairs(model.activeWars) do wars = wars + 1 end
    total("systems", #model.systems)
    total("settled", systems)
    total("stations", stations)
    total("people", people)
    total("ships", ships)
    total("credits", credits)
    total("strandedCredits", strandedCredits)
    total("treasuries", treasuries)
    total("factions", #alive)
    total("wars", wars)
    total("contested", contested)
    total("prosperity", systems > 0 and fed / systems or 1)
    total("lean", systems > 0 and lean / systems or 0)
    total("largestShare", held > 0 and most / held or 0)
    total("creditsGini", HistorySampler.gini(wealth))
    total("treasuryGini", HistorySampler.gini(treasury))
end

function HistorySampler:finish()
    self.file:close()
end

---A number that tells two histories apart: the same for two models that came out the same to the last
---bit in their systems, markets, factions and events.
---@param model CivModel
---@return string
function HistorySampler.digest(model)
    local a, b = 1, 0
    local function add(value)
        local text = type(value) == "number" and string.format("%.17g", value) or tostring(value)
        for i = 1, #text do
            a = (a * 33 + text:byte(i)) % 4294967291
            b = (b + a) % 4294967291
        end
    end
    for _, s in ipairs(model.systems) do
        add(s.owner) add(s.stations) add(s.pop) add(s.credits) add(s.contested)
        for _, h in ipairs(s.holdings) do add(h.faction) add(h.stations) add(h.pop) add(h.fleet) end
    end
    local m = model.market
    if m then
        for i = 1, #m.price do add(m.stock[i]) add(m.price[i]) add(m.made[i]) add(m.used[i]) end
        for i = 1, #m.prosperity do add(m.prosperity[i]) end
    end
    for _, f in ipairs(model.factions) do
        add(f.alive) add(f.treasury) add(f.fleet) add(f.research) add(f.era) add(f.ruler) add(f.liege)
    end
    for _, e in ipairs(model.events) do add(e.year) add(e.kind) add(e.place) add(e.outcome) add(e.magnitude) end
    return string.format("%08x%08x", a, b)
end

return HistorySampler
