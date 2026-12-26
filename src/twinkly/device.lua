-- ============================================================
-- twinkly/device.lua - stato del Twinkly, probing, polling, comandi
--
-- E' l'unica fonte di verita' dello stato noto. light.lua lo traduce in notifiche
-- per il proxy; qui non c'e' nulla di Control4 a parte i timer (lib/timer).
--
-- Ciclo di vita:
--   start() -> connect(): gestalt -> fw/version -> led/mode (login+verify) ->
--              led/out/brightness -> summary  ==> ONLINE, polling
--   3 errori di rete consecutivi mentre e' online -> OFFLINE, riconnessione con
--   backoff 5 s, 10 s, 20 s... tetto 5 min, jitter +/-20 %.
--
-- Le capacita' si SONDANO (un 404 abbassa la capability), non si deducono dalla
-- famiglia firmware: la famiglia "AB" del dispositivo di prova non e' documentata.
--
-- Callback (tutte opzionali) in opts.handlers:
--   on_status(text)  "Connecting" | "Online" | "Offline" | "Auth Failed" | "Contention" | "Unsupported"
--   on_online(bool)
--   on_state(snapshot, forced)   snapshot = { online, mode, on, brightness, level }
--   on_info(info)    nome, modello, firmware, generazione, LED, profilo, timer
--   on_caps(caps, color_available)   caps = { brightness, summary, color }
--   on_ramp(from, to, ms)   inizio di una rampa di luminosita' emulata (LIGHT_BRIGHTNESS_CHANGING)
-- ============================================================

local log = require "lib.log"
local util = require "lib.util"
local timer = require "lib.timer"
local protocol = require "twinkly.protocol"
local color = require "twinkly.color"
local ramp = require "twinkly.ramp"
local Effects = require "twinkly.effects"
local discovery = require "twinkly.discovery"

local TAG = "DEVICE"

local M = {}
M.__index = M

local FAILURES_TO_OFFLINE = 3
local BACKOFF_BASE_MS = 5000
local BACKOFF_MAX_MS = 300000
local CONFIRM_DELAY_MS = 500
local DEFAULT_POLL_S = 10
local ON_LEVEL_DEFAULT = 100
local LOST_AFTER = 3     -- tentativi di connessione senza risposta prima di segnalare on_lost (IP forse cambiato)
-- Dopo tanto tempo senza alcuna risposta di rete (un albero tolto per la stagione) si smette di riprovare da soli:
-- ogni tentativo e' rumore sulla rete. Si riparte con un comando alla luce, Reconnect/Refresh/Find Twinkly o un IP nuovo.
local DORMANT_AFTER_MS = 2 * 3600 * 1000

-- opts: client, auth, persist = { get = fn(key), set = fn(key, value) }, handlers, rand
function M.new(opts)
	local self = setmetatable({
		client = opts.client,
		auth = opts.auth,
		persist = opts.persist or { get = function() return nil end, set = function() end },
		handlers = opts.handlers or {},
		rand = opts.rand or math.random,
		now = opts.now or function() return 0 end,   -- millisecondi; senza orologio non c'e' mai sospensione
		running = false,
		gen = 0,
		poll_s = DEFAULT_POLL_S,
		status = nil,
		fail_count = 0,
		backoff_level = 0,
		polling = false,
		timer_warned = false,
		info = {},
		caps = { brightness = true, summary = true, color = false },
		ramp_enabled = true,
		restore_on_state = true,  -- alla riaccensione ignora il colore "On" che il proxy manda insieme alla luminosita'
		on_window = false,
		color_fallback = false,   -- fallback single-frame per fw < 2.7.1 (spento di default)
		ramp_id = 0,
		ramping = false,
		state = { online = false },
	}, M)
	self.effects = Effects.new(self)
	return self
end

-- ------------------------------------------------------------
-- Utilita' interne
-- ------------------------------------------------------------
local function fire(self, name, ...)
	local fn = self.handlers[name]
	if fn then
		local ok, err = pcall(fn, ...)
		if not ok then log.unhandled(TAG, "error in handler " .. name .. ": " .. tostring(err)) end
	end
end

-- Per i moduli che vivono dentro il device (effects): stesso meccanismo degli handler
function M:emit(name, ...)
	fire(self, name, ...)
end

function M:set_status(text)
	if self.status == text then return end
	self.status = text
	fire(self, "on_status", text)
end

-- Fotografia dello stato per light.lua. `level` e' quello che vede il proxy (0 se spenta).
function M:snapshot()
	local s = self.state
	local brightness = s.brightness
	local level = 0
	if s.online and s.on then
		level = brightness or 100
	end
	return { online = s.online == true, mode = s.mode, on = s.on, brightness = brightness, level = level,
		color = s.color and { s.color[1], s.color[2], s.color[3] } or nil }
end

local function notify_state(self, forced)
	fire(self, "on_state", self:snapshot(), forced)
end

function M:is_online()
	return self.state.online == true
end

-- Notifica lo stato corrente a light.lua (per i moduli interni)
function M:notify(forced)
	notify_state(self, forced)
end

function M:get_info()
	return self.info
end

-- Identita' stabile del Twinkly (MAC), ricordata fra un riavvio e l'altro: serve a ritrovarlo se cambia IP
function M:identity()
	if self.known_id then return self.known_id end
	local saved = self.persist.get("device_id")
	if type(saved) == "string" and saved ~= "" then return saved end
	return nil
end

function M:note_identity(info)
	local id = discovery.identity(info)
	if not id then return end
	local saved = self.persist.get("device_id")
	if type(saved) == "string" and saved ~= "" and saved ~= id then
		log.warn(TAG, string.format("this is a different Twinkly than before (id %s, was %s): remembering the new one",
			id, saved))
	end
	if saved ~= id then self.persist.set("device_id", id) end
	self.known_id = id
