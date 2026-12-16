local MarketProcess = require("Shared.History.Civ.MarketProcess")

-- Design: doc/script/history.md ("Long runs")

---What a test run does to a galaxy at a set year, to see how its economy takes it (`Testbeds/Chronicle`,
---`LTHEORY_CHRONICLE_SHOCK`). Each shock picks its target from the model as it is, the same in two runs
---of a seed up to that year, and draws no random number. No game runs them.
---@class HistoryShock
---@field pick fun(model: CivModel): table|nil What it will hit: `system` (the one to watch) and `text`; nil when nothing suits
---@field apply fun(model: CivModel, target: table)

---The stations a faction holds, by its id.
---@param model CivModel
---@return table<integer, number>
local function stationsByFaction(model)
    local stations = {}
    for _, s in ipairs(model.systems) do
        for _, h in ipairs(s.holdings) do stations[h.faction] = (stations[h.faction] or 0) + h.stations end
    end
    return stations
end

---@type table<string, HistoryShock>
return {
    -- The system that makes the most metals loses all its stations but one a holder.
    industry = {
        pick = function(model)
            local goods, metals = MarketProcess.Goods, nil
            for g, good in ipairs(goods) do if good.name == "metals" then metals = g end end
            local best, most = nil, 0
            for id, s in ipairs(model.systems) do
                local made = model.market and model.market.made[(id - 1) * #goods + metals] or 0
                if #s.holdings > 0 and made > most then best, most = s, made end
            end
            return best and { system = best.id, text = string.format("%s loses its %.1f stations, which made %.0f metals a year",
                best.name or ("system " .. best.id), best.stations, most) }
        end,
        apply = function(model, target)
            local s = model.systems[target.system]
            for _, h in ipairs(s.holdings) do h.stations = math.min(h.stations, 1) end
            s.freeStations = 0
            model:tally(s)
        end,
    },
    -- The largest faction and the largest it borders, neither sworn to the other, go to war.
    war = {
        pick = function(model)
            local stations = stationsByFaction(model)
            local first
            for _, f in ipairs(model.factions) do
                if f.alive and (not first or (stations[f.id] or 0) > (stations[first.id] or 0)) then first = f end
            end
            local second, front
            for _, s in ipairs(model.systems) do
                for _, id in ipairs(s.links) do
                    local o = model.systems[id]
                    local f = o.owner and model.factions[o.owner]
                    if first and s.owner == first.id and f and f.alive and f ~= first and f.liege ~= first.id
                        and first.liege ~= f.id and not model:atWar(first.id, f.id)
                        and (not second or (stations[f.id] or 0) > (stations[second.id] or 0)) then
                        second, front = f, o
                    end
                end
            end
            return second and { system = front.id, first = first.id, second = second.id,
                text = string.format("%s (%.0f stations) goes to war with %s (%.0f)", first.name, stations[first.id] or 0,
                    second.name, stations[second.id] or 0) }
        end,
        apply = function(model, target)
            -- `DiplomacyProcess` declares it on its next step, as it does any war.
            local r = model:relation(target.first, target.second)
            r.tension, r.treaty = 1000, -math.huge
        end,
    },
}
