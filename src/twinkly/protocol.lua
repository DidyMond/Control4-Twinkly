-- ============================================================
-- twinkly/protocol.lua - protocollo REST Twinkly (PURO: Lua 5.1, nessun C4)
--
-- Interpreta le risposte e costruisce i corpi delle richieste. Le strutture
-- sono quelle documentate da xled-docs e verificate in sola lettura su un
-- dispositivo reale (fw 2.11.0): vedi docs/ARCHITECTURE.md. Tutto cio' che e'
-- opzionale resta nil se il firmware non lo da': nulla si assume dalla
-- lettera della famiglia firmware.
-- ============================================================

local json = require "lib.json"
local util = require "lib.util"

local M = {}

M.OK = 1000 -- codice applicativo di successo

-- ------------------------------------------------------------
-- Classificazione di una risposta HTTP
--   kind = "ok"           HTTP 2xx con JSON code 1000 (data = tabella)
--          "empty"        HTTP 204 o corpo vuoto: lista vuota, non un errore
--          "unauthorized" HTTP 401 (token invalido/scaduto)
--          "not_found"    HTTP 404 (endpoint assente su questo firmware; il testo del
--                         corpo varia: "Resource not found." o "This URI does not exist")
--          "app_error"    HTTP 2xx ma code != 1000 (1101, 1103, 1104, 1105...)
--          "bad_json"     HTTP 2xx con corpo non JSON
--          "http_error"   qualunque altro stato HTTP
-- ------------------------------------------------------------
function M.classify(status, body)
	status = tonumber(status) or 0
	body = body or ""
	local res = { status = status, body = body }

	if status == 401 then
		res.kind = "unauthorized"
		return res
	end
	if status == 404 then
		res.kind = "not_found"
		return res
	end
	if status < 200 or status >= 300 then
		res.kind = "http_error"
		return res
	end
	if status == 204 or body:match("^%s*$") then
		res.kind = "empty"
		res.data = {}
		return res
	end

	local data, err = json.decode(body)
	if type(data) ~= "table" then
		res.kind = "bad_json"
		res.err = err or "unexpected JSON value"
		return res
	end
	res.data = data
	res.app_code = tonumber(data.code)
	if res.app_code == nil or res.app_code == M.OK then
		res.kind = "ok"
	else
		res.kind = "app_error"
	end
	return res
end

-- Vero se la risposta e' un successo (incluso "vuoto").
function M.is_success(res)
	return res ~= nil and (res.kind == "ok" or res.kind == "empty")
end

-- Testo breve per i log, senza mai includere il corpo (potrebbe contenere token).
function M.describe(res)
	if not res then return "no response" end
	if res.kind == "transport" then return "transport error: " .. tostring(res.err) end
	local s = res.kind .. " (HTTP " .. tostring(res.status)
	if res.app_code then s = s .. ", code " .. tostring(res.app_code) end
	return s .. ")"
end

-- ------------------------------------------------------------
-- Identita' del dispositivo
-- ------------------------------------------------------------
-- gestalt: number_of_led, led_profile ("RGB"/"RGBW"), fw_family (assente = Gen I),
-- device_name, product_code, bytes_per_led, max_movies, ...
function M.parse_gestalt(data)
	data = data or {}
	local info = {
		name = data.device_name,
		model = data.product_code,
		led_count = tonumber(data.number_of_led),
		fw_family = data.fw_family,
		hw_id = data.hw_id,
		mac = data.mac,
		max_movies = tonumber(data.max_movies),
	}
	local profile = data.led_profile
	if type(profile) == "string" and profile ~= "" then
		info.led_profile = profile:upper()
	end
	-- "I" solo se la famiglia e' assente; qualunque famiglia presente (anche
	-- sconosciuta come "AB") e' trattata come Gen II e poi si sonda.
	if data.fw_family == nil then
		info.generation = "I"
	else
		info.generation = "II"
	end
	return info
end

function M.parse_fw_version(data)
	if type(data) == "table" and type(data.version) == "string" then
		return data.version
	end
	return nil
end

-- ------------------------------------------------------------
-- Modo (off / color / demo / effect / movie / playlist / rt)
-- ------------------------------------------------------------
function M.parse_mode(data)
	if type(data) ~= "table" or type(data.mode) ~= "string" then return nil end
	return {
		mode = data.mode,
		id = tonumber(data.id),
		unique_id = data.unique_id,
		name = data.name,
	}
end

-- Corpo di POST led/mode. `extra` aggiunge chiavi (es. effect_id).
function M.mode_body(mode, extra)
	local body = { mode = mode }
	for k, v in pairs(extra or {}) do body[k] = v end
	return body
end

-- ------------------------------------------------------------
-- Luminosita'
-- ------------------------------------------------------------
-- GET led/out/brightness -> {mode="enabled"|"disabled", value=0..100}.
-- Con mode "disabled" la luce e' a piena luminosita' qualunque sia il valore.
-- Restituisce la luminosita' effettiva 0..100 (o nil se illeggibile).
function M.parse_brightness(data)
	if type(data) ~= "table" then return nil end
	local value = tonumber(data.value)
	if data.mode == "disabled" then return 100 end
	if value == nil then return nil end
	return util.clamp(util.round(value), 0, 100)
end

-- Corpo di POST led/out/brightness (assoluto).
function M.brightness_body(percent)
	return { mode = "enabled", type = "A", value = util.clamp(util.round(percent), 0, 100) }