end

-- Chiama il client con il guard della "generazione" (stop/reset invalidano le callback in volo)
-- e la contabilita' degli errori di rete.
function M:call(req, cb)
	local gen = self.gen
	self.client:request(req, function(res)
		if gen ~= self.gen then return end
		if res.kind ~= "dropped" then self:account(res) end
		cb(res)
	end)
end

local function is_network_failure(res)
	return res.kind == "transport" or (res.kind == "auth_failed")
end

-- Dopo FAILURES_TO_OFFLINE fallimenti consecutivi di una richiesta, da online, si va offline.
function M:account(res)
	if not self.state.online then return end
	if is_network_failure(res) then
		self.fail_count = self.fail_count + 1
		if res.kind == "auth_failed" then
			self:set_status(res.err == "contention" and "Contention" or "Auth Failed")
		end
		log.debug(TAG, string.format("request failed (%s), %d/%d", protocol.describe(res),
			self.fail_count, FAILURES_TO_OFFLINE))
		if self.fail_count >= FAILURES_TO_OFFLINE then
			self:go_offline(res.kind == "auth_failed" and ("auth: " .. tostring(res.err)) or "network")
		end
	else
		self.fail_count = 0
	end
end

-- ------------------------------------------------------------
-- Connessione e probing
-- ------------------------------------------------------------
function M:start()
	if self.running then return end
	self.running = true
	self.gen = self.gen + 1
	self.state = { online = false }
	self:connect()
end

function M:stop()
	self.running = false
	self.gen = self.gen + 1
	self.ramp_id = self.ramp_id + 1
	self.ramping = false
	self:cancel_timers()
	self.client:clear("cleared")
	self.polling = false
	self.state.online = false
end

-- Cambio di IP/porta: si riparte da zero (il token vale solo per quel dispositivo).
function M:reset()
	local was_running = self.running
	self:stop()
	self.auth:reset()
	self.info = {}
	self.caps = { brightness = true, summary = true, color = false }
	self.color_has_white = false
	self.backoff_level = 0
	self.fail_count = 0
	self.unreachable_streak = 0
	self.unreachable_since = nil
	self.dormant = false
	self.timer_warned = false
	self.state = { online = false }
	fire(self, "on_online", false)
	self:set_status("Offline")
	if was_running then self:start() end
end

function M:cancel_timers()
	if self.poll_timer then self.poll_timer:cancel() self.poll_timer = nil end
	if self.reconnect_timer then self.reconnect_timer:cancel() self.reconnect_timer = nil end
	if self.confirm_timer then self.confirm_timer:cancel() self.confirm_timer = nil end
	if self.ramp_timer then self.ramp_timer:cancel() self.ramp_timer = nil end
	if self.on_window_timer then self.on_window_timer:cancel() self.on_window_timer = nil end
	self.on_window = false
	self:close_off_window()
end

function M:connect()
	if not self.running then return end
	self:cancel_timers()
	self:set_status("Connecting")
	log.info(TAG, "connecting")
	local gen = self.gen

	local function fail(kind, status)
		if gen ~= self.gen then return end
		if status then self:set_status(status) end
		self:schedule_reconnect(kind)
	end

	-- 1. gestalt (senza token): identita' e conferma che e' un Twinkly
	self:call({ method = "GET", path = "gestalt", authed = false, priority = 2 }, function(res)
		if res.kind == "transport" then return fail("unreachable", "Offline") end
		if res.kind ~= "ok" then
			log.warn(TAG, "gestalt not usable (" .. protocol.describe(res) .. "): not a supported Twinkly API")
			return fail("unsupported", "Unsupported")
		end
		local info = protocol.parse_gestalt(res.data)
		for k, v in pairs(info) do self.info[k] = v end
		self:note_identity(info)
		log.info(TAG, string.format("device: model=%s family=%s leds=%s profile=%s", tostring(info.model),
			tostring(info.fw_family or "none"), tostring(info.led_count), tostring(info.led_profile)))

		-- 2. versione firmware (informativa: non blocca)
		self:call({ method = "GET", path = "fw/version", authed = false, priority = 2 }, function(fw)
			if fw.kind == "transport" then return fail("unreachable", "Offline") end
			if fw.kind == "ok" then self.info.fw = protocol.parse_fw_version(fw.data) end
			fire(self, "on_info", self.info)

			-- 3. modo (richiede il login: un 401/assenza di token fa login+verify)
			self:call({ method = "GET", path = "led/mode", priority = 2 }, function(mres)
				if mres.kind == "transport" then return fail("unreachable", "Offline") end
				if mres.kind == "auth_failed" then
					if mres.err == "contention" then return fail("contention", "Contention") end
					if mres.err == "transport" then return fail("unreachable", "Offline") end
					return fail("auth", "Auth Failed")
				end
				if mres.kind ~= "ok" then
					log.warn(TAG, "led/mode not usable (" .. protocol.describe(mres) .. ")")
					return fail("unsupported", "Unsupported")
				end
				local mode = protocol.parse_mode(mres.data)
				if not mode then
					log.warn(TAG, "led/mode answered without a mode")
					return fail("unsupported", "Unsupported")
				end

				-- 4. luminosita' (se 404 il dispositivo e' on/off)
				self:call({ method = "GET", path = "led/out/brightness", priority = 2 }, function(bres)
					if bres.kind == "transport" then return fail("unreachable", "Offline") end
					local brightness
					if bres.kind == "ok" then
						self.caps.brightness = true
						brightness = protocol.parse_brightness(bres.data)
					elseif bres.kind == "not_found" then
						self.caps.brightness = false
						log.info(TAG, "led/out/brightness not supported on this firmware: on/off only")
					end

					-- 5. summary (una chiamata sola per il polling, se c'e')
					self:call({ method = "GET", path = "summary", priority = 2 }, function(sres)
						if sres.kind == "transport" then return fail("unreachable", "Offline") end
						local s
						if sres.kind == "ok" then
							s = protocol.parse_summary(sres.data)
							self.caps.summary = s ~= nil and s.mode ~= nil
							if s and s.timer then self:note_timer(s.timer) end
						else
							self.caps.summary = false
						end

						local function go_online(col)
							log.info(TAG, string.format("capabilities: brightness=%s summary=%s color=%s",
								tostring(self.caps.brightness), tostring(self.caps.summary), tostring(self.caps.color)))
							fire(self, "on_caps", self.caps, self:color_available())

							-- ONLINE
							self.fail_count = 0
							self.backoff_level = 0
							self.unreachable_streak = 0
							self.unreachable_since = nil
							self.dormant = false
							self.state.online = true
							self.state.mode = nil
							self.state.brightness = nil
							self.state.color = self:load_color("last_color")
							self.pending_color = self:load_color("pending_color")
							self.resume_brightness = util.to_number(self.persist.get("resume_brightness"))
							self:apply_observed(mode, brightness, true, col)
							self:set_status("Online")
							fire(self, "on_online", true)
							notify_state(self, true)
							log.info(TAG, "online")
							self:schedule_poll()
							self.effects:on_online()
						end

						-- 6. colore (fw >= 2.7.1): lo dice il summary; altrimenti si prova led/color (404 = assente)
						if s and s.color then
							self.caps.color = true
							return go_online(s.color)
						end
						self:call({ method = "GET", path = "led/color", priority = 2 }, function(cres)
							if cres.kind == "transport" then return fail("unreachable", "Offline") end
							local col
							if cres.kind == "ok" then col = protocol.parse_color(cres.data) end
							self.caps.color = col ~= nil
							go_online(col)
						end)
					end)
				end)
			end)
		end)
	end)
