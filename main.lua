-- main.lua
local script_dir = getScriptPath():gsub("\\", "/")
package.path = package.path .. ";" .. script_dir .. "/?.lua"
package.path = package.path .. ";" .. script_dir .. "/qlua_penlight/?.lua"
package.path = package.path .. ";" .. script_dir .. "/table_editor/?.lua"

local config = require("modules.config")
local Logger = require("logger")
local pretty = require("pl.pretty")

Logger.init(script_dir, "afct_log.txt", "DEBUG")

local data_provider = require("modules.data_provider")
local risk_manager = require("modules.risk_manager")
local labels = require("modules.ui.labels")
local strategy_manager = require("modules.strategy.manager")
local AFCTStrategy = require("modules.strategy.afct")
strategy_manager.register("AFCT", AFCTStrategy)
local GridAFCTStrategy = require("modules.strategy.grid_afct")
strategy_manager.register("GridAFCT", GridAFCTStrategy)

local atr_module = require("modules.indicators.atr")
local warmup_module = require("modules.warmup")
local stats = require("modules.stats")
stats.set_stats_file(script_dir .. "/afct_stats.lua")
stats.load()

package.cpath = getScriptPath() .. "/../LuaIndicators/lua_share/?.dll"
local create_indicator = require("modules.indicators.afct").create
local ui_panel = require("modules.ui.panel")
local position_manager = require("modules.position.manager")
local order_manager = require("modules.orders.manager")
local instrument_resolver = require("modules.instrument_resolver")
local position_sync = require("modules.position.sync")  -- НОВЫЙ МОДУЛЬ

local sh_ok, sh = pcall(require, "lua_share")
local share_ns = nil
if sh_ok then
    share_ns = sh.GetNameSpace("AFCT")
    Logger.log(Logger.LEVELS.INFO, "lua_share connected, namespace AFCT created")
else
    share_ns = nil
    Logger.log(Logger.LEVELS.WARN, "lua_share not found, display will not work")
end

local config_file = script_dir .. "/instruments_config.lua"
local ds = nil
local indicator = nil
local is_ready = false
local atr_fn = nil
local accounts_list = {}
local client_codes_list = {}
local warned_no_quote = false
local warned_invalid_account = false
local warned_invalid_client = false
local last_size = 0
local active_strategy_name = nil
local active_strategy = nil

local trading_enabled = false
local VIRTUAL_TRADE = true

local sh_ok = false
local sh = nil

Logger.log(Logger.LEVELS.INFO, "Config file loaded from: %s", config_file)

local function update_instrument_from_resolver()
    local new_class, new_sec, info = instrument_resolver.resolve_instrument(settings)
    if not new_class or not new_sec then
        Logger.log(Logger.LEVELS.ERROR, "Не удалось разрешить инструмент")
        return false
    end
    if new_class ~= settings.class_code or new_sec ~= settings.sec_code then
        Logger.log(Logger.LEVELS.INFO, "Инструмент разрешён: %s:%s", new_class, new_sec)
        settings.class_code = new_class
        settings.sec_code = new_sec
        -- Обновляем lot_size, если информация доступна
        if info and info.lot_size then
            settings.lot_size = info.lot_size
            Logger.log(Logger.LEVELS.INFO, "Установлен lot_size = %d", settings.lot_size)
        end
        -- Опционально: обновить шаг цены (если используется в других местах)
        if info and info.step_price then
            settings.tick_size = info.step_price
        end
    end
    return true
end

local function validate_instrument()
    if not update_instrument_from_resolver() then
        Logger.log(Logger.LEVELS.ERROR, "Не удалось разрешить инструмент через resolver")
        return false
    end
    for attempt = 1, 5 do
        local class_info = getClassInfo(settings.class_code)
        if class_info and class_info.firmid then
            settings.firm_id = class_info.firmid
            local sec_info = getSecurityInfo(settings.class_code, settings.sec_code)
            if sec_info then
                Logger.log(Logger.LEVELS.INFO, "Инструмент %s:%s валидирован (попытка %d)", settings.class_code, settings.sec_code, attempt)
                Logger.log(Logger.LEVELS.WARN, ">>> validate_instrument() returning: class=%s, sec=%s", 
                           settings.class_code, settings.sec_code)
                return true
            end
        end
        Logger.log(Logger.LEVELS.WARN, "Инструмент не найден, попытка %d/5", attempt)
        if attempt < 5 then
            for i = 1, 10 do sleep(100) end
        end
    end
    Logger.log(Logger.LEVELS.ERROR, "Не удалось валидировать инструмент после 5 попыток")
    return false
end

