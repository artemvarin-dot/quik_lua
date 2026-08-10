-- ================= НАСТРОЙКИ МОДЕЛИ AVELLANEDA-STOIKOV =================
-- ВНИМАНИЕ: Замените значения ниже на актуальные для вашей среды QUIK

local class_code = "TQBR"              -- Код режима торгов (например, "TQBR", "EQBR")
local sec_code = "OLIQ"                -- Код инструмента (тикера), например "SBER", "GAZP"
local account = "L01+00000F00"         -- Торговый счёт для выставления заявок

-- Счета маркет-мейкера (держат котировки в стакане)
-- Укажите два разных счёта: один для покупок (bid), другой для продаж (ask)
local mm_buy_client = "4000057422"     -- Счёт ММ для заявок на покупку (B)
local mm_sell_client = "4000057421"    -- Счёт ММ для заявок на продажу (S)

-- Счета трейдеров (агрессивно торгуют, создают нагрузку на бэкофис)
-- Если счёт есть в этом списке → комментарий "trader_v" и тип "Снять остаток"
-- Если счёта нет в списке → комментарий "mm" и тип "Поставить в очередь"
local trader_clients = {
    "4000057424",
    "4000057425"
    -- Добавьте дополнительные счета трейдеров по необходимости
}

-- ПАРАМЕТРЫ МОДЕЛИ
local gamma = 0.5                    -- УМЕНЬШЕН: чтобы инвентарь меньше влиял на цену
local T_horizon = 30
local kappa = 0.1
local num_trades_for_vol = 5         -- УВЕЛИЧЕН: более плавная волатильность

-- ПАРАМЕТРЫ ТОРГОВЛИ ММ (лесенка + плавающий объём)
-- Цены рассчитываются автоматически по модели, объёмы указываются в лотах
local mm_volume_min = 10               -- Минимальный объём заявки ММ (в лотах)
local mm_volume_max = 20               -- Максимальный объём заявки ММ (в лотах)
local mm_check_interval = 10           -- ММ перевыставляет раз в N секунд
local mm_levels_count = 3              -- Количество уровней в лесенке
local mm_level_step = 2                -- Шаг между уровнями в шагах цены

-- ПАРАМЕТРЫ ТРЕЙДЕРОВ (агрессивные, для нагрузки на бэкофис)
-- Цены берутся из стакана (best_bid/best_ask), объёмы указываются в лотах
local trader_volume_min = 5            -- Минимальный объём заявки трейдера (в лотах)
local trader_volume_max = 10           -- Максимальный объём заявки трейдера (в лотах)
local trader_interval = 4              -- Трейдеры действуют каждые N секунд
local trader_probability = 0.9         -- Вероятность действия трейдера (0.0-1.0)
local traders_per_cycle = 3            -- Сколько трейдеров за один вызов

-- НАЧАЛЬНАЯ ЦЕНА (диапазон для первичного наполнения стакана)
local min_start_price = 96.0           -- Минимальная начальная цена
local max_start_price = 96.5           -- Максимальная начальная цена
local initial_spread = 0.10            -- Начальный спред (в единицах цены)
local initial_trades_count = 3         -- Количество сделок для первоначального наполнения

-- ПРЕДОХРАНИТЕЛИ (чтобы стакан не перекосился)
local max_inventory_skew = 10          -- Макс. перекос инвентаря для расчёта
local max_deviation_percent = 0.01     -- Макс. отклонение цены от рынка (1%)
local hard_inventory_limit = 50        -- Абсолютный лимит инвентаря (в лотах)

-- ================= ПЕРЕМЕННЫЕ =================
local trans_id = os.time() % 1000000
local current_mid_price = nil
local step_price = 0.01
local price_decimals = 2             -- Будет перезаписано в initSecurityInfo
local last_mm_check = 0
local last_trader_time = 0
local is_run = true
local initialized = false
local initial_phase = true
local trades_made = 0
local mm_inventory = 0