end

function M:schedule_reconnect(kind)
	if not self.running then return end
	local was_online = self.state.online
	self.state.online = false
	if was_online then fire(self, "on_online", false) end

	-- da quanto tempo non risponde NULLA sulla rete (autenticazione, contesa ecc. non contano: il dispositivo c'e')
	local silent = kind == "unreachable" or kind == "network"
	if silent then
		self.unreachable_streak = (self.unreachable_streak or 0) + 1
		self.unreachable_since = self.unreachable_since or self.now()
	else
		self.unreachable_streak = 0
		self.unreachable_since = nil
	end
	if silent and self.unreachable_streak >= LOST_AFTER and self.now() - self.unreachable_since >= DORMANT_AFTER_MS then
		self.dormant = true
		self.state.online = false
		self:set_status("Offline")
		log.warn(TAG, "no answer from the Twinkly for 2 hours: automatic reconnection stopped. It resumes when you use the " ..
			"light, run Reconnect, Refresh Status or Find Twinkly, or change IP Address")
		return
	end

	local base = math.min(BACKOFF_BASE_MS * (2 ^ self.backoff_level), BACKOFF_MAX_MS)
	local delay = util.jitter(base, 0.2, self.rand)
	-- in contesa col token e' inutile ritentare prima che finisca la pausa dei login (si eviterebbero due richieste a vuoto)
	if self.auth:is_blocked() then
		delay = math.max(delay, self.auth:blocked_for() * 1000 + 500)
	end
	self.backoff_level = self.backoff_level + 1
	log.info(TAG, string.format("not connected (%s): retrying in %.1f s", tostring(kind), delay / 1000))
	if self.reconnect_timer then self.reconnect_timer:cancel() end
	self.reconnect_timer = timer.after(delay, function()
		self.reconnect_timer = nil
		self:connect()
	end)
	-- Nessuna risposta di rete da piu' tentativi: l'IP potrebbe essere cambiato (si decide fuori, in healing.lua).
	-- In fondo: il gestore puo' riavviare il device e non deve trovare un timer di riconnessione "vecchio".
	if silent and self.unreachable_streak >= LOST_AFTER then fire(self, "on_lost", self.unreachable_streak) end
end

-- Risveglio dopo la sospensione: un comando alla luce, un'azione dell'utente. Ritenta subito, da capo.
function M:wake()
	if not (self.running and self.dormant) then return false end
	log.info(TAG, "waking up: trying to reconnect")
	self.dormant = false
	self.unreachable_streak = 0
	self.unreachable_since = nil
	self.backoff_level = 0
	fire(self, "on_wake")
	self:connect()
	return true
end

function M:go_offline(reason)
	log.warn(TAG, "offline (" .. tostring(reason) .. ")")
	self.state.online = false
	self.polling = false
	if self.poll_timer then self.poll_timer:cancel() self.poll_timer = nil end
	if self.confirm_timer then self.confirm_timer:cancel() self.confirm_timer = nil end
	self.client:clear("cleared")
	self.effects:on_offline()
	if not self.status or self.status == "Online" then self:set_status("Offline") end
	fire(self, "on_online", false)
	self:schedule_reconnect(reason)
end

-- ------------------------------------------------------------
-- Stato osservato (polling e conferme)
-- ------------------------------------------------------------
function M:note_timer(t)
	self.info.timer_text = t.text
	if t.enabled and not self.timer_warned then
		self.timer_warned = true
		log.warn(TAG, "the device timer is active (" .. t.text .. "): the Twinkly switches on/off by itself. " ..
			"Disable it in the Twinkly app and use Composer programming instead")
	end
	if not t.enabled then self.timer_warned = false end
	fire(self, "on_info", self.info)
end

-- "r,g,b" salvato in persistenza -> { r, g, b } | nil
function M:load_color(key)
	local raw = self.persist.get(key)
	if type(raw) ~= "string" then return nil end
	local r, g, b = raw:match("^(%d+),(%d+),(%d+)$")
	if not r then return nil end
	return { tonumber(r), tonumber(g), tonumber(b) }