local function refresh_lists()
    accounts_list = {}
    local n = getNumberOf("trade_accounts")
    if n and n > 0 then
        for i = 0, n-1 do
            local acc = getItem("trade_accounts", i)
            if acc and acc.trdaccid then
                table.insert(accounts_list, acc.trdaccid)
            end
        end
    end
    table.sort(accounts_list)
    Logger.log(Logger.LEVELS.DEBUG, "Accounts list: %s", table.concat(accounts_list, ", "))
    client_codes_list = {}
    local m = getNumberOf("client_codes")
    if m and m > 0 then
        for i = 0, m-1 do
            local code = getItem("client_codes", i)
            if code then
                table.insert(client_codes_list, code)
            end
        end
    end
    table.sort(client_codes_list)
    Logger.log(Logger.LEVELS.DEBUG, "Client codes list: %s", table.concat(client_codes_list, ", "))
end

local function validate_account_client()
    local acc_valid = false
    for _, acc in ipairs(accounts_list) do
        if acc == settings.account then
            acc_valid = true
            break
        end
    end
    local client_valid = false
    for _, code in ipairs(client_codes_list) do
        if code == settings.client_code then
            client_valid = true
            break
        end
    end
    if not acc_valid then
        if not warned_invalid_account then
            Logger.log(Logger.LEVELS.ERROR, "Счёт %s не найден. Торговля отключена.", settings.account)
            warned_invalid_account = true
        end
        trading_enabled = false
        if ui_panel.set_trading_enabled then ui_panel.set_trading_enabled(false) end
        return false
    elseif warned_invalid_account then
        warned_invalid_account = false
        Logger.log(Logger.LEVELS.INFO, "Счёт %s найден.", settings.account)
    end
    if not client_valid then
        if not warned_invalid_client then
            Logger.log(Logger.LEVELS.ERROR, "Клиентский код %s не найден. Торговля отключена.", settings.client_code)
            warned_invalid_client = true
        end
        trading_enabled = false
        if ui_panel.set_trading_enabled then ui_panel.set_trading_enabled(false) end
        return false
    elseif warned_invalid_client then
        warned_invalid_client = false
        Logger.log(Logger.LEVELS.INFO, "Клиентский код %s найден.", settings.client_code)
    end
    return true
end

local function get_best_price(direction)
    local quotes = getQuoteLevel2(settings.class_code, settings.sec_code)
    if not quotes then
        if not warned_no_quote then
            Logger.log(Logger.LEVELS.WARN, "getQuoteLevel2 returned nil (или данные не загружены)")
            warned_no_quote = true
        end
        local last = ds and ds:C(ds:Size()) or 0
        Logger.log(Logger.LEVELS.DEBUG, "get_best_price: quotes nil, fallback to last=%.4f", last)
        return last
    end

    if warned_no_quote then
        Logger.log(Logger.LEVELS.INFO, "Стакан успешно восстановлен")
        warned_no_quote = false
    end

    local bids = quotes.bid or quotes.bids or {}
    local asks = quotes.offer or quotes.asks or {}

    local best_bid = 0
    if type(bids) == "table" and #bids > 0 then
        for _, v in ipairs(bids) do
            local price = tonumber(v.price)
            if price and price > best_bid then best_bid = price end
        end
    end

    local best_ask = 0
    if type(asks) == "table" and #asks > 0 then
        for _, v in ipairs(asks) do
            local price = tonumber(v.price)
            if price and (best_ask == 0 or price < best_ask) then best_ask = price end
        end
    end

    Logger.log(Logger.LEVELS.DEBUG, "get_best_price: dir=%d, best_bid=%.4f, best_ask=%.4f", direction, best_bid, best_ask)

    if direction == 1 and best_ask > 0 then return best_ask end
    if direction == -1 and best_bid > 0 then return best_bid end

    if best_ask > 0 and best_bid > 0 then
        return (best_bid + best_ask) / 2
    elseif best_ask > 0 then
        return best_ask
    elseif best_bid > 0 then
        return best_bid
    end

    Logger.log(Logger.LEVELS.WARN, "Не удалось получить лучшую цену, используем последнюю")
    local last = ds and ds:C(ds:Size()) or 0
    Logger.log(Logger.LEVELS.DEBUG, "get_best_price: fallback to last=%.4f", last)
    return last
end

local function sync_real_position(force)
    Logger.log(Logger.LEVELS.INFO, "sync_real_position called: force=%s, VIRTUAL_TRADE=%s", tostring(force), tostring(VIRTUAL_TRADE))
    if VIRTUAL_TRADE then
        return true
    end
    if not settings.sync_module_enabled then
        return true
    end
    
    local pos, entry, stop, qty, _ = position_manager.get()
    local last_update = position_manager.get_last_update_time()
	if pos ~= 0 and (os.time() - last_update) < 1 then
		-- Уменьшили задержку до 1 секунды или можно закомментировать полностью
		Logger.log(Logger.LEVELS.DEBUG, "sync_real_position: skipping, position just updated")
		return true
	end
    
    local ok, err = position_sync.sync(position_manager, settings, accounts_list, client_codes_list, VIRTUAL_TRADE, force, {
        on_reset = function()
            labels.clear_all()
            ui_panel.update_open_position_display()
        end,
        on_synced = function(new_dir, price, qty)
            labels.update_chart_labels(new_dir, price, 0)
            ui_panel.update_open_position_display()
        end
    })
    if not ok then
        Logger.log(Logger.LEVELS.ERROR, "sync_real_position failed: %s", err)
    end
    return ok