-- Счётчики для мониторинга
local mm_bid_orders_count = 0
local mm_ask_orders_count = 0
local rejected_bid_count = 0
local rejected_ask_count = 0

-- ================= ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ =================
function randomInt(min_val, max_val)
    return math.floor(math.random() * (max_val - min_val + 1)) + min_val
end

function roundPrice(price)
    price = tonumber(price) or 0
    return math.floor(price / step_price + 0.5) * step_price
end

function getRandomStartPrice()
    local random_price = min_start_price + math.random() * (max_start_price - min_start_price)
    return roundPrice(random_price)
end

-- Определяет количество знаков после запятой для цены инструмента
function getPriceDecimals(step)
    if step >= 1 then return 0 end
    local decimals = 0
    local s = step
    while s < 0.9999999 and decimals < 10 do
        s = s * 10
        decimals = decimals + 1
    end
    return decimals
end

function initSecurityInfo()
    local sec_info = getSecurityInfo(class_code, sec_code)
    if sec_info then
        step_price = tonumber(sec_info.min_price_step) or 0.01
        price_decimals = getPriceDecimals(step_price)
        message("Шаг цены " .. sec_code .. ": " .. step_price .. " (знаков: " .. price_decimals .. ")", 1)
        return true
    end
    return false
end

-- =====================================================================
-- УМНАЯ ФУНКЦИЯ placeOrder
-- Автоматически выбирает комментарий и тип заявки на основе номера счёта
--
-- ПАРАМЕТРЫ:
--   client_code  - код счёта (строка)
--   operation    - направление: "B" (покупка) или "S" (продажа)
--   price        - цена заявки (в единицах цены инструмента)
--   volume       - объём в лотах
--   comment      - комментарий (будет добавлен к коду счёта в поле "Примечание")
-- =====================================================================
function placeOrder(client_code, operation, price, volume, comment)
    local client_str = tostring(client_code)
    price = tonumber(price) or 0
    volume = tonumber(volume) or 0
    local final_price = roundPrice(price)
    
    -- 1. Проверяем, является ли этот счёт трейдерским
    local is_trader = false
    for _, tc in ipairs(trader_clients) do
        if tostring(tc) == client_str then
            is_trader = true
            break
        end
    end
    
    -- 2. Выбираем комментарий и тип заявки по остатку в зависимости от роли
    local final_comment = is_trader and "trader_v" or "mm"
    local order_rest_type = is_trader and "Снять остаток" or "Поставить в очередь"
    
    -- 3. Определяем направление для русскоязычного ключа "К/П"
    local kp_value = (operation == "B" or operation == "1") and "Купля" or "Продажа"

    -- 4. Формируем транзакцию в проверенном формате (как в tri-файле)
    local trans = {
        ["TRANS_ID"]                     = tostring(trans_id),
        ["CLASSCODE"]                    = class_code,
        ["ACTION"]                       = "Ввод заявки",
        ["Торговый счет"]                = account,
        ["К/П"]                          = kp_value,
        ["Тип"]                          = "Лимитная",
        ["Тип по цене"]                  = "По разным ценам",
        ["Тип по остатку"]               = order_rest_type,
        ["Тип ввода значения цены"]      = "По цене",
        ["Назначение заявки"]            = "По умолчанию",
        ["Тип события активации заявки"] = "Обычная заявка",
        ["Режим"]                        = class_code,
        ["Инструмент"]                   = sec_code,
        ["Цена"]                         = string.format("%." .. price_decimals .. "f", final_price),
        ["Лоты"]                         = tostring(volume),
        ["Примечание"]                   = client_str .. "//" .. final_comment,
        ["Объем заявки"]                 = "0.00",
        ["Код внешнего пользователя"]    = "",
        ["Время активации"]              = "",
        ["Доп. инфо"]                    = "",
        ["Фирма торгового счета"]        = ""
    }
    
    local result = sendTransaction(trans)
    if result ~= "" then
        -- Тихая ошибка, чтобы не засорять сообщения
    end
    
    trans_id = (trans_id + 1) % 1000000