end

function M:save_color(key, c)
	if c then self.persist.set(key, table.concat(c, ",")) else self.persist.set(key, "") end
end

-- Applica mode/brightness (e colore) letti dal dispositivo. Notifica se qualcosa e' cambiato (o se forced).
function M:apply_observed(mode, brightness, forced, col)
	local s = self.state
	local changed = false
	local previous_mode = s.mode
	if mode and mode.mode ~= s.mode then
		s.mode = mode.mode
		s.on = mode.mode ~= "off"
		changed = true
		if s.on then self.persist.set("last_mode", mode.mode) end
	end
	if mode then self.effects:observe(mode, previous_mode) end
	if brightness ~= nil and brightness ~= s.brightness then
		if not self.ramping then
			s.brightness = brightness
			changed = true
		end
	end
	-- colore: e' noto solo se il dispositivo e' in modo "color" (negli altri modi si tiene l'ultimo noto)
	if col and col.white ~= nil then self.color_has_white = true end
	if col and s.mode == "color" then
		local r, g, b = color.effective(col.r, col.g, col.b, col.white)
		local c = { r, g, b }
		if not color.same(c, s.color, 0) then
			s.color = c
			changed = true
			self:save_color("last_color", c)
		end
		log.trace(TAG, string.format("colour read-back: r=%d g=%d b=%d white=%s", col.r, col.g, col.b,
			tostring(col.white)))
	end
	if changed and not forced then notify_state(self, false) end
	return changed
end

-- Il colore si legge a parte solo se serve: il dispositivo e' in modo "color", il firmware lo supporta
-- e il summary non l'ha gia' dato. cb(colore | nil)
function M:read_color_if_needed(mode, have, priority, key, cb)
	if have or not self.caps.color or not mode or mode.mode ~= "color" then return cb(have) end
	self:call({ method = "GET", path = "led/color", priority = priority, key = key and (key .. "_c") }, function(res)
		cb(res.kind == "ok" and protocol.parse_color(res.data) or nil)
	end)
end

-- Rilegge lo stato (summary, o led/mode + led/out/brightness [+ led/color]). cb(ok).
function M:read_state(priority, key, cb)
	local function legacy()
		self:call({ method = "GET", path = "led/mode", priority = priority, key = key }, function(mres)
			if mres.kind ~= "ok" then return cb(false, mres) end
			local mode = protocol.parse_mode(mres.data)
			local function with_brightness(b)
				self:read_color_if_needed(mode, nil, priority, key, function(col)
					self:apply_observed(mode, b, false, col)
					cb(true)
				end)
			end
			if not self.caps.brightness then return with_brightness(nil) end
			self:call({ method = "GET", path = "led/out/brightness", priority = priority, key = key and (key .. "_b") },
				function(bres)
					if bres.kind ~= "ok" then return cb(false, bres) end
					with_brightness(protocol.parse_brightness(bres.data))
				end)
		end)
	end

	if not self.caps.summary then return legacy() end
	self:call({ method = "GET", path = "summary", priority = priority, key = key }, function(res)
		if res.kind == "not_found" then
			self.caps.summary = false
			log.info(TAG, "summary not available: using led/mode + led/out/brightness")
			return legacy()
		end
		if res.kind ~= "ok" then return cb(false, res) end
		local s = protocol.parse_summary(res.data)
		if not s or not s.mode then return legacy() end
		if s.timer then self:note_timer(s.timer) end

		local function finish(b)
			self:read_color_if_needed(s.mode, s.color, priority, key, function(col)
				self:apply_observed(s.mode, b, false, col)
				cb(true)
			end)
		end
		if s.brightness == nil and self.caps.brightness then
			-- summary senza filtro di luminosita': la si legge a parte
			self:call({ method = "GET", path = "led/out/brightness", priority = priority, key = key and (key .. "_b") },
				function(bres)
					finish(bres.kind == "ok" and protocol.parse_brightness(bres.data) or nil)
				end)
			return
		end
		finish(s.brightness)
	end)
end

-- ------------------------------------------------------------
-- Polling
-- ------------------------------------------------------------
function M:set_poll_interval(seconds)
	local n = util.to_number(seconds) or DEFAULT_POLL_S
	self.poll_s = util.clamp(math.floor(n), 3, 300)
	if self.state.online and not self.polling then self:schedule_poll() end
end

function M:schedule_poll(delay_ms)
	if self.poll_timer then self.poll_timer:cancel() end
	self.poll_timer = timer.after(delay_ms or (self.poll_s * 1000), function()
		self.poll_timer = nil
		self:poll()
	end)
end

function M:poll()
	if not self.running or not self.state.online then return end
	if self.polling then return end
	-- durante una rampa emulata non si legge: la luminosita' la decidiamo noi
	if self.ramping then return self:schedule_poll() end
	self.polling = true
	self:read_state(3, "poll", function(ok)
		self.polling = false
		if self.state.online then
			self:schedule_poll()
			self.effects:on_poll()
		end
	end)
end

-- Lettura immediata (azione "Refresh Status"): non aspetta il ciclo.
function M:refresh()
	if not self.state.online then
		if self.dormant then self:wake() return end
		if self.running then self:connect() end
		return
	end
	self:read_state(2, "refresh", function() notify_state(self, true) end)
end

-- Dopo un comando: lettura di conferma a breve, che riallinea anche il proxy se la scrittura e' fallita.
function M:schedule_confirm()
	if self.confirm_timer then self.confirm_timer:cancel() end
	self.confirm_timer = timer.after(CONFIRM_DELAY_MS, function()
		self.confirm_timer = nil
		if not self.state.online then return end
		self:read_state(2, "confirm", function() end)
	end)
end

-- ------------------------------------------------------------
-- Comandi
-- ------------------------------------------------------------
local function succeeded(res)
	return protocol.is_success(res)
end

local function command_failed(self, what, res)
	if res.kind == "dropped" then
		log.debug(TAG, what .. ": superseded by a newer command")
		return
	end
	log.warn(TAG, what .. " failed: " .. protocol.describe(res))
	-- riallinea il proxy al dispositivo
	if self.state.online then
		self:read_state(2, "resync", function() notify_state(self, true) end)
	end
end

-- Riallinea il proxy al dispositivo dopo un comando fallito
function M:resync()
	self:read_state(2, "resync", function() notify_state(self, true) end)
end

-- Se la luce era spenta, riparte dal livello ricordato da una rampa verso lo spegnimento (o da un livello
-- visibile se la luminosita' e' a 0). cb() sempre.
function M:write_resume_level(cb)
	local want = self.resume_brightness
	if want == nil and (self.state.brightness or 0) < 1 then want = ON_LEVEL_DEFAULT end
	if not (self.caps.brightness and want) then return cb() end
	self.resume_brightness = nil
	self.persist.set("resume_brightness", "")
	self:call({ method = "POST", path = "led/out/brightness", priority = 1, key = "brightness",
		body = protocol.brightness_body(want) }, function(res)
		if succeeded(res) then self.state.brightness = want end
		cb()
	end)
end

-- Ordine di prova per riaccendere: l'ultimo modo, poi movie, playlist, effect, demo.
function M:mode_candidates()
	local list, seen = {}, {}
	local function add(mode, extra)
		if seen[mode] then return end
		seen[mode] = true
		list[#list + 1] = { mode = mode, extra = extra }
	end
	local last = self.persist.get("last_mode")
	local effect_id = util.to_number(self.persist.get("last_effect_id")) or 0
	if type(last) == "string" and last ~= "" and last ~= "off" and last ~= "rt" then
		if last == "effect" then add("effect", { effect_id = effect_id }) else add(last) end
	end
	add("movie")
	add("playlist")
	add("effect", { effect_id = effect_id })
	add("demo")
	return list
end

-- Riaccende ripristinando il modo precedente. cb(ok)
function M:restore_mode(cb)
	-- "Movie On Turn On": a ogni accensione si suona un movie salvato diverso, invece di riprendere l'ultimo modo
	if self.effects:turn_on_rotation_enabled() then
		return self.effects:rotate_for_turn_on(function(ok, res)
			if ok then return cb(true) end
			if res and (res.kind == "transport" or res.kind == "auth_failed" or res.kind == "dropped") then
				return cb(false, res)
			end
			log.debug(TAG, "movie rotation failed: restoring the last mode instead")
			self:restore_last_mode(cb)
		end)
	end
	self:restore_last_mode(cb)
end

function M:restore_last_mode(cb)
	local candidates = self:mode_candidates()
	local i = 0
	local function try()
		i = i + 1
		local c = candidates[i]
		if not c then return cb(false) end
		self:call({ method = "POST", path = "led/mode", priority = 1,
			body = protocol.mode_body(c.mode, c.extra) }, function(res)
			if succeeded(res) then
				log.debug(TAG, "mode restored: " .. c.mode)
				self.state.mode = c.mode
				self.state.on = true
				self.persist.set("last_mode", c.mode)
				return cb(true)
			end
			if res.kind == "transport" or res.kind == "auth_failed" or res.kind == "dropped" then
				return cb(false, res)
			end
			log.debug(TAG, "mode " .. c.mode .. " not accepted (" .. protocol.describe(res) .. "), trying the next one")
			try()
		end)
	end
	try()
end

-- ------------------------------------------------------------
-- Colore: nativo (led/color, fw >= 2.7.1) o fallback "single-frame movie" (fw < 2.7.1)
-- ------------------------------------------------------------
function M:set_color_fallback(enabled)
	self.color_fallback = enabled == true
end

function M:set_restore_on_state(enabled)
	self.restore_on_state = enabled == true
end

-- Finestra in cui un colore in arrivo e' parte della sequenza di accensione del proxy.
local ON_WINDOW_MS = 2000
function M:open_on_window()
	self.on_window = true
	if self.on_window_timer then self.on_window_timer:cancel() end
	self.on_window_timer = timer.after(ON_WINDOW_MS, function()
		self.on_window = false
		self.on_window_timer = nil
	end)
end

-- Finestra in cui un colore in arrivo e' parte della sequenza di SPEGNIMENTO: una scena con luminosita' 0 e colore
-- attivo manda SET_BRIGHTNESS_TARGET 0 e subito SET_COLOR_TARGET. Il colore non deve riaccendere la luce ne' restare
-- come "colore in attesa" (all'accensione successiva sostituirebbe il movie). `extra_ms` = durata di una rampa verso 0.
local OFF_WINDOW_MS = 2000
function M:open_off_window(extra_ms)
	self.off_window = true
	if self.off_window_timer then self.off_window_timer:cancel() end
	self.off_window_timer = timer.after(OFF_WINDOW_MS + (extra_ms or 0), function()
		self.off_window = false
		self.off_window_timer = nil
	end)
end

function M:close_off_window()
	self.off_window = false
	if self.off_window_timer then self.off_window_timer:cancel() self.off_window_timer = nil end
end

function M:set_ramp_enabled(enabled)
	self.ramp_enabled = enabled == true
	if not self.ramp_enabled then self:cancel_ramp(true) end
end

function M:fallback_possible()
	local i = self.info
	return (i.led_profile == "RGB" or i.led_profile == "RGBW") and (i.led_count or 0) > 0
end

-- Vero se si puo' impostare un colore (nativo, oppure fallback abilitato e possibile).
function M:color_available()
	return self.caps.color or (self.color_fallback and self:fallback_possible())
end

local function run_chain(self, reqs, i, cb)
	local r = reqs[i]
	if not r then return cb(true) end
	self:call(r, function(res)
		if not succeeded(res) then return cb(false, res) end
		run_chain(self, reqs, i + 1, cb)
	end)
end

-- Colore nativo: POST led/color (RGB), poi modo "color" se non e' gia' attivo. cb(ok, res)
function M:write_native_color(rgb, cb)
	-- RGBW: se non si manda `white`, il dispositivo CONSERVA il bianco di prima (provato su un RGBW reale:
	-- fw 2.11.0 teneva white=255 e il colore usciva schiarito). Per un colore puro si azzera sempre.
	local white = nil
	if self.info.led_profile == "RGBW" or self.color_has_white then white = 0 end
	self:call({ method = "POST", path = "led/color", priority = 1, key = "color",
		body = protocol.color_body(rgb[1], rgb[2], rgb[3], white) }, function(res)
		if not succeeded(res) then return cb(false, res) end
		local function done()
			self.state.color = rgb
			self:save_color("last_color", rgb)
			cb(true)
		end
		if self.state.mode == "color" then return done() end
		self:call({ method = "POST", path = "led/mode", priority = 1, key = "colormode",
			body = protocol.mode_body("color") }, function(mres)
			if not succeeded(mres) then return cb(false, mres) end
			self.state.mode = "color"
			self.state.on = true
			self.persist.set("last_mode", "color")
			done()
		end)
	end)
end

-- Fallback fw < 2.7.1: carica un filmato di UN fotogramma di colore uniforme (come fa xled per
-- il colore statico) e lo avvia. ATTENZIONE: sostituisce il filmato caricato nello slot legacy.
-- Non verificato su hardware (nessun dispositivo con fw < 2.7.1 disponibile).
function M:write_fallback_color(rgb, cb)
	local frame, err = color.static_frame(self.info.led_profile, self.info.led_count, rgb[1], rgb[2], rgb[3])
	if not frame then
		log.warn(TAG, "colour fallback not possible: " .. tostring(err))
		return cb(false, { kind = "app_error" })
	end
	local reqs = {
		{ method = "GET", path = "led/reset", priority = 1, key = "fallback" },
		{ method = "POST", path = "led/movie/full", priority = 1, raw = frame,
			content_type = "application/octet-stream" },
		{ method = "POST", path = "led/movie/config", priority = 1,
			body = protocol.movie_config_body(self.info.led_count) },
		{ method = "POST", path = "led/mode", priority = 1, body = protocol.mode_body("movie") },
	}
	run_chain(self, reqs, 1, function(ok, res)
		if not ok then return cb(false, res) end
		self.state.mode = "movie"
		self.state.on = true
		self.state.color = rgb
		self:save_color("last_color", rgb)
		self.persist.set("last_mode", "movie")
		cb(true)
	end)
end

function M:write_color(rgb, cb)
	if self.caps.color then return self:write_native_color(rgb, cb) end
	if self.color_fallback and self:fallback_possible() then return self:write_fallback_color(rgb, cb) end
	cb(false, { kind = "app_error" })
end

-- Colore dal proxy (r,g,b interi, canale maggiore a 255). Da spenta NON accende: si ricorda il
-- colore e lo si applica alla prossima accensione (best practice Light V2).
function M:set_color(r, g, b)
	if not self.state.online then
		log.warn(TAG, "colour command ignored: device offline")
		return false
	end
	if not self:color_available() then
		log.info(TAG, "colour not supported by this firmware (led/color needs fw >= 2.7.1); " ..
			"the Color Fallback property can emulate it with a single-frame movie")
		return false
	end
	-- Quando il proxy accende (tap nel Navigator) manda luminosita', colore "On" e di nuovo luminosita'. Con
	-- "Restore Last State" quel colore si ignora: l'albero riparte da cio' che faceva (movie, effetto, colore).
	if self.restore_on_state and self.on_window then
		log.debug(TAG, "colour sent with the turn-on sequence ignored (Turn On Behavior = Restore Last State)")
		return true
	end
	if self.off_window then
		log.debug(TAG, "colour sent with the turn-off sequence ignored (the light is going off)")
		return true
	end
	local rgb = { r, g, b }
	if not self.state.on then
		self.pending_color = rgb
		self:save_color("pending_color", rgb)
		self.state.color = rgb
		self:save_color("last_color", rgb)
		log.debug(TAG, "light is off: colour remembered for the next turn on")
		notify_state(self, false)
		return true
	end
	self:write_color(rgb, function(ok, res)
		if not ok then return command_failed(self, "set colour", res) end
		notify_state(self, false)
		self:schedule_confirm()
	end)
	return true
end

-- ------------------------------------------------------------
-- Accensione / spegnimento
-- ------------------------------------------------------------
-- Accende: se c'e' un colore in attesa lo applica, altrimenti ripristina l'ultimo modo. Un colore arrivato
-- MENTRE ci si accende (la sequenza del proxy: luminosita', colore, colore, luminosita') viene applicato
-- subito dopo, cosi' vince l'ultimo e non si perde. cb(ok, res)
function M:apply_on(cb)
	local first = self.pending_color
	local function finish(ok, res)
		if not ok then return cb(false, res) end
		local late = self.pending_color
		if late and late ~= first and self:color_available() then
			self.pending_color = nil
			self:save_color("pending_color", nil)
			return self:write_color(late, function(ok2, res2)
				if ok2 then return cb(true) end
				cb(false, res2)
			end)
		end
		if first and late == first then
			self.pending_color = nil
			self:save_color("pending_color", nil)
		end
		cb(true)
	end
	if first and self:color_available() then
		self:write_color(first, function(ok, res)
			if ok then return finish(true) end
			if res and (res.kind == "transport" or res.kind == "auth_failed" or res.kind == "dropped") then
				return cb(false, res)
			end
			log.debug(TAG, "pending colour not accepted, restoring the previous mode")
			self:restore_mode(finish)
		end)
	else
		self:restore_mode(finish)
	end
end

function M:turn_off()
	if not self.state.online then return false end
	self:cancel_ramp(false)
	self:open_off_window()
	self:call({ method = "POST", path = "led/mode", priority = 1, key = "mode",
		body = protocol.mode_body("off") }, function(res)
		if not succeeded(res) then return command_failed(self, "turn off", res) end
		self.state.mode = "off"
		self.state.on = false
		notify_state(self, false)
		self:schedule_confirm()
	end)
	return true
end

function M:turn_on()
	if not self.state.online then return false end
	self:cancel_ramp(false)
	self:close_off_window()
	self:open_on_window()
	local function restore()
		self:apply_on(function(ok, res)
			if not ok then return command_failed(self, "turn on", res or { kind = "app_error" }) end
			notify_state(self, false)
			self:schedule_confirm()
		end)
	end
	-- Livello da cui ripartire: quello ricordato da una rampa verso lo spegnimento; altrimenti, se la
	-- luminosita' e' a 0 ("acceso ma buio"), un livello visibile
	if not self.state.on then
		self:write_resume_level(restore)
		return true
	end
	-- Gia' accesa ("accendi tutte le luci"): un On non deve cambiare movie, playlist, effetto o colore. Lo stato noto
	-- puo' pero' essere vecchio (spenta dall'app dopo l'ultima lettura): decide quello vero, letto adesso.
	self:read_state(1, "mode", function(ok, res)
		if not ok then return command_failed(self, "turn on", res or { kind = "app_error" }) end
		if self.off_window then return end      -- nel frattempo e' arrivato uno spegnimento: vince lui
		if not self.state.on then return self:write_resume_level(restore) end
		log.debug(TAG, "turn on: the light is already on, nothing to change")
		-- accesa ma buia (0, oppure l'1 % lasciato da una rampa verso lo spegnimento): torna visibile
		local level = self.state.brightness or 100
		if level < 1 or (level == 1 and self.resume_brightness) then
			return self:write_resume_level(function()
				notify_state(self, false)
				self:schedule_confirm()
			end)
		end
		notify_state(self, false)
	end)
	return true
end

-- Disattiva il timer proprio del Twinkly (si accende/spegne da solo). Scrive sul dispositivo, quindi parte solo da
-- un comando esplicito dell'utente. L'ora corrente si legge dal dispositivo (GET timer), non dal controller.
function M:disable_timer()
	if not self.state.online then
		log.warn(TAG, "disable timer ignored: device offline")
		return false
	end
	self:call({ method = "GET", path = "timer", priority = 1, key = "timer" }, function(res)
		if not succeeded(res) then return command_failed(self, "read timer", res) end
		local t = protocol.parse_timer(res.data)
		if not t or t.time_now == nil then
			return log.warn(TAG, "the device did not report its time: timer left as it is")
		end
		if not t.enabled then
			log.info(TAG, "the device timer is already disabled")
			return self:note_timer(t)
		end
		log.info(TAG, "disabling the device timer (was " .. t.text .. ")")
		self:call({ method = "POST", path = "timer", priority = 1, key = "timer",
			body = protocol.timer_disable_body(t.time_now) }, function(pres)
			if not succeeded(pres) then return command_failed(self, "disable timer", pres) end
			self:read_state(2, "timer_check", function() end)
		end)
	end)
	return true
end

function M:toggle()
	if self.state.on then return self:turn_off() end
	return self:turn_on()
end

-- ------------------------------------------------------------
-- Luminosita' e rampa emulata
-- ------------------------------------------------------------
-- Interrompe una rampa in corso (un nuovo comando vince). notify = true riallinea il proxy al valore a cui
-- si era arrivati.
function M:cancel_ramp(notify)
	local was = self.ramping
	self.ramp_id = self.ramp_id + 1
	self.ramping = false
	if self.ramp_timer then self.ramp_timer:cancel() self.ramp_timer = nil end
	if was and notify and self.state.online then notify_state(self, true) end
	return was
end

-- Esegue i passi di una rampa from -> to in `duration` ms. report_to e' il livello che il proxy deve
-- vedere come destinazione (0 se la rampa porta allo spegnimento). on_done() a rampa finita.
function M:run_ramp(from, to, duration, report_to, on_done)
	self.ramp_id = self.ramp_id + 1
	local id = self.ramp_id
	self.ramping = true
	fire(self, "on_ramp", from, report_to, duration)
	local steps = ramp.plan(from, to, duration)
	log.debug(TAG, string.format("ramp %d -> %d over %d ms (%d steps)", from, to, duration, #steps))
	local i = 0
	local function nxt()
		if id ~= self.ramp_id then return end
		i = i + 1
		local st = steps[i]
		if not st then
			self.ramping = false
			self.ramp_timer = nil
			return on_done()
		end
		self.ramp_timer = timer.after(st.dt, function()
			self.ramp_timer = nil
			if id ~= self.ramp_id then return end
			self:call({ method = "POST", path = "led/out/brightness", priority = 1, key = "brightness",
				body = protocol.brightness_body(st.value) }, function(res)
				if id ~= self.ramp_id then return end
				if not succeeded(res) then
					self:cancel_ramp(false)
					return command_failed(self, "ramp step", res)
				end
				self.state.brightness = st.value
				nxt()
			end)
		end)
	end
	nxt()
end

function M:start_ramp(target, duration)
	local s = self.state
	local function finish_on()
		notify_state(self, true)
		self:schedule_confirm()
	end
	if target <= 0 then
		if not s.on then return true end
		-- Verso lo spegnimento: si scende fino a 1 %, poi off. NON si rimette la luminosita' di prima: su un
		-- Twinkly reale (fw 2.11.0) scrivere led/out/brightness a luce spenta la RIACCENDE, e il proxy,
		-- vedendo un livello diverso da 0, rimanderebbe all'infinito lo stesso comando. Il livello di prima si
		-- ricorda e si rimette alla prossima accensione dal driver.
		local from = s.brightness or 100
		self:run_ramp(from, 1, duration, 0, function()
			self:call({ method = "POST", path = "led/mode", priority = 1, key = "mode",
				body = protocol.mode_body("off") }, function(res)
				if not succeeded(res) then return command_failed(self, "turn off", res) end
				s.mode = "off"
				s.on = false
				if from > 1 then
					self.resume_brightness = from
					self.persist.set("resume_brightness", tostring(from))
				end
				finish_on()
			end)
		end)
		return true
	end
	if s.on then
		self:run_ramp(s.brightness or 100, target, duration, target, finish_on)
		return true
	end
	-- da spenta: 1 % (invisibile), accensione, poi si sale
	self:call({ method = "POST", path = "led/out/brightness", priority = 1, key = "brightness",
		body = protocol.brightness_body(1) }, function(res)
		if not succeeded(res) then return command_failed(self, "set brightness", res) end
		s.brightness = 1
		self:apply_on(function(ok, rres)
			if not ok then return command_failed(self, "turn on", rres or { kind = "app_error" }) end
			self:run_ramp(1, target, duration, target, finish_on)
		end)
	end)
	return true
end

-- Livello 0..100 dal proxy, con RATE in ms. 0 = spegne; > 0 = luminosita', accendendo se serve.
-- RATE >= 1000 ms con "Ramp Emulation" attiva: rampa a passi; altrimenti impostazione diretta.
function M:set_brightness(level, rate_ms)
	if not self.state.online then
		log.warn(TAG, "brightness command ignored: device offline")
		return false
	end
	level = util.clamp(util.round(level), 0, 100)
	self:cancel_ramp(false)
	if level > 0 then
		self:close_off_window()
	else
		-- verso lo spegnimento (anche con una rampa): un colore che arriva insieme non va applicato
		local r = util.to_number(rate_ms) or 0
		self:open_off_window((self.ramp_enabled and r >= ramp.MIN_DURATION_MS) and r or 0)
	end
	if level > 0 and not self.state.on then self:open_on_window() end
	if level > 0 and self.resume_brightness then
		self.resume_brightness = nil   -- un livello esplicito vince su quello ricordato
		self.persist.set("resume_brightness", "")
	end
	local rate = util.to_number(rate_ms) or 0
	if self.caps.brightness and self.ramp_enabled and rate >= ramp.MIN_DURATION_MS then
		return self:start_ramp(level, rate)
	end
	if level <= 0 then return self:turn_off() end
	if not self.caps.brightness then return self:turn_on() end

	self:call({ method = "POST", path = "led/out/brightness", priority = 1, key = "brightness",
		body = protocol.brightness_body(level) }, function(res)
		if not succeeded(res) then return command_failed(self, "set brightness", res) end
		self.state.brightness = level
		if self.state.on then
			notify_state(self, false)
			self:schedule_confirm()
		else
			-- spenta: luminosita' prima (nessun lampo al vecchio livello), poi il modo (o il colore in attesa)
			self:apply_on(function(ok, rres)
				if not ok then return command_failed(self, "turn on", rres or { kind = "app_error" }) end
				notify_state(self, false)
				self:schedule_confirm()
			end)
		end
	end)
	return true
end

-- Advanced Lighting Scenes (reduced_als_support): RAMP_SCENE_UP / RAMP_SCENE_DOWN scorrono la luminosita' "finche' non
-- arriva STOP". Si usa la rampa emulata verso il massimo (100) o il minimo visibile (1: verso lo spegnimento non si
-- spegne da sola); la durata e' proporzionale alla distanza (SCENE_RAMP_FULL_MS per tutta la corsa).
local SCENE_RAMP_FULL_MS = 5000

function M:scene_ramp(up)
	if not self.state.online then
		log.warn(TAG, "scene ramp ignored: device offline")
		return false
	end
	local from = self.state.brightness or 100
	local target = up and 100 or 1
	if not up and not self.state.on then return true end        -- da spenta non c'e' nulla da abbassare
	if from == target then return true end
	local duration = math.max(ramp.MIN_DURATION_MS, math.floor(SCENE_RAMP_FULL_MS * math.abs(target - from) / 100))
	return self:set_brightness(target, duration)
end

-- STOP della rampa di scena: ferma dove e' arrivata e dice al proxy il livello raggiunto
function M:scene_ramp_stop()
	if self:cancel_ramp(true) then
		self:schedule_confirm()
		return true
	end
	return false
end

-- Testo riassuntivo per l'azione "Dump State" (nessun segreto).
function M:describe()
	local s = self.state
	return string.format("online=%s status=%s mode=%s brightness=%s color=%s | model=%s fw=%s family=%s leds=%s " ..
		"profile=%s | caps: brightness=%s summary=%s color=%s fallback=%s ramp=%s | queue=%d auth=%s",
		tostring(s.online), tostring(self.status), tostring(s.mode), tostring(s.brightness),
		s.color and table.concat(s.color, ",") or "-",
		tostring(self.info.model), tostring(self.info.fw), tostring(self.info.fw_family),
		tostring(self.info.led_count), tostring(self.info.led_profile),
		tostring(self.caps.brightness), tostring(self.caps.summary), tostring(self.caps.color),
		tostring(self.color_fallback), tostring(self.ramp_enabled), self.client:pending(),
		self.auth:has_token() and "token" or "no token") .. " | " .. self.effects:describe()
end

return M