end

-- ПЕРЕПИСАННАЯ ОТМЕНА СТОП-ОРДЕРА С КОЛБЭКОМ
local function cancel_stop_order(callback)
    local pos, entry, stop, qty, stop_order_num = position_manager.get()
    if stop_order_num then
        order_manager.cancel_stop_order(stop_order_num, settings.class_code, settings.sec_code,
            settings.account, settings.client_code,
            function(success, result)
                if success then
                    Logger.log(Logger.LEVELS.INFO, "Stop order cancelled: %s", stop_order_num)
                    position_manager.set_stop(stop, nil)
                else
                    Logger.log(Logger.LEVELS.ERROR, "Failed to cancel stop order: %s", result)
                end
                if callback then callback(success, result) end
            end)
    elseif callback then
        callback(true, "no order")
    end
end

-- ПЕРЕПИСАННАЯ ОТПРАВКА СТОП-ОРДЕРА (проверка stop_order_num)
local function send_stop_order_for_position()
    local pos, entry, stop, qty, stop_order_num = position_manager.get()
    if pos == 0 or stop == 0 or stop_order_num then return end
    if settings.stop_loss_atr_mult <= 0 then
        Logger.log(Logger.LEVELS.INFO, "Stop-loss disabled (multiplier <= 0), not sending stop order")
        return
    end
    local direction = (pos == 1) and -1 or 1
    order_manager.send_stop_order(direction, qty, stop, settings.class_code, settings.sec_code,
        settings.account, settings.client_code,
        function(success, result, order_num)
            if success then
                Logger.log(Logger.LEVELS.INFO, "Stop order sent successfully: order_num=%s", tostring(order_num))
                position_manager.set_stop(stop, order_num)
            else
                Logger.log(Logger.LEVELS.ERROR, "Failed to send stop order: %s", result)
            end
        end, 3, 1000)
end

local function close_position_safe(direction, pos_qty, reason)
    if not pos_qty or pos_qty <= 0 then
        Logger.log(Logger.LEVELS.WARN, "close_position_safe: invalid qty=%s, reason=%s", tostring(pos_qty), reason)
        return false
    end
    Logger.log(Logger.LEVELS.INFO, "Closing position: qty=%d, reason=%s", pos_qty, reason)
    cancel_stop_order()
    order_manager.send_market(direction, pos_qty, settings.class_code, settings.sec_code, settings.account, settings.client_code,
        function(success, result, filled_qty)
            if success then
                local actual_qty = filled_qty or pos_qty
                Logger.log(Logger.LEVELS.INFO, "Position closed, qty=%d", actual_qty)
                position_manager.reset()
                stats.end_trade(ds:C(ds:Size()), 1)
                labels.add_exit_label(ds:C(ds:Size()), direction == 1 and -1 or 1)
                labels.update_chart_labels(0, 0, 0)
            else
                Logger.log(Logger.LEVELS.ERROR, "Failed to close position: %s", result)
            end
        end, 3, 1000)
    return true
end

local function force_close_position()
    if not VIRTUAL_TRADE then
        sync_real_position(true)
    end
    local pos, entry, stop, pos_qty, stop_order_num = position_manager.get()
    if pos == 0 then
        message("Нет открытой позиции для закрытия", 1)
        Logger.log(Logger.LEVELS.INFO, "force_close_position: no open position")
        return
    end
    Logger.log(Logger.LEVELS.INFO, "force_close_position: closing position %s, qty=%d",
        (pos == 1 and "LONG" or "SHORT"), pos_qty)
    if stop_order_num then
        order_manager.cancel_stop_order(stop_order_num, settings.class_code, settings.sec_code,
            settings.account, settings.client_code,
            function(success, result)
                if success then
                    Logger.log(Logger.LEVELS.INFO, "Stop order %s cancelled", stop_order_num)
                else
                    Logger.log(Logger.LEVELS.WARN, "Failed to cancel stop order %s: %s", stop_order_num, result)
                end
            end)
    end

    order_manager.cancel_all_orders()

    local close_direction = (pos == 1) and -1 or 1
    local current_price = ds and ds:C(ds:Size()) or 0

    if VIRTUAL_TRADE then
        Logger.log(Logger.LEVELS.INFO, "VIRTUAL: closing position %d at %f", pos_qty, current_price)
        position_manager.reset()
        stats.end_trade(current_price, 1)
        labels.clear_all()
        message("Позиция закрыта (виртуально)", 1)
        return
    end

    if current_price == 0 then
        message("Невозможно закрыть позицию: цена равна нулю", 3)
        Logger.log(Logger.LEVELS.ERROR, "force_close_position: current price is zero")
        return
    end

    order_manager.send_market(close_direction, pos_qty, settings.class_code, settings.sec_code,
        settings.account, settings.client_code,
        function(success, result, filled_qty)
            if success then
                Logger.log(Logger.LEVELS.INFO, "Position closed manually, filled qty=%d", filled_qty or pos_qty)
                position_manager.reset()
                stats.end_trade(current_price, 1)
                labels.clear_all()
                message("Позиция закрыта вручную", 1)
            else
                Logger.log(Logger.LEVELS.ERROR, "Failed to close position manually: %s", result)
                message("Ошибка закрытия позиции: " .. result, 3)
            end
        end, 3, 1000)
