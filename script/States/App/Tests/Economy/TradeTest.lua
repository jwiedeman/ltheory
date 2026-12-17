-- Checks that a market neither makes nor loses credits or goods (doc/script/economy.md): what an order
-- holds comes out of its issuer's account or hold, and is traded or comes back, once.
-- - A trade is at the middle of the two prices: the seller is paid it, the buyer gets the difference to its
--   bid back, and the market tax goes from both to the station.
-- - An order that is cancelled, expires or loses its issuer gives back what is left of it, once.
-- - Nobody trades more than they can pay for, hold or have, nor with themselves.
-- - Through hundreds of random orders, trades, cancellations and expiries the totals never change.
-- - The player's orders (`PlayerTrade`) keep to the same.
-- Logs each failed check and ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe Economy/TradeTest
local Application = require("States.Application")
local Entity = require("Core.ECS.Entity")
local Registry = require("Core.ECS.Registry")
local Economy = require("Modules.Economy.Components")
local CoreEntities = require("Modules.Core.Entities")
local AccountManager = require("Modules.Economy.Managers.AccountManager")
local InventoryManager = require("Modules.Economy.Managers.InventoryManager")
local MarketplaceSystem = require("Modules.Economy.Systems.MarketplaceSystem")
local PlayerManager = require("Modules.Player.Managers.PlayerManager")
local PlayerTrade = require("Modules.Player.Managers.PlayerTrade")
local Items = require("Shared.Registries.Items")
require("Shared.Definitions.ItemDefs")

---@class EconomyTradeTest: Application
local TradeTest = Subclass("EconomyTradeTest", Application)

local IRON, COPPER = Items.RefinedMaterials.Iron.id, Items.RefinedMaterials.Copper.id
local IRON_MASS = Items.RefinedMaterials.Iron.mass
local RANDOM_STEPS = 600

function TradeTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("EconomyTradeTest: FAILED: " .. what, ...)
    end
end

-- The traders ------------------------------------------------------------------------------------------

---A market at a station with an account of its own, taking `tax` percent (twice that from a trader of no
---faction, which everyone here is).
local function newMarket(tax)
    local market = Entity.Create("Market", Economy.Inventory(1e9), Economy.Marketplace(), Economy.PlayerBankAccount(0))
    market:get(Economy.Marketplace):setTax(tax)
    return market
end

---A ship with a hold for `room` units of iron that pays from its captain's account.
---@return Entity ship, Entity captain
local function newShip(name, credits, room)
    local captain = CoreEntities.Player(name .. "'s captain", true)
    captain:get(Economy.PlayerBankAccount):setAccountBalance(credits)
    return Entity.Create(name, Economy.Inventory(room * IRON_MASS), Economy.Ownership(captain.id)), captain
end

local function credits(who)
    return AccountManager:balanceOf(who)
end

local function goods(who, item)
    return InventoryManager:count(who:get(Economy.Inventory), item or IRON)
end

local function give(who, count, item)
    assert(InventoryManager:add(who:get(Economy.Inventory), item or IRON, count))
end

---Lets the market's clock run, so every market is updated at least once more.
local function wait(seconds)
    MarketplaceSystem:update(seconds)
    MarketplaceSystem:update(10)
    MarketplaceSystem:update(10)
end

local function match(market, item)
    MarketplaceSystem:matchItem(market:get(Economy.Marketplace), item or IRON)
end

-- The checks ---------------------------------------------------------------------------------------------

