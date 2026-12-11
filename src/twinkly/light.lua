-- ============================================================
-- twinkly/light.lua - mappatura Light V2 <-> dispositivo
--
--   proxy -> driver:  handle(command, params)   (ReceivedFromProxy, binding 5001)
--   driver -> proxy:  send(command, params)     (C4:SendToProxy(5001, cmd, params, "NOTIFY"))
--
-- Regole (docs/ARCHITECTURE.md):
--   * la luminosita' passa dall'API Brightness Target (SET_BRIGHTNESS_TARGET,
--     LIGHT_BRIGHTNESS_CHANGED); mai LIGHT_LEVEL (sconsigliato dal 3.3.0);
--   * il proxy parte "online": si notifica lo stato vero appena noto e a ogni
--     riconnessione, con la luminosita' attuale;
--   * i nomi dei parametri del proxy non sono tutti documentati (a volte con spazi,
--     a volte con underscore): si provano piu' alias e a Trace si logga tutto quello
--     che arriva, cosi' si possono confermare su un controller vero.
-- ============================================================

local log = require "lib.log"
local util = require "lib.util"

local TAG = "LIGHT"

local M = {}
M.__index = M

-- Alias dei parametri di SET_BRIGHTNESS_TARGET (percentuale 0..100)
local BRIGHTNESS_KEYS = {
	"LIGHT_BRIGHTNESS_TARGET", "LIGHT BRIGHTNESS TARGET",
	"LIGHT_BRIGHTNESS_TARGET_PERCENT", "LIGHT BRIGHTNESS TARGET PERCENT",
	"LEVEL", -- percorso legacy senza supports_target
}

-- Alias dei parametri di SET_COLOR_TARGET: i nomi con spazi sono quelli della doc pubblica, quelli con
-- underscore sono quelli visti sul campo (altri driver Control4 e pyControl4).
local COLOR_X_KEYS = { "LIGHT_COLOR_TARGET_X", "LIGHT COLOR TARGET X", "LIGHT_COLOR_TARGET_X_CIE_1931" }
local COLOR_Y_KEYS = { "LIGHT_COLOR_TARGET_Y", "LIGHT COLOR TARGET Y", "LIGHT_COLOR_TARGET_Y_CIE_1931" }
-- Scarto massimo in xy per considerare "lo stesso colore" quello che il proxy rimanda (arrotondamenti a 4-6 decimali)
local SAME_XY = 0.002
local COLOR_MODE_KEYS = { "LIGHT_COLOR_TARGET_MODE", "LIGHT COLOR TARGET MODE", "LIGHT_COLOR_TARGET_COLOR_MODE" }
local RATE_KEYS = { "RATE", "TIME" }

-- Massima durata di rampa dichiarata al proxy (ms) quando la rampa emulata e' attiva
M.RAMP_RATE_MAX_MS = 30000

-- opts: device, color (twinkly.color), send = function(command, params)
function M.new(opts)
	return setmetatable({
		device = opts.device,
		color = opts.color,
		send = opts.send,
		last_level = nil,
		last_color = nil,
		dimmer_cap = true,  -- come dichiarato in driver.xml
		color_cap = true,
	}, M)
end