end

local function recreate_datasource()
	Logger.log(Logger.LEVELS.INFO, "=== RECREATE CALLED FROM: %s ===", debug.traceback())
    if not ds then
        Logger.log(Logger.LEVELS.DEBUG, "recreate_datasource called before ds created, skipping")
        return false
    end

    if not validate_instrument() then
        Logger.log(Logger.LEVELS.ERROR, "Cannot recreate data source: instrument validation failed")
        return false
    end

    -- ========== ПЕРЕСОЗДАЁМ ПРОСТРАНСТВО lua_share ДЛЯ НОВОГО ИНСТРУМЕНТА ==========
	if sh_ok and sh then
		-- Используем единое пространство AFCT, не пересоздаём его заново
		share_ns = sh.GetNameSpace("AFCT")
		if share_ns then
			share_ns["__startup_marker"] = os.time()
			share_ns["__chart_tag"] = settings.chart_tag
			Logger.log(Logger.LEVELS.INFO, "Using namespace AFCT, marker=%d", share_ns["__startup_marker"])
		else
			Logger.log(Logger.LEVELS.ERROR, "Failed to get namespace AFCT")
			share_ns = nil
		end
	else
		share_ns = nil
	end
    -- ============================================================================

    labels.clear_all()

    if ds then
        Unsubscribe_Level_II_Quotes(settings.class_code, settings.sec_code)
    end
    data_provider.reset()
    if not data_provider.init(settings.class_code, settings.sec_code, settings.interval) then
        Logger.log(Logger.LEVELS.ERROR, "Failed to recreate data source for %s:%s", settings.class_code, settings.sec_code)
        return false
    end
    ds = data_provider.get_ds()

    atr_fn = atr_module.createATR(14, ds)
    labels.init(settings.chart_tag, ds, settings.show_labels)

    local share_config = share_ns and { ns = share_ns, key = settings.sec_code } or nil
    indicator = create_indicator(settings, share_config)
    indicator.init()
    warmup_module.warmup_indicator(indicator, ds, atr_fn)

    if active_strategy then active_strategy:cleanup() end
    active_strategy = strategy_manager.create(settings.active_strategy, {})
    active_strategy:init(ds, indicator, share_ns, function(dir) return get_best_price(dir) end)
    active_strategy:set_settings(settings)
    active_strategy:set_order_manager(order_manager)
    active_strategy:set_script_dir(script_dir)
    active_strategy:set_position_manager(position_manager)
	
    -- Синхронизация с существующей позицией
    if active_strategy.sync_with_position then
        active_strategy:sync_with_position(position_manager, settings)
    end

    Logger.log(Logger.LEVELS.INFO, "Strategy initialized: %s", active_strategy.name)

    local last_idx = ds:Size()
    local trend, age, trendF, trendL, up, dn, raw = indicator.update(last_idx, ds)
    Logger.log(Logger.LEVELS.INFO, 
         "After recreate: last bar raw=%.4f, trend=%d, trendF=%d, trendL=%d, up=%.4f, dn=%.4f", 
        raw or 0, trend or 0, trendF or 0, trendL or 0, up or 0, dn or 0)

    if share_ns and settings.sec_code then
        Logger.log(Logger.LEVELS.INFO, "Saving history of %d bars to lua_share after recreate", ds:Size())
        for i = 1, ds:Size() do
            local trend_i, age_i, trendF_i, trendL_i, up_i, dn_i, raw_i = indicator.update(i, ds)
            if trend_i then
                local key = settings.sec_code .. "_" .. i
                share_ns[key] = {
                    finalTrend = trend_i,
                    age = age_i,
                    trendF = trendF_i,
                    trendL = trendL_i,
                    up = up_i,
                    dn = dn_i,
                    rawFlexed = raw_i,
                    timestamp = os.time()
                }
            end
        end
        Logger.log(Logger.LEVELS.INFO, "History saved")
        share_ns[settings.sec_code .. "_RESET"] = true
    end

    is_ready = false
    ds:SetUpdateCallback(on_update)
    Subscribe_Level_II_Quotes(settings.class_code, settings.sec_code)
    Logger.log(Logger.LEVELS.INFO, "Data source recreated for %s:%s, size=%d", settings.class_code, settings.sec_code, ds:Size())
    stats.reset()
    sync_real_position(true)
    -- Принудительно обработать последний бар, чтобы стратегия могла принять решение
    if ds and ds:Size() > 0 then
        last_size = ds:Size() - 1   -- делаем вид, что последний бар ещё не обработан
        on_update(ds:Size())
    end
    return true