end

-- ------------------------------------------------------------
-- Colore (fw >= 2.7.1): GET led/color -> red/green/blue (+ hue/saturation/value;
-- sui dispositivi RGBW anche `white`). Il bianco si legge ma non si usa.
-- ------------------------------------------------------------
function M.parse_color(data)
	if type(data) ~= "table" then return nil end
	local r, g, b = tonumber(data.red), tonumber(data.green), tonumber(data.blue)
	if r == nil or g == nil or b == nil then return nil end
	return {
		r = util.clamp(util.round(r), 0, 255),
		g = util.clamp(util.round(g), 0, 255),
		b = util.clamp(util.round(b), 0, 255),
		white = tonumber(data.white),
	}
end

-- Corpo di POST led/color (RGB). `white` si aggiunge solo se richiesto esplicitamente.
function M.color_body(r, g, b, white)
	local body = {
		red = util.clamp(util.round(r), 0, 255),
		green = util.clamp(util.round(g), 0, 255),
		blue = util.clamp(util.round(b), 0, 255),
	}
	if white ~= nil then body.white = util.clamp(util.round(white), 0, 255) end
	return body
end

-- Corpi del fallback "single-frame movie" (fw < 2.7.1)
function M.movie_config_body(led_count)
	return { frame_delay = 1, frames_number = 1, leds_number = led_count }
end

-- ------------------------------------------------------------
-- Movies (GET movies, fw >= 2.5.6) ed effetti di fabbrica (GET led/effects)
-- ------------------------------------------------------------
-- GET movies -> { movies = [ {id, unique_id, name, ...} ], max_movies, ... }. Lista vuota/assente = nessun movie.
-- Restituisce [ {id, uid, name} ] nell'ordine del dispositivo.
function M.parse_movies(data)
	local out = {}
	if type(data) ~= "table" or type(data.movies) ~= "table" then return out end
	for _, m in ipairs(data.movies) do
		if type(m) == "table" and tonumber(m.id) ~= nil then
			out[#out + 1] = { id = tonumber(m.id), uid = type(m.unique_id) == "string" and m.unique_id or nil,
				name = type(m.name) == "string" and m.name or nil }
		end
	end
	return out
end

-- GET led/effects -> { effects_number = N, unique_ids = [...] }: solo conteggio e UUID, nessun nome.
-- Restituisce [ {id, uid} ] con id 0-based.
function M.parse_effects(data)
	local out = {}
	if type(data) ~= "table" then return out end
	local uids = type(data.unique_ids) == "table" and data.unique_ids or {}
	local n = tonumber(data.effects_number) or #uids
	for i = 1, n do
		out[#out + 1] = { id = i - 1, uid = type(uids[i]) == "string" and uids[i] or nil }
	end
	return out
end

-- GET led/effects/current: `effect_id` (documentato) oppure `preset_id` (visto su fw 2.11.0) + `unique_id`.
function M.parse_effect_current(data)
	if type(data) ~= "table" then return nil end
	local id = tonumber(data.effect_id)
	if id == nil then id = tonumber(data.preset_id) end
	if id == nil and type(data.unique_id) ~= "string" then return nil end
	return { id = id, uid = type(data.unique_id) == "string" and data.unique_id or nil }
end

-- Corpi delle scritture di selezione. Le chiavi di scrittura non sono tutte verificate su hardware:
-- il chiamante prova le varianti in ordine.
function M.movie_select_body(id) return { id = id } end
function M.effect_select_body(key, id) return { [key] = id } end

-- ------------------------------------------------------------
-- Timer del dispositivo (time_on / time_off in secondi dalla mezzanotte, -1 = disattivo)
-- ------------------------------------------------------------
function M.parse_timer(data)
	if type(data) ~= "table" then return nil end
	local on, off = tonumber(data.time_on), tonumber(data.time_off)
	if on == nil or off == nil then return nil end
	local t = { time_on = on, time_off = off, time_now = tonumber(data.time_now), tz = data.tz }
	t.enabled = on >= 0 and off >= 0
	if t.enabled then
		t.text = util.hhmm(on) .. " -> " .. util.hhmm(off)
	else
		t.text = "Disabled"
	end
	return t
end

-- Corpo di POST timer che disattiva il timer del dispositivo (formato di xled: time_on/off = -1 e l'ora
-- corrente del dispositivo, letta da GET timer: nessun orologio del controller di mezzo).
function M.timer_disable_body(time_now)
	return { time_on = -1, time_off = -1, time_now = math.floor(tonumber(time_now) or 0) }
end

-- ------------------------------------------------------------
-- summary (fw >= 2.5.6): led_mode + timer + filters[] in una chiamata.
-- filters = [{filter="brightness", config={value=0..100, mode="enabled"|"disabled"}}, ...]
-- ------------------------------------------------------------
function M.parse_summary(data)
	if type(data) ~= "table" then return nil end
	local s = { mode = M.parse_mode(data.led_mode), timer = M.parse_timer(data.timer),
		color = M.parse_color(data.color) }
	if type(data.filters) == "table" then
		for _, f in ipairs(data.filters) do
			if type(f) == "table" and f.filter == "brightness" and type(f.config) == "table" then
				s.brightness = M.parse_brightness(f.config)
			end
		end
	end
	return s
end

return M