end

function cancelOrder(order_num)
    if order_num == nil then return end
    local trans = {
        ["TRANS_ID"]  = tostring(trans_id),
        ["CLASSCODE"] = class_code,
        ["SECCODE"]   = sec_code,
        ["ACTION"]    = "KILL_ORDER",
        ["ORDER_KEY"] = tostring(order_num)
    }
    sendTransaction(trans)
    trans_id = (trans_id + 1) % 1000000
end

-- Найти ВСЕ активные заявки ММ (возвращает массивы)
function findActiveMMOrders()
    local bid_nums = {}
    local ask_nums = {}
    local n = getNumberOf("orders")
    for i = 0, n - 1 do
        local order = getItem("orders", i)
        if order and order.sec_code == sec_code and order.class_code == class_code then
            if tonumber(order.balance) > 0 then
                local client = tostring(order.client_code)
                local op = tostring(order.operation)
                if client == mm_buy_client and (op == "B" or op == "1") then
                    table.insert(bid_nums, order.order_num)
                elseif client == mm_sell_client and (op == "S" or op == "2") then
                    table.insert(ask_nums, order.order_num)
                end
            end
        end
    end
    return bid_nums, ask_nums
end

-- Снять все заявки ММ
function cancelAllMMOrders()
    local bid_nums, ask_nums = findActiveMMOrders()
    for _, num in ipairs(bid_nums) do cancelOrder(num) end
    for _, num in ipairs(ask_nums) do cancelOrder(num) end
    sleep(100)
end

-- =====================================================================
-- ЛЕСЕНКА ММ — выставляет несколько уровней с уменьшением объёма
--
-- ПАРАМЕТРЫ:
--   base_price   - базовая цена для первого уровня лесенки (в единицах цены)
--   operation    - направление: "B" (покупка) или "S" (продажа)
--   volume_base  - базовый объём для первого уровня (в лотах)
-- =====================================================================
function placeMMLadder(base_price, operation, volume_base)
    local level_step_price = step_price * mm_level_step
    
    for level = 0, mm_levels_count - 1 do
        local level_price
        if operation == "B" then
            level_price = base_price - (level * level_step_price)
        else
            level_price = base_price + (level * level_step_price)
        end
        
        -- Объём уменьшается на дальних уровнях
        local volume_multiplier = math.max(0.4, 1.0 - (level * 0.15))
        local level_volume = math.max(1, math.floor(volume_base * volume_multiplier))
        
        placeOrder(
            (operation == "B") and mm_buy_client or mm_sell_client,
            operation,
            level_price,
            level_volume,
            "mm"
        )
    end
end

-- =====================================================================
-- БЫСТРОЕ ВОССТАНОВЛЕНИЕ — проверяет и дополняет стакан
-- =====================================================================
function quickRestoreMM()
    local quote = getSafeQuote()
    if not quote then return end
    
    local best_bid = tonumber(quote.bid[1].price) or 0
    local best_ask = tonumber(quote.offer[1].price) or 0
    if best_bid == 0 or best_ask == 0 then return end
    
    local mid_price = (best_bid + best_ask) / 2
    
    -- Проверяем, сколько заявок ММ сейчас в стакане
    local bid_nums, ask_nums = findActiveMMOrders()
    local bid_count = #bid_nums
    local ask_count = #ask_nums
    
    -- Если заявок меньше, чем нужно — быстро дополняем
    if bid_count < mm_levels_count then
        local mm_vol = randomInt(mm_volume_min, mm_volume_max)
        placeMMLadder(mid_price - initial_spread/2, "B", mm_vol)
    end
    
    if ask_count < mm_levels_count then
        local mm_vol = randomInt(mm_volume_min, mm_volume_max)
        placeMMLadder(mid_price + initial_spread/2, "S", mm_vol)
    end
end