end

function on_update(index)
    local sz = ds:Size()
    local is_new_bar = (sz ~= last_size)
    if is_new_bar then
        Logger.log(Logger.LEVELS.INFO, "New candle: index=%d, size=%d, last_size=%d", index, sz, last_size)
        last_size = sz
    end
    if not is_ready then
        local needed = math.max(settings.length * 2, 200)
        if index < needed then
            Logger.log(Logger.LEVELS.DEBUG, "Waiting for history: index=%d, need=%d", index, needed)
            return
        end
        is_ready = true
        Logger.log(Logger.LEVELS.INFO, "Indicator ready for %s:%s", settings.class_code, settings.sec_code)
        Logger.log(Logger.LEVELS.DEBUG, "First candle: O=%s, H=%s, L=%s, C=%s", ds:O(1), ds:H(1), ds:L(1), ds:C(1))
    end

    local trend, age, trendF, trendL, up, dn, raw = indicator.update(index, ds)
    if trend == nil then
        Logger.log(Logger.LEVELS.DEBUG, "trend is nil at index=%d", index)
        return
    end

    if share_ns and settings.sec_code then
        local key = settings.sec_code .. "_" .. index
        share_ns[key] = {
            finalTrend = trend,
            age = age,
            trendF = trendF,
            trendL = trendL,
            up = up,
            dn = dn,
            rawFlexed = raw,
            timestamp = os.time()
        }
        if index == ds:Size() then
            Logger.log(Logger.LEVELS.INFO, "Published data for bar %d: raw=%.4f", index, raw)
        end
    end

    local trend_type
    if trendF == 1 and trendL == 1 then
        trend_type = "bullish"
    elseif trendF == -1 and trendL == -1 then
        trend_type = "bearish"
    elseif (trendF == 1 and trendL == -1) or (trendF == -1 and trendL == 1) then
        trend_type = "flat_conflict"
    else
        trend_type = "neutral"
    end

    Logger.log(Logger.LEVELS.DEBUG, "on_update: index=%d, trend=%d, age=%d, trendF=%d, trendL=%d, trend_type=%s, trading_enabled=%s, up=%f, dn=%f, raw=%f",
               index, trend, age, trendF or 0, trendL or 0, trend_type, tostring(trading_enabled), up or 0, dn or 0, raw or 0)

    if not trading_enabled then return end
    if not validate_account_client() then return end

    -- sync_real_position(true)   -- синхронизация теперь только в основном цикле

    local pos, entry_price, stop_price, pos_qty, stop_order_num = position_manager.get()
    local current_price = get_best_price(-pos) or ds:C(ds:Size())
    if not current_price or current_price == 0 then return end

    if pos ~= 0 and stop_price > 0 and settings.stop_loss_atr_mult > 0 then
        if (pos == 1 and current_price <= stop_price) or (pos == -1 and current_price >= stop_price) then
            Logger.log(Logger.LEVELS.WARN, "Stop-loss triggered! pos=%d, current=%.4f, stop=%.4f", pos, current_price, stop_price)
            close_position_safe(pos == 1 and -1 or 1, pos_qty, "stop_loss")
            return
        end
    end

    -- НОВЫЙ БЛОК ТРЕЙЛИНГА
    if pos ~= 0 and settings.trailing_stop_enabled then
        local atr = atr_fn and atr_fn(index) or nil
        if atr then
            local new_stop = position_manager.update_trailing_stop(current_price, atr)
            if new_stop then
                cancel_stop_order(function(success)
                    if success then
                        send_stop_order_for_position()
                        labels.update_chart_labels(pos, entry_price, new_stop)
                        ui_panel.update_open_position_display()
                    else
                        Logger.log(Logger.LEVELS.ERROR, "Failed to cancel old stop order for trailing update")
                    end
                end)
            end
        end
    end

    if is_new_bar then
        Logger.log(Logger.LEVELS.DEBUG, "on_update: calling strategy for index %d", index)
        if not active_strategy then
            Logger.log(Logger.LEVELS.ERROR, "active_strategy is nil")
            return
        end
        if not active_strategy.on_update then
            Logger.log(Logger.LEVELS.ERROR, "active_strategy has no on_update method. Methods: %s", 
                       table.concat(getmetatable(active_strategy) and next(getmetatable(active_strategy)) or {}, ","))
            return
        end
        
        Logger.log(Logger.LEVELS.DEBUG, "Calling active_strategy.on_update...")
        local decision = active_strategy:on_update(index, position_manager, risk_manager, settings, VIRTUAL_TRADE)
        Logger.log(Logger.LEVELS.DEBUG, "on_update: decision = %s", decision and "not nil" or "nil")
        
        if decision then
            Logger.log(Logger.LEVELS.DEBUG, "on_update: decision action=%s, reason=%s", decision.action, decision.reason or "none")
            if decision.action == "close" then
                close_position_safe(decision.direction, decision.qty, decision.reason)
            elseif decision.action == "open" then
                local atr = atr_fn and atr_fn(index) or nil
                local sec_info = getSecurityInfo(settings.class_code, settings.sec_code)
                local tick_size = sec_info and sec_info.min_price_step or 0.01
                order_manager.send_limit(decision.direction, decision.qty, decision.price,
                    settings.class_code, settings.sec_code, settings.account, settings.client_code,
                    function(success, result, total_filled)
                        if success then
                            local current_pos, current_entry, current_stop, current_qty, _ = position_manager.get()
                            local new_stop = 0
                            -- Если позиция была нулевая, рассчитываем стоп-лосс
                            if current_qty == 0 and total_filled > 0 then
                                if atr and settings.stop_loss_atr_mult > 0 then
                                    new_stop = risk_manager.calc_stop_price(decision.direction, decision.price, atr, settings.stop_loss_atr_mult, tick_size)
                                end
                            end
                            -- ИСПРАВЛЕННАЯ ЛОГИКА ОБНОВЛЕНИЯ ПОЗИЦИИ
                            if current_qty == 0 then
                                -- Первое открытие позиции (даже если ордер исполнился не полностью)
                                position_manager.update(decision.direction, decision.price, total_filled, new_stop, nil)
                            else
                                -- Добавление к существующей позиции (частичное или полное исполнение)
                                position_manager.update_partial(decision.direction, total_filled, decision.price)
                            end
                            if current_qty == 0 then
                                Logger.log(Logger.LEVELS.INFO, "%s order executed, qty=%d, price=%f",
                                           decision.direction == 1 and "Long" or "Short", total_filled, decision.price)
                                stats.start_trade(decision.direction, decision.price, total_filled, VIRTUAL_TRADE and "virtual" or "real")
                                if new_stop > 0 then
                                    send_stop_order_for_position()
                                end
                            else
                                Logger.log(Logger.LEVELS.INFO, "Order partially filled, total qty=%d", total_filled)
                            end
                            labels.update_chart_labels(decision.direction, decision.price, new_stop)
                            ui_panel.update_open_position_display()
                        else
                            Logger.log(Logger.LEVELS.ERROR, "Failed to open %s: %s", decision.direction == 1 and "long" or "short", result)
                        end
                    end, 3, 1000)
            end
        end
    end