function TradeTest:checkTrade()
    local market = newMarket(5)
    local buyer = newShip("Buyer", 1000, 100)
    local seller = newShip("Seller", 1000, 100)
    give(seller, 6)

    local bid = MarketplaceSystem:postBid(market, buyer, IRON, 10, 20)
    self:check(bid ~= nil and credits(buyer) == 800 and MarketplaceSystem:creditsHeldBy(market, buyer) == 200,
        "a bid holds its credits (%d left)", credits(buyer))
    local ask = MarketplaceSystem:postAsk(market, seller, IRON, 6, 15)
    self:check(ask ~= nil and goods(seller) == 0 and MarketplaceSystem:goodsHeldBy(market, seller, IRON) == 6,
        "an ask holds its goods (%d left)", goods(seller))
    match(market)
    -- Six units at 17, the middle of 20 and 15; ten percent of 102 is 10 whole credits, from each.
    self:check(goods(buyer) == 6 and goods(seller) == 0, "the goods change hands (%d, %d)", goods(buyer), goods(seller))
    self:check(credits(seller) == 1000 + 102 - 10, "the seller gets the price less the tax (%d)", credits(seller))
    self:check(credits(buyer) == 800 + 18 - 10, "the buyer gets the change back, and pays the tax (%d)", credits(buyer))
    self:check(credits(market) == 20, "the station gets both taxes (%d)", credits(market))
    self:check(not Registry:hasEntity(ask), "an order filled is gone")
    self:check(MarketplaceSystem:creditsHeldBy(market, buyer) == 80, "the bid holds what its other units cost (%d)",
        MarketplaceSystem:creditsHeldBy(market, buyer))

    self:check(not MarketplaceSystem:cancelOrder(newMarket(0), bid) and Registry:hasEntity(bid),
        "another market can't cancel it")
    self:check(MarketplaceSystem:cancelOrder(market, bid), "what is left of an order can be cancelled")
    self:check(credits(buyer) == 888, "its credits come back (%d)", credits(buyer))
    self:check(not MarketplaceSystem:cancelOrder(market, bid) and credits(buyer) == 888, "once (%d)", credits(buyer))

    -- The station trading at its own market pays no tax.
    give(market, 2)
    MarketplaceSystem:postAsk(market, market, IRON, 2, 10)
    local bought, spent = MarketplaceSystem:buyNow(market, buyer, IRON, 2, 10)
    self:check(bought == 2 and spent == 22 and credits(market) == 42, "only the visitor pays the tax (%d for %d, %d)",
        bought, spent, credits(market))
end

---Orders that can't be posted or traded leave everything where it was.
function TradeTest:checkLimits()
    local market = newMarket(0)
    local poor = newShip("Poor", 99, 100)
    local rich = newShip("Rich", 10000, 3)
    local seller = newShip("Seller", 0, 20)
    give(seller, 20)

    self:check(MarketplaceSystem:postBid(market, poor, IRON, 10, 10) == nil and credits(poor) == 99,
        "nobody bids what they can't pay")
    self:check(MarketplaceSystem:postAsk(market, seller, IRON, 21, 10) == nil and goods(seller) == 20,
        "nobody asks for what they don't hold")
    self:check(MarketplaceSystem:postBid(market, poor, IRON, 0, 10) == nil
        and MarketplaceSystem:postAsk(market, seller, IRON, -5, 10) == nil and goods(seller) == 20,
        "an order is for something")

    local ask = MarketplaceSystem:postAsk(market, seller, IRON, 20, 10)
    self:check(not InventoryManager:add(seller:get(Economy.Inventory), IRON, 1), "an ask's goods keep their room")
    local bought, spent = MarketplaceSystem:buyNow(market, poor, IRON, 50, 10)
    self:check(bought == 9 and spent == 90 and credits(poor) == 9, "a buyer buys what it can pay for (%d)", bought)
    bought = MarketplaceSystem:buyNow(market, rich, IRON, 50, 10)
    self:check(bought == 3 and goods(rich) == 3 and credits(rich) == 9970, "and has room for (%d)", bought)
    local bid = MarketplaceSystem:postBid(market, rich, IRON, 5, 10)
    match(market)
    self:check(goods(rich) == 3 and MarketplaceSystem:creditsHeldBy(market, rich) == 50, "a full hold's bid waits")
    MarketplaceSystem:cancelOrder(market, bid)
    self:check(MarketplaceSystem:goodsHeldBy(market, seller, IRON) == 8 and credits(seller) == 120,
        "the seller is paid for what it sold (%d)", credits(seller))

    -- The same issuer's bid and ask, and prices that don't meet.
    seller = newShip("Trader", 1000, 10)
    give(seller, 4)
    market = newMarket(0)
    ask = MarketplaceSystem:postAsk(market, seller, IRON, 4, 10)
    MarketplaceSystem:postBid(market, seller, IRON, 4, 12)
    MarketplaceSystem:postBid(market, rich, IRON, 4, 9)
    match(market)
    self:check(Registry:hasEntity(ask) and MarketplaceSystem:goodsHeldBy(market, seller, IRON) == 4
        and goods(rich) == 3, "nobody trades with themselves, nor for less than is asked")
    MarketplaceSystem:cancelOrdersOf(market, seller)
    self:check(goods(seller) == 4 and credits(seller) == 1000, "all an issuer's orders come back (%d, %d)",
        goods(seller), credits(seller))
    self:check(MarketplaceSystem:creditsHeldBy(market, rich) == 36, "and nobody else's")