-- Получить последние N цен сделок
function getLastTradePrices(n)
    local prices = {}
    local num_trades = tonumber(getNumberOf("trades")) or 0
    if num_trades == 0 then return prices end
    local start_idx = math.max(0, num_trades - n)
    for i = start_idx, num_trades - 1 do
        local trade = getItem("trades", i)
        if trade and trade.sec_code == sec_code and trade.class_code == class_code then
            local price = tonumber(trade.price)
            if price then table.insert(prices, price) end
        end
    end
    return prices
end

-- Расчет волатильности
function calculateVolatility(prices)
    if #prices < 2 then return 0.01 end
    local returns = {}
    for i = 2, #prices do
        if prices[i-1] > 0 then
            local ret = math.log(prices[i] / prices[i-1])
            table.insert(returns, ret)
        end
    end
    if #returns == 0 then return 0.01 end
    local mean = 0
    for _, ret in ipairs(returns) do mean = mean + ret end
    mean = mean / #returns
    local variance = 0
    for _, ret in ipairs(returns) do variance = variance + (ret - mean)^2 end
    variance = variance / (#returns - 1)
    return math.sqrt(math.abs(variance))
end

-- Безопасный стакан
function getSafeQuote()
    local success, quote = pcall(function() return getQuoteLevel2(class_code, sec_code) end)
    if not success or not quote then return nil end
    if not quote.bid or not quote.bid_count or tonumber(quote.bid_count) == 0 then return nil end
    if not quote.offer or not quote.offer_count or tonumber(quote.offer_count) == 0 then return nil end
    if not quote.bid[1] or not quote.offer[1] then return nil end
    if not quote.bid[1].price or not quote.offer[1].price then return nil end
    return quote
end

-- =====================================================================
-- ОБРАБОТЧИК СДЕЛОК — реальный учёт инвентаря
-- =====================================================================
function OnTrade(trade)
    if trade.sec_code ~= sec_code then return end
    
    local client = tostring(trade.client_code)
    local qty = tonumber(trade.qty) or 0
    local op = tostring(trade.operation)
    
    -- Если сделка ММ — корректируем инвентарь
    if client == mm_buy_client then
        if op == "B" or op == "1" then
            mm_inventory = mm_inventory + qty
        end
    elseif client == mm_sell_client then
        if op == "S" or op == "2" then
            mm_inventory = mm_inventory - qty
        end
    end
end

-- =====================================================================
-- ОБРАБОТЧИК ОТВЕТОВ ПО ТРАНЗАКЦИЯМ
-- =====================================================================
function OnTransReply(trans_reply)
    if trans_reply.sec_code ~= sec_code then return end
    
    if trans_reply.status == 2 or trans_reply.status == 6 then
        local msg = tostring(trans_reply.result_msg or "")
        
        if msg:find("покупк") or msg:find("Купл") then
            rejected_bid_count = rejected_bid_count + 1
        elseif msg:find("продаж") or msg:find("Продаж") or msg:find("шорт") then
            rejected_ask_count = rejected_ask_count + 1
        end
    end
end

-- Первоначальное наполнение стакана
function initialFill()
    local quote = getSafeQuote()
    if not quote then
        if current_mid_price == nil then
            current_mid_price = getRandomStartPrice()
            message("Начальная цена: " .. current_mid_price, 1)
        end
        if not initialized then
            local mm_vol = randomInt(mm_volume_min, mm_volume_max)
            placeMMLadder(current_mid_price - initial_spread/2, "B", mm_vol)
            placeMMLadder(current_mid_price + initial_spread/2, "S", mm_vol)
            initialized = true
            message("Первоначальные заявки ММ выставлены (лесенка: " .. mm_levels_count .. " уровней)", 1)
        end
        return
    end
    
    local bid_nums, ask_nums = findActiveMMOrders()
    if #bid_nums == 0 or #ask_nums == 0 then
        local best_bid = tonumber(quote.bid[1].price) or 0
        local best_ask = tonumber(quote.offer[1].price) or 0
        local mid_price = (best_bid + best_ask) / 2
        current_mid_price = mid_price
        local mm_vol = randomInt(mm_volume_min, mm_volume_max)
        
        if #bid_nums == 0 then
            placeMMLadder(mid_price - initial_spread/2, "B", mm_vol)
        end
        if #ask_nums == 0 then
            placeMMLadder(mid_price + initial_spread/2, "S", mm_vol)
        end
    end
end

-- =====================================================================
-- ОБНОВЛЕНИЕ КОТИРОВОК ММ С ЛЕСЕНКОЙ И ПРЕДОХРАНИТЕЛЯМИ
-- Цены рассчитываются по модели Avellaneda-Stoikov
-- Объёмы для лесенки указываются в лотах через mm_volume_min/max
-- =====================================================================
function updateMMQuotes()
    local quote = getSafeQuote()
    if not quote then
        message("Ошибка: стакан пуст!", 3)
        return
    end
    
    local best_bid = tonumber(quote.bid[1].price) or 0
    local best_ask = tonumber(quote.offer[1].price) or 0
    if best_bid == 0 or best_ask == 0 then return end
    
    local mid_price = (best_bid + best_ask) / 2
    if current_mid_price == nil then
        current_mid_price = mid_price
    else
        current_mid_price = current_mid_price * 0.9 + mid_price * 0.1
    end
    
    local prices = getLastTradePrices(num_trades_for_vol)
    local sigma = calculateVolatility(prices)
    sigma = math.max(0.001, math.min(0.05, sigma))
    
    -- Предохранитель: ограничиваем инвентарь для расчёта
    local effective_inventory = mm_inventory
    if effective_inventory > max_inventory_skew then effective_inventory = max_inventory_skew end
    if effective_inventory < -max_inventory_skew then effective_inventory = -max_inventory_skew end
    
    local time_remaining = T_horizon
    local reservation_price = current_mid_price - effective_inventory * gamma * sigma^2 * time_remaining
    local optimal_spread = gamma * sigma^2 * time_remaining + (2/gamma) * math.log(1 + gamma/kappa)
    
    local bid_price = reservation_price - optimal_spread / 2
    local ask_price = reservation_price + optimal_spread / 2
    
    bid_price = roundPrice(bid_price)
    ask_price = roundPrice(ask_price)
    
    -- Предохранитель: ограничение отклонения
    local max_deviation = current_mid_price * max_deviation_percent
    bid_price = math.max(bid_price, current_mid_price - max_deviation)
    ask_price = math.min(ask_price, current_mid_price + max_deviation)
    
    -- Гарантируем bid < ask
    if bid_price >= ask_price then
        local spread_fix = step_price * 5
        bid_price = mid_price - spread_fix / 2
        ask_price = mid_price + spread_fix / 2
    end
    
    bid_price = math.min(bid_price, best_ask - step_price)
    ask_price = math.max(ask_price, best_bid + step_price)
    
    -- Снимаем старые заявки
    cancelAllMMOrders()
    
    -- Выставляем лесенку с объёмом в лотах
    local mm_vol = randomInt(mm_volume_min, mm_volume_max)
    
    -- Предохранитель: проверяем лимит инвентаря (в лотах)
    local can_buy = (mm_inventory < hard_inventory_limit)
    local can_sell = (mm_inventory > -hard_inventory_limit)
    
    if can_buy then
        placeMMLadder(bid_price, "B", mm_vol)  -- цена в единицах цены, объём в лотах
    end
    
    if can_sell then
        placeMMLadder(ask_price, "S", mm_vol)  -- цена в единицах цены, объём в лотах
    end
    
    -- Подсчёт заявок для мониторинга
    local bid_nums, ask_nums = findActiveMMOrders()
    mm_bid_orders_count = #bid_nums
    mm_ask_orders_count = #ask_nums
end

-- =====================================================================
-- АГРЕССИВНАЯ АКТИВНОСТЬ ТРЕЙДЕРОВ (для нагрузки на бэкофис)
-- Цены берутся из стакана: покупка по best_ask, продажа по best_bid
-- Объёмы указываются в лотах через параметры trader_volume_min/max
-- =====================================================================
function traderActivity()
    local quote = getSafeQuote()
    if not quote then return end
    
    local best_bid = tonumber(quote.bid[1].price) or 0
    local best_ask = tonumber(quote.offer[1].price) or 0
    if best_bid == 0 or best_ask == 0 then return end
    
    -- ЦИКЛ: несколько трейдеров действуют за один вызов
    for cycle = 1, traders_per_cycle do
        if math.random() > trader_probability then
            break
        end
        
        local trader_idx = randomInt(1, #trader_clients)
        local trader_client = trader_clients[trader_idx]
        local volume = randomInt(trader_volume_min, trader_volume_max)  -- объём в лотах
        local is_buy = math.random() > 0.5
        
        if is_buy then
            placeOrder(trader_client, "B", best_ask, volume, "trader")  -- покупка по цене ask
            message("Трейдер КУПИЛ " .. volume .. " лотов по " .. best_ask, 1)
        else
            placeOrder(trader_client, "S", best_bid, volume, "trader")  -- продажа по цене bid
            message("Трейдер ПРОДАЛ " .. volume .. " лотов по " .. best_bid, 1)
        end
        
        trades_made = trades_made + 1
        
        -- Маленькая пауза между трейдерами
        sleep(100)
    end
    
    if initial_phase and trades_made >= initial_trades_count then
        initial_phase = false
        message("Первоначальное наполнение завершено.", 1)
    end
end

function main()
    math.randomseed(os.time())
    if not initSecurityInfo() then
        message("Ошибка: не удалось получить информацию по " .. sec_code, 3)
        return
    end
    
    message("=== ММ Avellaneda-Stoikov запущен ===", 1)
    message(string.format("Лесенка: %d уровней, шаг=%.2f", mm_levels_count, mm_level_step * step_price), 1)
    message(string.format("Объёмы ММ: %d-%d, Трейдеры: %d-%d", 
        mm_volume_min, mm_volume_max, trader_volume_min, trader_volume_max), 1)
    message(string.format("Интервалы: ММ=%dс, Трейдеры=%dс", mm_check_interval, trader_interval), 1)
    message(string.format("Трейдеров за цикл: %d, вероятность: %.0f%%", traders_per_cycle, trader_probability * 100), 1)
    message("ММ: mm (Поставить в очередь) | Трейдеры: trader_v (Снять остаток)", 1)
    message(string.format("Предохранители: инв.макс=%d, откл.=%.1f%%, лимит=%d", 
        max_inventory_skew, max_deviation_percent * 100, hard_inventory_limit), 1)
    
    last_mm_check = os.time()
    last_trader_time = os.time()
    
    while is_run do
        local current_time = os.time()
        
        -- Первоначальное наполнение
        if initial_phase then
            if current_time - last_mm_check >= mm_check_interval then
                initialFill()
                last_mm_check = current_time
            end
        else
            -- Полное обновление ММ
            if current_time - last_mm_check >= mm_check_interval then
                updateMMQuotes()
                last_mm_check = current_time
            -- Быстрое восстановление между полными обновлениями
            elseif current_time - last_mm_check >= (mm_check_interval / 2) then
                quickRestoreMM()
            end
        end
        
        -- Трейдеры (агрессивно)
        if current_time - last_trader_time >= trader_interval then
            traderActivity()
            last_trader_time = current_time
        end
        
        sleep(500)
    end
end

function OnStop()
    is_run = false
    message("=== ММ остановлен ===", 1)
    message(string.format("Инвентарь: %d, Сделок: %d", mm_inventory, trades_made), 1)
    message(string.format("Последнее состояние: bid-заявок=%d, ask-заявок=%d", 
        mm_bid_orders_count, mm_ask_orders_count), 1)
    message(string.format("Отклонено: bid=%d, ask=%d", rejected_bid_count, rejected_ask_count), 1)
end
