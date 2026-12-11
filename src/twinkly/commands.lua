-- ============================================================
-- twinkly/commands.lua - ExecuteCommand: azioni di Composer e comandi di programmazione
--
-- Le azioni (<actions> in driver.xml) arrivano come LUA_ACTION con
-- tParams.ACTION = nome del comando; i comandi di programmazione arrivano
-- con il loro nome (quello di <command><name>, con gli spazi). Qui si trattano
-- allo stesso modo: il nome si normalizza in MAIUSCOLO_CON_UNDERSCORE.
-- ============================================================

local log = require "lib.log"
local util = require "lib.util"

local TAG = "CMD"

local M = {}

-- "Select Effect By ID" -> "SELECT_EFFECT_BY_ID"
local function normalize(name)
	return (tostring(name):upper():gsub("[%s%-]+", "_"))
end

-- Parametro per nome, senza badare a maiuscole/minuscole o agli spazi
local function param(params, name)
	if type(params) ~= "table" then return nil end
	if params[name] ~= nil then return params[name] end
	local want = normalize(name)
	for k, v in pairs(params) do
		if normalize(k) == want then return v end
	end
	return nil
end

-- ctx: device (twinkly.device); ctx.device.effects e' la galleria
function M.new(ctx)
	local self = {}
	local effects = ctx.device.effects

	local handlers = {
		REFRESH_STATUS = function()
			log.info(TAG, "refresh requested")
			ctx.device:refresh()
		end,
		RECONNECT = function()
			log.info(TAG, "reconnect requested")
			ctx.device:reset()
		end,
		-- Cerca il Twinkly in rete (discovery UDP e scansione della sottorete, solo letture) e aggiorna l'IP
		FIND_TWINKLY = function()
			if ctx.healing then ctx.healing:find_now() end
		end,
		DUMP_STATE = function()
			log.info(TAG, ctx.device:describe())
		end,
		-- L'XML degli Extras che il driver manda al proxy (per confrontarlo con il Navigator)
		-- Rimanda al proxy has_extras, la configurazione e lo stato (utile con la UI gia' aperta)
		RESEND_EXTRAS = function()
			if not ctx.extras then return end
			ctx.extras:publish_setup()
			ctx.extras:publish_state()
		end,
		DUMP_EXTRAS = function()
			if ctx.extras then log.info(TAG, ctx.extras:describe()) end
			if ctx.proxy_caps then
				local ok, text = pcall(ctx.proxy_caps)
				log.info(TAG, ok and text or ("proxy capabilities unavailable: " .. tostring(text)))
			end
		end,
		-- Comando di programmazione: rampa di luminosita' con durata in secondi. Utile anche perche' il campo
		-- "Ramp Rate" dell'azione Set Brightness di Composer dipende dalle capability del proxy.
		RAMP_BRIGHTNESS = function(params)
			local level = util.to_number(param(params, "Level"))
			local seconds = util.to_number(param(params, "Seconds"))
			if level == nil or seconds == nil then
				log.warn(TAG, "RAMP_BRIGHTNESS needs numeric Level and Seconds")
				return
			end
			log.info(TAG, string.format("ramp brightness to %d over %d s", level, seconds))
			ctx.device:set_brightness(level, seconds * 1000)
		end,

		-- Effetti, movies e modi
		SELECT_EFFECT = function(params)
			effects:select_label(param(params, "Effect"))
		end,
		SELECT_EFFECT_BY_ID = function(params)
			effects:select_id(param(params, "ID"))
		end,
		NEXT_MOVIE = function() effects:step_movie(1) end,
		PREVIOUS_MOVIE = function() effects:step_movie(-1) end,
		RANDOM_MOVIE = function() effects:random_movie() end,
		NEXT_EFFECT = function() effects:step(1) end,
		PREVIOUS_EFFECT = function() effects:step(-1) end,
		SET_MODE = function(params)
			effects:set_mode(param(params, "Mode"))
		end,
		REFRESH_EFFECTS = function()
			log.info(TAG, "refresh effects requested")
			effects:refresh()
		end,
		-- Scrive sul dispositivo: solo su richiesta esplicita dell'utente
		DISABLE_DEVICE_TIMER = function()
			ctx.device:disable_timer()
		end,
	}

	function self.execute(command, params)
		if command == "LUA_ACTION" then
			command = type(params) == "table" and params.ACTION or nil
		end
		local fn = command and handlers[normalize(command)]
		if not fn then
			log.debug(TAG, "unknown command: " .. tostring(command))
			return false
		end
		log.debug(TAG, "command " .. tostring(command))
		fn(params)
		return true
	end

	return self
end

return M