end

function OnTransReply(trans_reply)
    Logger.log(Logger.LEVELS.INFO, "OnTransReply called: trans_id=%s, status=%d, result_msg=%s", trans_reply.trans_id, trans_reply.status, trans_reply.result_msg)
    local trans_id = tonumber(trans_reply.trans_id)
    local status = trans_reply.status
    local result_msg = trans_reply.result_msg
    local order_num = trans_reply.order_num
    if status == 3 then
        order_manager.on_trans_reply(trans_id, order_num, status, result_msg)
    elseif status > 3 then
        order_manager.on_trans_reply(trans_id, order_num, status, result_msg)
    end
end

function OnOrder(order)
    Logger.log(Logger.LEVELS.INFO, "OnOrder called: order_num=%s, trans_id=%s, flags=%d, balance=%d", order.order_num, order.trans_id, order.flags, order.balance)
    order_manager.on_order(order)
end

function OnTrade(trade)
    Logger.log(Logger.LEVELS.INFO, "OnTrade called: trade_num=%s, trans_id=%s, qty=%d, price=%f", trade.trade_num, trade.trans_id, trade.qty, trade.price)
    order_manager.on_trade(trade)
end

function OnStopOrder(stop_order)
    Logger.log(Logger.LEVELS.INFO, "OnStopOrder called: order_num=%s, trans_id=%s, flags=%d, status=%d",
        stop_order.order_num, stop_order.trans_id, stop_order.flags, stop_order.status)
    order_manager.on_stop_order(stop_order)
end

function OnFuturesClientHolding(fut_pos) end
function OnParam(class, seccode) end

function OnConnected(flag)
    Logger.log(Logger.LEVELS.INFO, "OnConnected: flag=%s", tostring(flag))
    sync_real_position(true)
    order_manager.load_existing_orders(settings.class_code, settings.sec_code, settings.account, settings.client_code)
    Subscribe_Level_II_Quotes(settings.class_code, settings.sec_code)
end

function OnDisconnected()
    Logger.log(Logger.LEVELS.INFO, "OnDisconnected: connection lost")
end

