-- ============================================================
-- twinkly/effects.lua - galleria (movies + effetti), voce corrente, selezione
--
-- Vive dentro il device (usa la sua coda, il suo stato e il suo online/offline). Eventi verso il driver,
-- tramite gli handler del device:
--   on_gallery(entries)            la lista e' cambiata (aggiornare proprieta'/comandi)
--   on_effect(entry|nil, announce) la voce corrente e' cambiata; announce = true se va generato l'evento
--
-- Le chiavi di SCRITTURA non sono tutte verificate su hardware: per ogni selezione si prova
-- una sequenza di varianti, la prima accettata vince, e ogni tentativo e' nel log a livello Debug.
-- ============================================================

local log = require "lib.log"
local protocol = require "twinkly.protocol"
local gallery = require "twinkly.gallery"

local TAG = "EFFECTS"

local M = {}
M.__index = M

local GALLERY_EVERY_POLLS = 6   -- ogni N cicli di polling si rilegge la galleria (movies aggiunti con l'app)

function M.new(device)
	return setmetatable({
		device = device,
		movies = {}, effects = {},
		movies_ok = nil, effects_ok = nil,   -- nil = non ancora provato, false = 404 su questo firmware
		show_builtin = true,
		entries = {},
		mode = nil,             -- ultimo modo osservato (tabella di protocol.parse_mode)
		effect_current = nil,   -- { id, uid } da led/effects/current
		current = nil,          -- voce corrente della galleria
		ready = false,          -- falso finche' la prima lettura della galleria dopo la connessione non e' finita
		unknown = true,         -- la voce corrente non e' mai stata vista dopo la connessione (es. luce spenta all'avvio)
		refreshing = false,
		polls = 0,
		turn_on_movie = "keep",
	}, M)
end

local function transient(res)
	return res.kind == "transport" or res.kind == "auth_failed" or res.kind == "dropped"
end

-- ------------------------------------------------------------
-- Ciclo di vita
-- ------------------------------------------------------------
function M:on_online()
	self.ready = false
	self.unknown = true
	self.movies_ok, self.effects_ok = nil, nil
	self.polls = 0
	self:refresh()
end

function M:on_offline()
	self.ready = false
	self.refreshing = false
end

-- chiamata dal polling a ogni ciclo
function M:on_poll()
	self.polls = self.polls + 1
	if self.polls >= GALLERY_EVERY_POLLS then
		self.polls = 0
		self:refresh()
	end
end

function M:set_show_builtin(show)
	show = show ~= false
	if show == self.show_builtin then return end
	self.show_builtin = show
	self:rebuild()
end