end

---Orders that end by themselves.
function TradeTest:checkEnds()
    local market = newMarket(0)
    local buyer, captain = newShip("Buyer", 500, 100)
    local seller = newShip("Seller", 0, 10)
    give(seller, 10)
    local bid = MarketplaceSystem:postBid(market, buyer, IRON, 5, 20, 60)
    local ask = MarketplaceSystem:postAsk(market, seller, IRON, 10, 30, 60)
    local bidStatus, askStatus = bid:get(Economy.OrderStatus), ask:get(Economy.OrderStatus)
    wait(5)
    self:check(Registry:hasEntity(bid) and Registry:hasEntity(ask), "an order waits out its time")
    wait(60)
    self:check(not Registry:hasEntity(bid) and not Registry:hasEntity(ask)
        and bidStatus:getStatus() == Enums.OrderStatus.Expired and askStatus:getStatus() == Enums.OrderStatus.Expired,
        "and expires")
    self:check(credits(buyer) == 500 and goods(seller) == 10, "what it held comes back (%d, %d)", credits(buyer),
        goods(seller))
    wait(60)
    self:check(credits(buyer) == 500 and goods(seller) == 10, "once (%d, %d)", credits(buyer), goods(seller))

    -- Ships lost with open orders: the captain gets the credits back, and nobody buys a lost ship's goods.
    MarketplaceSystem:postBid(market, buyer, IRON, 5, 20)
    ask = MarketplaceSystem:postAsk(market, seller, IRON, 10, 30)
    self:check(credits(captain) == 400, "a ship bids out of its captain's account (%d)", credits(captain))
    Registry:destroyEntity(buyer)
    Registry:destroyEntity(seller)
    local other, otherCaptain = newShip("Other", 1000, 100)
    local bought = MarketplaceSystem:buyNow(market, other, IRON, 10, 30)
    self:check(bought == 0 and credits(otherCaptain) == 1000, "a lost ship's ask sells nothing (%d)", bought)
    wait(1)
    self:check(credits(captain) == 500, "a lost ship's bid goes back to its captain (%d)", credits(captain))
    self:check(not Registry:hasEntity(ask) and #market:get(Economy.Marketplace):getBids() == 0, "its orders are gone")
    wait(1)
    self:check(credits(captain) == 500, "once (%d)", credits(captain))
end

---Random orders of six ships and the station in two items at one market: after every step the credits and
---goods, with what the orders hold, add up to what there was.
function TradeTest:checkTotals()
    local market = newMarket(3)
    local traders = { market }
    market:get(Economy.PlayerBankAccount):setAccountBalance(5000)
    for i = 1, 6 do
        local ship = newShip("Trader " .. i, 400 * i, 10 * i)
        traders[#traders + 1] = ship
        give(ship, 4 * i)
        give(ship, 2 * i, COPPER)
    end
    give(market, 50)
    give(market, 50, COPPER)

    local function totals()
        local money, iron, copper = 0, 0, 0
        for _, trader in ipairs(traders) do
            money = money + credits(trader) + MarketplaceSystem:creditsHeldBy(market, trader)
            iron = iron + goods(trader) + MarketplaceSystem:goodsHeldBy(market, trader, IRON)
            copper = copper + goods(trader, COPPER) + MarketplaceSystem:goodsHeldBy(market, trader, COPPER)
        end
        return money, iron, copper
    end

    local rng = RNG.Create(917)
    local trades, cancelled, expired = 0, 0, 0
    MarketplaceSystem:onSettle(function() trades = trades + 1 end)
    local money, iron, copper = totals()
    local orders = {}
    for step = 1, RANDOM_STEPS do
        local trader = traders[rng:getInt(1, #traders)]
        local item = rng:getInt(0, 1) == 0 and IRON or COPPER
        local quantity, price = rng:getInt(1, 12), rng:getInt(20, 60)
        local ttl = rng:getInt(0, 1) == 0 and rng:getInt(5, 60) or nil
        local act = rng:getInt(1, 8)
        local what
        if act <= 2 then
            what = "bid"
            orders[#orders + 1] = MarketplaceSystem:postBid(market, trader, item, quantity, price, ttl)
        elseif act <= 4 then
            what = "ask"
            orders[#orders + 1] = MarketplaceSystem:postAsk(market, trader, item, quantity, price, ttl)
        elseif act == 5 then
            what = "purchase"
            MarketplaceSystem:buyNow(market, trader, item, quantity, price)
        elseif act == 6 then
            what = "sale"
            MarketplaceSystem:sellNow(market, trader, item, quantity, price)
        elseif act == 7 then
            what = "cancellation"
            local order = #orders > 0 and table.remove(orders, rng:getInt(1, #orders))
            if order and MarketplaceSystem:cancelOrder(market, order) then cancelled = cancelled + 1 end
        else
            what = "wait"
            local before = {}
            for _, order in ipairs(orders) do
                if Registry:hasEntity(order) then before[#before + 1] = order:get(Economy.OrderStatus) end
            end
            wait(rng:getInt(1, 20))
            for _, status in ipairs(before) do
                if status:getStatus() == Enums.OrderStatus.Expired then expired = expired + 1 end
            end
        end
        local m, i, c = totals()
        if m ~= money or i ~= iron or c ~= copper then
            self:check(false, "a %s (step %d) changes the totals: %d credits, %d iron, %d copper, not %d, %d, %d", what,
                step, m, i, c, money, iron, copper)
            return
        end
    end
    self:check(true, "the totals never change")
    self:check(trades > 50 and cancelled > 10 and expired > 10, "there was trade to speak of (%d trades, %d cancelled, %d expired)",
        trades, cancelled, expired)
    for _, trader in ipairs(traders) do MarketplaceSystem:cancelOrdersOf(market, trader) end
    local held, balance = 0, 0
    for _, trader in ipairs(traders) do
        held, balance = held + goods(trader), balance + credits(trader)
    end
    self:check(balance == money and held == iron, "with every order cancelled it is all back (%d, %d)", balance, held)
end

---The player's own orders.
function TradeTest:checkPlayer()
    local market = newMarket(0)
    local ship = Entity.Create("Player's ship")
    local player = PlayerManager:begin(ship, { name = "Player", credits = 1000, holdCapacity = 10 * IRON_MASS })
    local seller = newShip("Seller", 0, 100)
    give(seller, 4)
    MarketplaceSystem:postAsk(market, seller, IRON, 4, 20)

    local order = PlayerTrade:place(market, IRON, "buy", 6, 20, false)
    self:check(order ~= nil and order.filled == 4 and order.status == "partial" and goods(ship) == 4,
        "the player's order trades what it can at once (%s)", order and order.status)
    self:check(credits(player) == 880 and credits(seller) == 80, "and holds the rest (%d)", credits(player))
    self:check(order ~= nil and PlayerTrade:cancel(order) and order.status == "cancelled" and credits(player) == 920,
        "cancelled, the rest comes back (%d)", credits(player))
    self:check(order ~= nil and not PlayerTrade:cancel(order) and credits(player) == 920, "once (%d)", credits(player))

    self:check(PlayerTrade:place(market, IRON, "sell", 5, 20, false) == nil and goods(ship) == 4,
        "the player can't sell what the ship doesn't hold")
    order = PlayerTrade:place(market, IRON, "sell", 3, 25, 30)
    self:check(order ~= nil and order.status == "open" and goods(ship) == 1, "an order nobody meets waits")
    wait(40)
    self:check(#PlayerTrade:orders() == 2 and order ~= nil and order.status == "expired" and goods(ship) == 4,
        "until it expires (%s, %d)", order and order.status, goods(ship))
    PlayerTrade:clearEnded()
    self:check(#PlayerTrade:orders() == 0, "ended orders can be forgotten")
    PlayerManager:clear()
end

function TradeTest:onInit()
    self.passed, self.failed = 0, 0
    self:checkTrade()
    self:checkLimits()
    self:checkEnds()
    self:checkTotals()
    self:checkPlayer()
    Log.Info("EconomyTradeTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return TradeTest