function main()
    settings = config.load(config_file)
    Logger.log(Logger.LEVELS.DEBUG, ">>> Loaded modules snapshot: %s", table.concat(package.loaded, ", "))
    local trace = debug.traceback(">>> AFTER config.load() in main():", 2)
    Logger.log(Logger.LEVELS.DEBUG, "%s", trace)
    trading_enabled = settings.trading_enabled
    VIRTUAL_TRADE = settings.virtual_mode
    active_strategy_name = settings.active_strategy or "AFCT"

    Logger.set_level(settings.log_level or "DEBUG")

    -- ========== ИНИЦИАЛИЗАЦИЯ lua_share ПОСЛЕ ЗАГРУЗКИ НАСТРОЕК ==========
	sh_ok, sh = pcall(require, "lua_share")
	if sh_ok then
		-- Используем единое пространство AFCT
		share_ns = sh.GetNameSpace("AFCT")
		if share_ns then
			local is_new = (next(share_ns) == nil)
			share_ns["__startup_marker"] = os.time()
			share_ns["__chart_tag"] = settings.chart_tag
			Logger.log(Logger.LEVELS.INFO, 
					   "lua_share connected, namespace='AFCT', is_new=%s, marker=%d", 
					   tostring(is_new), share_ns["__startup_marker"])
		else
			Logger.log(Logger.LEVELS.ERROR, "GetNameSpace returned nil for AFCT")
			share_ns = nil
		end
	else
		share_ns = nil
		Logger.log(Logger.LEVELS.WARN, "lua_share not found, display will not work")
	end
    -- =========================================================================

    -- Инициализация трейлинга в Position Manager
    position_manager.set_trailing_params(settings)

    refresh_lists()

    if not validate_instrument() then
        Logger.log(Logger.LEVELS.ERROR, "Cannot start: instrument validation failed")
        return
    end

    sleep(1000)

    if not data_provider.init(settings.class_code, settings.sec_code, settings.interval) then
        return
    end
    ds = data_provider.get_ds()

    atr_fn = atr_module.createATR(14, ds)
    labels.init(settings.chart_tag, ds, settings.show_labels)

    local share_config = share_ns and { ns = share_ns, key = settings.sec_code } or nil
    indicator = create_indicator(settings, share_config)
    indicator.init()
    active_strategy = strategy_manager.create(settings.active_strategy, {})
    active_strategy:init(ds, indicator, share_ns, function(dir) return get_best_price(dir) end)
    active_strategy:set_settings(settings)
    active_strategy:set_order_manager(order_manager)
    active_strategy:set_script_dir(script_dir)
    active_strategy:set_position_manager(position_manager)
	
    -- Синхронизация с существующей позицией (только после полной инициализации)
    if active_strategy.sync_with_position then
        active_strategy:sync_with_position(position_manager, settings)
    end

    Logger.log(Logger.LEVELS.INFO, "Strategy initialized: %s", active_strategy.name)
    Logger.log(Logger.LEVELS.DEBUG, "Strategy on_update exists: %s", tostring(active_strategy.on_update))
    warmup_module.warmup_indicator(indicator, ds, atr_fn)

    if share_ns and settings.sec_code then
        Logger.log(Logger.LEVELS.INFO, "Saving history of %d bars to lua_share", ds:Size())
        for i = 1, ds:Size() do
            local trend, age, trendF, trendL, up, dn, raw = indicator.update(i, ds)
            if trend then
                local key = settings.sec_code .. "_" .. i
                share_ns[key] = {
                    finalTrend = trend,
                    age = age,
                    trendF = trendF,
                    trendL = trendL,
                    up = up,
                    dn = dn,
                    rawFlexed = raw,
                    timestamp = os.time()
                }
            end
        end
		share_ns[settings.sec_code .. "_RESET"] = true
		Logger.log(Logger.LEVELS.INFO, "Sent RESET signal for %s", settings.sec_code)
    end

    ds:SetUpdateCallback(on_update)
    Subscribe_Level_II_Quotes(settings.class_code, settings.sec_code)
    Logger.log(Logger.LEVELS.INFO, "Subscribed to quotes for %s:%s", settings.class_code, settings.sec_code)

    order_manager.init(position_manager, nil)
    order_manager.set_virtual_mode(VIRTUAL_TRADE)
    order_manager.load_existing_orders(settings.class_code, settings.sec_code, settings.account, settings.client_code)
    -- Принудительная синхронизация перед началом работы (чтобы стратегия видела реальную позицию)
    if not VIRTUAL_TRADE then
        Logger.log(Logger.LEVELS.INFO, "Performing initial sync before starting...")
        local ok, err = position_sync.sync(position_manager, settings, accounts_list, client_codes_list, VIRTUAL_TRADE, true, {
            on_reset = function()
                labels.clear_all()
                if ui_panel.update_open_position_display then ui_panel.update_open_position_display() end
            end,
            on_synced = function(new_dir, price, qty)
                labels.update_chart_labels(new_dir, price, 0)
                if ui_panel.update_open_position_display then ui_panel.update_open_position_display() end
            end
        })
        if not ok then
            Logger.log(Logger.LEVELS.ERROR, "Initial sync failed: %s", err)
        else
            Logger.log(Logger.LEVELS.INFO, "Initial sync completed successfully")
        end
    end

    -- Загрузка виртуальной позиции
    if VIRTUAL_TRADE and settings.persist_virtual_position then
        position_manager.load_from_file(script_dir, settings, VIRTUAL_TRADE)
    end

    sleep(2000)
    sync_real_position(true)

    Logger.log(Logger.LEVELS.INFO, "Before ui_panel.create, trading_enabled = %s", tostring(trading_enabled))
    local update_panel = ui_panel.create({
        get_contracts_list_callback = function(base, contract_type)
            return instrument_resolver.get_contracts_list(base, contract_type)
        end,
        on_instrument_changed = function()
            if update_instrument_from_resolver() then
                recreate_datasource()
            end
        end,
        position_manager = position_manager,
        order_manager = order_manager,
        settings = settings,
        on_recreate_callback = function() recreate_datasource() end,
        get_ds_callback = function() return ds end,
        accounts_list = accounts_list,
        client_codes_list = client_codes_list,
        trading_enabled = trading_enabled,
        VIRTUAL_TRADE = VIRTUAL_TRADE,
        get_virtual_mode = function() return VIRTUAL_TRADE end,
        stats = stats,
        available_strategies = strategy_manager.list(),
        on_close_position = force_close_position,
        set_trading_enabled = function(value)
            Logger.log(Logger.LEVELS.INFO, "set_trading_enabled called with value=%s, current trading_enabled=%s", tostring(value), tostring(trading_enabled))
            if not value and trading_enabled then
                Logger.log(Logger.LEVELS.INFO, "Cancelling all active orders due to trading disabled")
                order_manager.cancel_all_orders()
            end
            trading_enabled = value

            -- НОВАЯ СТРОКА: Оповещаем активную стратегию об изменении состояния AutoTrade
            if active_strategy and active_strategy.set_trading_enabled then
                active_strategy:set_trading_enabled(value)
            end

            if ui_panel.set_trading_enabled_state then
                ui_panel.set_trading_enabled_state(value)
            end
            -- При включении торговли принудительно вызываем on_update для текущего бара
            if value and ds and ds:Size() > 0 then
                last_size = ds:Size() - 1   -- имитируем новый бар
                on_update(ds:Size())
            end
        end,
        set_virtual_mode = function(value)
            local was_virtual = VIRTUAL_TRADE
            VIRTUAL_TRADE = value
            order_manager.set_virtual_mode(value)

            if value == false and was_virtual == true then
                sync_real_position(true)
            elseif value == true and was_virtual == false then
                local cur_pos, _, _, cur_qty, _ = position_manager.get()
                if cur_pos ~= 0 then
                    Logger.log(Logger.LEVELS.INFO, "Switching to VIRTUAL mode while real position exists (pos=%d, qty=%d). Resetting position manager.", cur_pos, cur_qty)
                    position_manager.reset()
                    labels.clear_all()
                end
                position_manager.load_from_file(script_dir, settings, VIRTUAL_TRADE)
                ui_panel.update_open_position_display()
            end
            config.save(settings, trading_enabled, VIRTUAL_TRADE, config_file)
        end,
        on_save_settings = function()
            config.save(settings, trading_enabled, VIRTUAL_TRADE, config_file)
        end,
        on_trailing_params_changed = function()
            local pos, entry, stop, qty, _ = position_manager.get()
            if pos ~= 0 then
                local current_price = get_best_price(-pos)
                local atr = atr_fn and atr_fn(ds:Size()) or nil
                if current_price and atr then
                    local new_stop = position_manager.update_trailing_stop(current_price, atr)
                    if new_stop then
                        cancel_stop_order(function(success)
                            if success then
                                send_stop_order_for_position()
                                labels.update_chart_labels(pos, entry, new_stop)
                                ui_panel.update_open_position_display()
                            end
                        end)
                    end
                end
            end
        end,
        -- НОВЫЕ ПАРАМЕТРЫ ДЛЯ ПРОВЕРКИ ЛИМИТОВ
        risk_manager = risk_manager,
        get_current_price = function() return get_best_price(0) end,
    })

    local last_sync_time = os.time()
    local last_limits_update = os.time()
    local last_label_cleanup = os.time()
    while true do
        if update_panel then update_panel() end
        if ui_panel.update_open_position_display then
            ui_panel.update_open_position_display()
        end

        local now = os.time()
        if now - last_sync_time >= 5 then
            sync_real_position(false)
            last_sync_time = now
        end

        if now - last_limits_update >= 5 then
            if ui_panel.update_limits_display then
                ui_panel.update_limits_display()
            end
            last_limits_update = now
        end

        -- НОВЫЙ БЛОК: очистка старых меток выхода (раз в 10 секунд)
        if now - last_label_cleanup >= 10 then
            labels.cleanup_old_labels()
            last_label_cleanup = now
        end

        sleep(1000)
    end
end	

function OnStop(flag)
    Logger.log(Logger.LEVELS.INFO, "AFCT script stopped")
    -- Сохранить виртуальную позицию перед выходом
    if VIRTUAL_TRADE and settings.persist_virtual_position then
        position_manager.save_to_file(script_dir, settings, VIRTUAL_TRADE)
    end
    stats.save()
    if order_manager.cancel_all_orders then
        order_manager.cancel_all_orders()
    end
    cancel_stop_order()
    if ui_panel.destroy then ui_panel.destroy() end
    if ds then ds:Close() end
end