-- ------------------------------------------------------------
-- Galleria
-- ------------------------------------------------------------
function M:rebuild()
	local entries = gallery.build(self.movies, self.effects, { show_effects = self.show_builtin })
	local changed = not gallery.same(self.entries, entries)
	self.entries = entries
	if changed then
		log.info(TAG, string.format("gallery: %d movies, %d built-in effects (%d shown)", #self.movies, #self.effects,
			#entries))
		self.device:emit("on_gallery", entries)
	end
	self:resolve_current()
	return changed
end

-- Rilegge movies ed effetti. cb(ok) opzionale.
function M:refresh(cb)
	local d = self.device
	if not d:is_online() or self.refreshing then
		if cb then cb(false) end
		return
	end
	self.refreshing = true
	local function done(ok)
		self.refreshing = false
		if cb then cb(ok) end
	end

	local function finish()
		self:rebuild()
		local function fin()
			self.ready = true
			self:resolve_current()
			done(true)
		end
		if self.mode and self.mode.mode == "effect" then return self:read_effect_current(fin) end
		fin()
	end

	local function get_effects()
		if self.effects_ok == false then
			self.effects = {}
			return finish()
		end
		d:call({ method = "GET", path = "led/effects", priority = 3, key = "effects" }, function(res)
			if transient(res) then return done(false) end
			if protocol.is_success(res) then
				self.effects = protocol.parse_effects(res.data)
				self.effects_ok = true
			elseif res.kind == "not_found" then
				self.effects_ok = false
				self.effects = {}
			end
			finish()
		end)
	end

	if self.movies_ok == false then
		self.movies = {}
		return get_effects()
	end
	d:call({ method = "GET", path = "movies", priority = 3, key = "movies" }, function(res)
		if transient(res) then return done(false) end
		if protocol.is_success(res) then
			self.movies = protocol.parse_movies(res.data)
			self.movies_ok = true
		elseif res.kind == "not_found" then
			self.movies_ok = false
			self.movies = {}
		end
		get_effects()
	end)
end

-- ------------------------------------------------------------
-- Voce corrente
-- ------------------------------------------------------------
function M:set_current(entry)
	local old = self.current and self.current.key
	local new = entry and entry.key
	if old == new then return end
	self.current = entry
	if entry then
		self.device.persist.set("last_entry_key", entry.key)
		log.info(TAG, string.format("current: %s \"%s\"", entry.kind, entry.label))
	end
	-- La prima voce vista dopo la connessione non e' un cambiamento (es. luce spenta all'avvio e poi accesa: era
	-- gia' quella). Una selezione esplicita (finish_select) azzera `unknown` e quindi genera l'evento.
	local announce = self.ready and not self.unknown
	self.unknown = false
	self.device:emit("on_effect", entry, announce)
end

function M:resolve_current()
	local mode = self.mode
	if not mode then return end
	if mode.mode == "movie" then
		return self:set_current(gallery.current(self.entries, mode))
	elseif mode.mode == "effect" then
		return self:set_current(gallery.current(self.entries, mode, self.effect_current))
	elseif mode.mode == "off" then
		-- spenta: resta la voce di prima, se esiste ancora
		if self.current and not gallery.find_by_key(self.entries, self.current.key) then self:set_current(nil) end
		return
	end
	self.unknown = false   -- colore/demo/playlist: lo stato e' noto (nessuna voce)
	self:set_current(nil)
end

-- Modo osservato dal device (polling, conferme, comandi). previous = modo di prima.
-- Il modo del dispositivo e' cambiato (movie, effect, playlist, color, demo, off...): serve alla scheda Extras
function M:note_mode(name)
	if self.mode_name == name then return end
	self.mode_name = name
	self.device:emit("on_mode", name)
end

function M:observe(mode, previous)
	self.mode = mode
	self:note_mode(mode.mode)
	if mode.mode == "effect" and (previous ~= "effect" or not self.effect_current) then
		return self:read_effect_current()
	end
	self:resolve_current()
end

-- GET led/effects/current (in modo effect l'id non e' in led/mode). Ricorda anche l'id per riaccendere.
function M:read_effect_current(cb)
	self.device:call({ method = "GET", path = "led/effects/current", priority = 3, key = "effect_current" }, function(res)
		if protocol.is_success(res) then
			local cur = protocol.parse_effect_current(res.data)
			if cur then
				self.effect_current = cur
				if cur.id ~= nil then self.device.persist.set("last_effect_id", tostring(cur.id)) end
			end
			self:resolve_current()
		end
		if cb then cb() end
	end)
end

-- ------------------------------------------------------------
-- Selezione
-- ------------------------------------------------------------
-- Prova le richieste in ordine: la prima accettata vince. cb(ok, res, index)
function M:first_ok(reqs, cb)
	local i = 0
	local function try(last)
		i = i + 1
		local req = reqs[i]
		if not req then return cb(false, last) end
		self.device:call(req, function(res)
			if protocol.is_success(res) then return cb(true, res, i) end
			if transient(res) then return cb(false, res) end
			log.debug(TAG, string.format("%s %s not accepted (%s)%s", req.method, req.path, protocol.describe(res),
				reqs[i + 1] and ": trying the next variant" or ""))
			try(res)
		end)
	end
	try(nil)
end

local function post(path, body)
	return { method = "POST", path = path, priority = 1, key = "select", body = body }
end

local function select_failed(self, what, res)
	local d = self.device
	if res and res.kind == "dropped" then
		log.debug(TAG, what .. ": superseded by a newer command")
		return
	end
	log.warn(TAG, what .. " failed" .. (res and (": " .. protocol.describe(res)) or ""))
	if d:is_online() then d:resync() end
end

-- Dopo una selezione riuscita: lo stato del device, la voce corrente, il livello di luminosita' da riprendere.
function M:finish_select(entry, was_on)
	local d = self.device
	local s = d.state
	s.mode = entry.kind
	s.on = true
	self.mode = { mode = entry.kind, id = entry.id, unique_id = entry.uid }
	if entry.kind == "effect" then
		self.effect_current = { id = entry.id, uid = entry.uid }
		d.persist.set("last_effect_id", tostring(entry.id))
	end
	d.persist.set("last_mode", entry.kind)
	self:note_mode(entry.kind)
	self.unknown = false
	self:set_current(entry)
	local function done()
		d:notify(false)
		d:schedule_confirm()
	end
	if was_on then return done() end
	d:write_resume_level(done)   -- la luce era spenta: si riparte dal livello di prima (o da uno visibile)
end

-- Imposta il movie corrente e il modo movie. cb(ok, res)
function M:play_movie(entry, cb)
	local d = self.device
	self:first_ok({
		post("movies/current", protocol.movie_select_body(entry.id)),
		post("led/movies/current", protocol.movie_select_body(entry.id)),   -- percorso di xled-docs
	}, function(ok, res)
		if not ok then return cb(false, res) end
		d:call(post("led/mode", protocol.mode_body("movie")), function(mres)
			cb(protocol.is_success(mres), mres)
		end)
	end)
end

function M:select(entry)
	local d = self.device
	if not entry then return false end
	if not d:is_online() then
		log.warn(TAG, "select ignored: device offline")
		return false
	end
	d:cancel_ramp(false)
	local was_on = d.state.on
	local what = "select " .. entry.kind .. " \"" .. entry.label .. "\""
	log.info(TAG, what)

	if entry.kind == "movie" then
		self:play_movie(entry, function(ok, res)
			if not ok then return select_failed(self, what, res) end
			self:finish_select(entry, was_on)
		end)
		return true
	end

	-- effetto di fabbrica: la chiave di scrittura (effect_id o preset_id) non e' verificata su tutti i firmware
	local function set_mode(with_id, cb)
		local extra = with_id and { effect_id = entry.id } or nil
		d:call(post("led/mode", protocol.mode_body("effect", extra)), cb)
	end
	self:first_ok({
		post("led/effects/current", protocol.effect_select_body("effect_id", entry.id)),
		post("led/effects/current", protocol.effect_select_body("preset_id", entry.id)),
	}, function(ok, res)
		if not ok and res and transient(res) then return select_failed(self, what, res) end
		-- ultima risorsa se la scrittura di led/effects/current non e' accettata: modo effect con effect_id
		set_mode(not ok, function(mres)
			if protocol.is_success(mres) then return self:finish_select(entry, was_on) end
			if ok and not transient(mres) then
				-- il modo "effect" da solo non e' accettato: lo riprova con effect_id
				return set_mode(true, function(m2)
					if not protocol.is_success(m2) then return select_failed(self, what, m2) end
					self:finish_select(entry, was_on)
				end)
			end
			select_failed(self, what, mres)
		end)
	end)
	return true
end

function M:select_label(label)
	local entry = gallery.find_by_label(self.entries, label)
	if not entry then
		log.warn(TAG, "no such effect: \"" .. tostring(label) .. "\" (use Refresh Effects if it is new)")
		return false
	end
	return self:select(entry)
end

function M:select_id(text)
	local entry = gallery.find_by_id(self.entries, text)
	if not entry then
		log.warn(TAG, "no effect with id \"" .. tostring(text) .. "\" (a unique id, or movie:N / effect:N)")
		return false
	end
	return self:select(entry)
end

-- dir = 1 (prossimo) / -1 (precedente), circolare
function M:step(dir)
	local key = self.current and self.current.key
	if key == nil then
		local saved = self.device.persist.get("last_entry_key")
		if type(saved) == "string" and saved ~= "" then key = saved end
	end
	local entry = gallery.neighbor(self.entries, key, dir)
	if not entry then
		log.warn(TAG, "the gallery is empty")
		return false
	end
	return self:select(entry)
end

-- ------------------------------------------------------------
-- Solo i movies salvati (i "preferiti" con il nome): comandi Next/Previous/Random Movie e rotazione all'accensione
-- ------------------------------------------------------------
function M:movie_entries()
	local out = {}
	for _, e in ipairs(self.entries) do
		if e.kind == "movie" then out[#out + 1] = e end
	end
	return out
end

local function current_key_of(self)
	local key = self.current and self.current.key
	if key == nil then
		local saved = self.device.persist.get("last_entry_key")
		if type(saved) == "string" and saved ~= "" then key = saved end
	end
	return key
end

-- dir = 1 / -1, circolare fra i soli movies (a partire dalla voce corrente, anche se e' un effetto di fabbrica)
function M:step_movie(dir)
	local entry = gallery.neighbor(self:movie_entries(), current_key_of(self), dir)
	if not entry then
		log.warn(TAG, "there are no saved movies")
		return false
	end
	return self:select(entry)
end

-- Un movie a caso fra quelli salvati, diverso da quello corrente se ce n'e' piu' d'uno
function M:pick_random_movie()
	local list = self:movie_entries()
	if #list == 0 then return nil end
	local key = current_key_of(self)
	local candidates = {}
	for _, e in ipairs(list) do
		if e.key ~= key or #list == 1 then candidates[#candidates + 1] = e end
	end
	local r = self.device.rand()
	return candidates[math.min(#candidates, math.floor(r * #candidates) + 1)]
end

function M:random_movie()
	local entry = self:pick_random_movie()
	if not entry then
		log.warn(TAG, "there are no saved movies")
		return false
	end
	return self:select(entry)
end

-- "Movie On Turn On": keep (riprende l'ultimo modo) | next | random
function M:set_turn_on_movie(mode)
	mode = tostring(mode or "")
	if mode == "Next Saved Movie" then self.turn_on_movie = "next"
	elseif mode == "Random Saved Movie" then self.turn_on_movie = "random"
	else self.turn_on_movie = "keep" end
end

function M:turn_on_rotation_enabled()
	return (self.turn_on_movie == "next" or self.turn_on_movie == "random") and #self:movie_entries() > 0
end

-- All'accensione: invece di riprendere l'ultimo modo si suona il movie successivo (o uno a caso). cb(ok, res)
function M:rotate_for_turn_on(cb)
	local d = self.device
	local entry
	if self.turn_on_movie == "random" then
		entry = self:pick_random_movie()
	else
		entry = gallery.neighbor(self:movie_entries(), current_key_of(self), 1)
	end
	if not entry then return cb(false) end
	log.info(TAG, "turn on: playing the " .. self.turn_on_movie .. " saved movie \"" .. entry.label .. "\"")
	self:play_movie(entry, function(ok, res)
		if not ok then return cb(false, res) end
		local s = d.state
		s.mode = "movie"
		s.on = true
		self.mode = { mode = "movie", id = entry.id, unique_id = entry.uid }
		d.persist.set("last_mode", "movie")
		self:note_mode("movie")
		self.unknown = false
		self:set_current(entry)
		cb(true)
	end)
end

local MODES = { off = "off", color = "color", effect = "effect", movie = "movie", playlist = "playlist", demo = "demo" }

-- "Set Mode": Off / Color / Effect / Movie / Playlist / Demo
function M:set_mode(name)
	local d = self.device
	local mode = MODES[tostring(name or ""):lower()]
	if not mode then
		log.warn(TAG, "unknown mode: " .. tostring(name))
		return false
	end
	if mode == "off" then return d:turn_off() end
	if not d:is_online() then
		log.warn(TAG, "set mode ignored: device offline")
		return false
	end
	local was_on = d.state.on
	local function ok_done()
		d.state.mode = mode
		d.state.on = true
		d.persist.set("last_mode", mode)
		self:note_mode(mode)
		local function done()
			d:notify(false)
			d:schedule_confirm()
		end
		if was_on then return done() end
		d:write_resume_level(done)
	end
	log.info(TAG, "set mode " .. mode)
	d:cancel_ramp(false)
	d:call(post("led/mode", protocol.mode_body(mode)), function(res)
		if protocol.is_success(res) then return ok_done() end
		if mode == "effect" and not transient(res) then
			-- alcuni firmware vogliono l'effect_id nel modo effect
			local id = (self.effect_current and self.effect_current.id) or 0
			return d:call(post("led/mode", protocol.mode_body("effect", { effect_id = id })), function(r2)
				if protocol.is_success(r2) then return ok_done() end
				select_failed(self, "set mode effect", r2)
			end)
		end
		select_failed(self, "set mode " .. mode, res)
	end)
	return true
end

-- Per Dump State
function M:describe()
	return string.format("effect=%s gallery=%d (movies=%d effects=%d)", self.current and self.current.label or "-",
		#self.entries, #self.movies, #self.effects)
end

return M