-- Parametri come testo, con chiavi ordinate (per il log).
local function describe_params(params)
	if type(params) ~= "table" then return "-" end
	local keys = {}
	for k in pairs(params) do keys[#keys + 1] = tostring(k) end
	table.sort(keys)
	if #keys == 0 then return "-" end
	local out = {}
	for _, k in ipairs(keys) do out[#out + 1] = k .. "=" .. tostring(params[k]) end
	return table.concat(out, " ")
end

-- ------------------------------------------------------------
-- proxy -> driver
-- ------------------------------------------------------------
function M:handle(command, params)
	-- tutto quello che il proxy manda, con i nomi veri dei parametri: serve a confermare i nomi veri
	log.trace(TAG, "proxy command " .. tostring(command) .. " params: " .. describe_params(params))
	-- Driver sospeso (albero via da ore): i comandi alla luce NON lo risvegliano, altrimenti un "spegni/accendi tutte le
	-- luci" (scena, voce, routine) farebbe ripartire ogni volta la riconnessione. Si riprende con Find Twinkly.
	if self.device.dormant then
		log.debug(TAG, "light command ignored, the driver is suspended (use Find Twinkly to resume): " .. tostring(command))
	end

	-- RAMP_TO_LEVEL (LEVEL/TIME) e' il comando legacy di rampa: con supports_target il proxy manda
	-- SET_BRIGHTNESS_TARGET, ma se una capability lo facesse arrivare lo si tratta allo stesso modo
	if command == "SET_BRIGHTNESS_TARGET" or command == "RAMP_TO_LEVEL" then
		local raw, key = util.param(params, BRIGHTNESS_KEYS)
		local level = util.to_number(raw)
		if level == nil then
			log.warn(TAG, "SET_BRIGHTNESS_TARGET without a readable level; params: " .. describe_params(params))
			return
		end
		local rate = util.to_number((util.param(params, RATE_KEYS)))
		log.debug(TAG, string.format("brightness target %s rate %s (from %s)", tostring(level), tostring(rate),
			tostring(key)))
		self.device:set_brightness(level, rate)

	elseif command == "DYNAMIC_ON" or command == "ON" then
		-- "ON" e' quello che manda il proxy per il comando On di Programming (visto sul campo, senza parametri,
		-- con la capability on_off); "OFF" e' il suo simmetrico, da confermare
		self.device:turn_on()

	elseif command == "DYNAMIC_OFF" or command == "OFF" then
		self.device:turn_off()

	elseif command == "TOGGLE" then
		self.device:toggle()

	elseif command == "SET_COLOR_TARGET" then
		self:handle_color_target(params)

	elseif command == "RAMP_SCENE_UP" or command == "RAMP_SCENE_DOWN" then
		-- Advanced Lighting Scenes (reduced_als_support): rampa "finche' non si dice stop"
		log.info(TAG, string.format("scene ramp %s (%s)", command == "RAMP_SCENE_UP" and "up" or "down",
			describe_params(params)))
		self.device:scene_ramp(command == "RAMP_SCENE_UP")

	elseif command == "STOP_SCENE_RAMP" or command == "STOP_RAMP_SCENE" then
		log.info(TAG, "scene ramp stop (" .. describe_params(params) .. ")")
		self.device:scene_ramp_stop()

	elseif tostring(command):find("SCENE", 1, true) then
		-- con reduced_als_support la scena arriva come SET_BRIGHTNESS_TARGET / SET_COLOR_TARGET: il resto (sincronizzazioni,
		-- PUSH_SCENE...) non serve. Si registra a Info per vedere cosa manda il proxy.
		log.info(TAG, "scene command ignored: " .. tostring(command) .. " (" .. describe_params(params) .. ")")

	else
		-- ritmi di click/hold, preset, gruppi, bottoni... non si applicano a un Twinkly
		log.debug(TAG, "proxy command ignored: " .. tostring(command))
	end
end

-- Colore pieno (xy -> RGB). La temperatura di colore (modo 1) non e' supportata: l'albero non segue la curva
-- circadiana, quindi un driver circadiano gli manda solo la luminosita'.
function M:handle_color_target(params)
	local mode = util.to_number((util.param(params, COLOR_MODE_KEYS))) or 0
	if mode == 1 then
		log.info(TAG, "colour temperature (CCT) target ignored: not supported; params: " .. describe_params(params))
		return
	end
	local x = util.to_number((util.param(params, COLOR_X_KEYS)))
	local y = util.to_number((util.param(params, COLOR_Y_KEYS)))
	if x == nil or y == nil then
		log.warn(TAG, "SET_COLOR_TARGET without readable x/y; params: " .. describe_params(params))
		return
	end
	local r, g, b = self.color:xy_to_rgb(x, y)
	if not r then
		log.warn(TAG, string.format("colour xy(%s, %s) cannot be converted to RGB", tostring(x), tostring(y)))
		return
	end
	log.debug(TAG, string.format("colour target xy(%.4f, %.4f) -> rgb(%d, %d, %d)", x, y, r, g, b))
	-- La finestra colori del Navigator/app rimanda il colore che aveva all'apertura quando si preme Annulla: per
	-- l'albero sarebbe una scelta e lo porterebbe in modo Colore (luce fissa) interrompendo il movie/effetto. Se il
	-- bersaglio coincide con il colore che il proxy sta gia' mostrando e l'albero non e' in modo Colore, non e' una
	-- scelta dell'utente: si ignora.
	local mode = self.device.state.mode
	if self.last_xy and mode ~= "color" and math.abs(x - self.last_xy[1]) <= SAME_XY and
		math.abs(y - self.last_xy[2]) <= SAME_XY then
		log.info(TAG, string.format("colour target xy(%.4f, %.4f) equals the colour already shown: ignored " ..
			"(the colour page restoring it on Cancel); the Twinkly stays in %s mode", x, y, tostring(mode)))
		return
	end
	self.device:set_color(r, g, b)
end

-- ------------------------------------------------------------
-- driver -> proxy (callback del device)
-- ------------------------------------------------------------
function M:on_online(online)
	if not online then self.last_level = nil end
	self.send("ONLINE_CHANGED", { STATE = online and "true" or "false" })
end

function M:on_state(snapshot, forced)
	if not snapshot.online then return end
	local level = snapshot.level
	if forced or level ~= self.last_level then
		self.last_level = level
		self.send("LIGHT_BRIGHTNESS_CHANGED", { LIGHT_BRIGHTNESS_CURRENT = level })
		log.debug(TAG, "brightness reported to proxy: " .. tostring(level))
	end

	-- colore: l'ultimo noto (negli effetti/movie il colore "corrente" non esiste); solo se cambia o se forzato
	local c = snapshot.color
	if c and self.color and (forced or not self.last_color or c[1] ~= self.last_color[1]
		or c[2] ~= self.last_color[2] or c[3] ~= self.last_color[3]) then
		local x, y = self.color:rgb_to_xy(c[1], c[2], c[3])
		if x then
			self.last_color = { c[1], c[2], c[3] }
			self.last_xy = { x, y }
			self.send("LIGHT_COLOR_CHANGED", {
				LIGHT_COLOR_CURRENT_X = string.format("%.4f", x),
				LIGHT_COLOR_CURRENT_Y = string.format("%.4f", y),
				LIGHT_COLOR_CURRENT_COLOR_MODE = "0",
			})
			log.debug(TAG, string.format("colour reported to proxy: rgb(%d,%d,%d) -> xy(%.4f,%.4f)", c[1], c[2], c[3], x, y))
		end
	end
end

-- Inizio di una rampa emulata: il Navigator anima il cursore fino alla destinazione.
function M:on_ramp(from, to, duration_ms)
	self.send("LIGHT_BRIGHTNESS_CHANGING", {
		LIGHT_BRIGHTNESS_CURRENT = from,
		LIGHT_BRIGHTNESS_TARGET = to,
		RATE = duration_ms,
	})
	self.last_level = to
end

-- Con "Ramp Emulation" spenta la luminosita' e' istantanea: si dichiara rate massimo 0.
function M:on_ramp_setting(enabled)
	self.send("DYNAMIC_CAPABILITIES_CHANGED", { brightness_rate_max = enabled and tostring(M.RAMP_RATE_MAX_MS) or "0" })
end

-- driver.xml dichiara dimmer e colore (true). Si notifica solo cio' che cambia rispetto a quanto dichiarato;
-- supports_color e supports_color_correlated_temperature viaggiano insieme (lo chiede la doc, altrimenti i preset
-- di colore del proxy possono cambiare modo da soli). Il CCT e' sempre false.
function M:on_caps(caps, color_available)
	local changes = {}
	local dimmer = caps.brightness ~= false
	if dimmer ~= self.dimmer_cap then
		self.dimmer_cap = dimmer
		changes.dimmer = dimmer and "true" or "false"
	end
	local colour = color_available == true
	if colour ~= self.color_cap then
		self.color_cap = colour
		changes.supports_color = colour and "true" or "false"
		changes.supports_color_correlated_temperature = "false"
	end
	if next(changes) then self.send("DYNAMIC_CAPABILITIES_CHANGED", changes) end
end

return M
