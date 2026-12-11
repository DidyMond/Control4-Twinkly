-- ============================================================
-- twinkly/extras_ui.lua - la scheda "Extras" del Navigator per gli effetti
--
-- Sezione "Connection" (sempre presente, anche con l'albero offline e la galleria vuota): pulsante Find Twinkly, l'unico
-- modo dal Navigator per far ripartire un driver sospeso (vedi device.lua) o per ritrovare l'albero se ha cambiato IP.
-- Sezioni "Mode" ed "Effects" (solo con la galleria letta): lista a selezione singola con la galleria, pulsanti Previous / Next / Refresh.
-- Il proxy inoltra al driver il `command` di ogni oggetto con tParams.id e tParams.value; la UI rimette il valore
-- com'era se non arriva un EXTRAS_STATE_CHANGED entro 10 s: si risponde SEMPRE (subito col valore richiesto, poi con
-- quello vero dopo qualche secondo, anche in caso di errore).
--
-- Tutto cio' che e' ipotesi (nomi di comandi di richiesta, forma della risposta) e' nel log a livello Debug.
-- ============================================================

local log = require "lib.log"
local timer = require "lib.timer"
local extras = require "twinkly.extras"
local gallery = require "twinkly.gallery"

local TAG = "EXTRAS"

local M = {}
M.__index = M

local CMD_SELECT, CMD_PREVIOUS, CMD_NEXT, CMD_REFRESH = "EXTRAS_EFFECT", "EXTRAS_PREVIOUS", "EXTRAS_NEXT", "EXTRAS_REFRESH"
local CMD_MODE, CMD_FIND = "EXTRAS_MODE", "EXTRAS_FIND"
local VERIFY_AFTER_MS = 3000

-- opts: effects (twinkly.effects), send = function(command, params) verso il proxy,
--       find = function() ricerca del Twinkly (healing:find_now)
function M.new(opts)
	return setmetatable({
		effects = opts.effects,
		send = opts.send,
		find = opts.find or function() end,
		enabled = false,
		verify_timer = nil,
	}, M)
end

local function current_key(self)
	local cur = self.effects.current
	return cur and cur.key or ""
end

-- Valore della lista "Mode": movie, playlist e color. "Color" rimette l'ultimo colore: la finestra colori standard non
-- manda nulla se si preme Fatto senza cambiare il colore, quindi senza questa voce non c'e' modo di tornarci dal
-- colore gia' impostato. In ogni altro modo (effect, demo, off) la lista non ha una voce selezionata.
local MODES = { movie = true, playlist = true, color = true }

local function current_mode(self)
	local name = self.effects.mode_name
	if MODES[name] then return name end
	return ""
end

function M:setup_xml()
	local sections = {}
	if #self.effects.entries > 0 then
		local items = {}
		for i, e in ipairs(self.effects.entries) do items[i] = { text = e.label, value = e.key } end
		sections[1] = { label = "Mode", objects = {
			{ type = "list", id = "mode", label = "Mode", command = CMD_MODE, value = current_mode(self),
				items = { { text = "Movie", value = "movie" }, { text = "Playlist", value = "playlist" },
					{ text = "Color", value = "color" } } },
		} }
		sections[2] = { label = "Effects", objects = {
			{ type = "list", id = "effect", label = "Effect", command = CMD_SELECT, value = current_key(self), items = items },
			{ type = "button", id = "previous", label = "Previous Effect", command = CMD_PREVIOUS, text = "Previous" },
			{ type = "button", id = "next", label = "Next Effect", command = CMD_NEXT, text = "Next" },
			{ type = "button", id = "refresh", label = "Refresh Effects", command = CMD_REFRESH, text = "Refresh" },
		} }
	end
	sections[#sections + 1] = { label = "Connection", objects = {
		{ type = "button", id = "find", label = "Find Twinkly", command = CMD_FIND, text = "Find" },
	} }
	return extras.setup_xml(sections)
end

function M:state_xml()
	return extras.state_xml({ { id = "effect", value = current_key(self) }, { id = "mode", value = current_mode(self) } })
end

-- ------------------------------------------------------------
-- Verso il proxy
-- ------------------------------------------------------------
function M:publish_setup()
	local count = #self.effects.entries
	-- La scheda c'e' sempre: con la galleria vuota (albero offline da prima dell'avvio) resta il pulsante Find Twinkly.
	self.enabled = true
	log.info(TAG, "has_extras -> true (" .. count .. " entries)")
	-- Come fanno i driver Control4 che usano gli Extras (osservato in un driver KNX scaricato da Composer): la capability si
	-- dichiara sia in MAIUSCOLO sia in minuscolo
	self.send("DYNAMIC_CAPABILITIES_CHANGED", { HAS_EXTRAS = true })
	self.send("DYNAMIC_CAPABILITIES_CHANGED", { has_extras = true })
	local xml = self:setup_xml()
	log.info(TAG, "EXTRAS_SETUP_CHANGED sent (" .. #xml .. " bytes)")
	self.send("EXTRAS_SETUP_CHANGED", { XML = xml })
	return xml
end

function M:publish_state(xml)
	xml = xml or self:state_xml()
	log.debug(TAG, "EXTRAS_STATE_CHANGED " .. xml)
	self.send("EXTRAS_STATE_CHANGED", { XML = xml })
	return xml
end

-- Dopo un comando: lo stato vero (la selezione puo' essere fallita)
function M:verify_later()
	if self.verify_timer then self.verify_timer:cancel() end
	self.verify_timer = timer.after(VERIFY_AFTER_MS, function()
		self.verify_timer = nil
		self:publish_state()
	end)
end

-- La galleria e' cambiata (lista nuova): si rimanda la configurazione
function M:on_gallery()
	self:publish_setup()
end

-- La voce corrente e' cambiata (anche da fuori: app Twinkly, programmazione, proprieta')
function M:on_effect()
	if self.enabled then self:publish_state() end
end

-- ------------------------------------------------------------
-- Dal proxy
-- ------------------------------------------------------------
local HANDLED = { [CMD_SELECT] = true, [CMD_PREVIOUS] = true, [CMD_NEXT] = true, [CMD_REFRESH] = true,
	[CMD_MODE] = true, [CMD_FIND] = true, GET_EXTRAS_SETUP = true, GET_EXTRAS_STATE = true }

function M:handles(command)
	return HANDLED[command] == true
end

-- Restituisce la stringa XML per GET_EXTRAS_*, altrimenti nil
function M:handle(command, params)
	params = type(params) == "table" and params or {}
	log.debug(TAG, "proxy command " .. tostring(command) .. " id=" .. tostring(params.id) .. " value=" .. tostring(params.value))
	if command == "GET_EXTRAS_SETUP" then
		return self:publish_setup()
	elseif command == "GET_EXTRAS_STATE" then
		return self:publish_state()
	end

	local effects = self.effects
	local ack_value = current_key(self)
	if command == CMD_SELECT then
		local entry = gallery.find_by_key(effects.entries, params.value)
		if entry then
			ack_value = entry.key       -- conferma subito il valore richiesto: la UI non lo rimette indietro
			effects:select(entry)
		else
			log.warn(TAG, "extras: no such effect: " .. tostring(params.value))
		end
		self:publish_state(extras.state_xml({ { id = params.id or "effect", value = ack_value } }))
	elseif command == CMD_MODE then
		local wanted = tostring(params.value or "")
		if MODES[wanted] then
			effects:set_mode(wanted)
			ack_value = wanted
		else
			log.warn(TAG, "extras: unknown mode: " .. wanted)
			ack_value = current_mode(self)
		end
		self:publish_state(extras.state_xml({ { id = params.id or "mode", value = ack_value } }))
	elseif command == CMD_NEXT then
		effects:step(1)
		self:publish_state(extras.state_xml({ { id = params.id or "next", value = "" } }))
	elseif command == CMD_PREVIOUS then
		effects:step(-1)
		self:publish_state(extras.state_xml({ { id = params.id or "previous", value = "" } }))
	elseif command == CMD_REFRESH then
		effects:refresh()
		self:publish_state(extras.state_xml({ { id = params.id or "refresh", value = "" } }))
	elseif command == CMD_FIND then
		log.info(TAG, "Find Twinkly pressed in Extras")
		self.find()
		self:publish_state(extras.state_xml({ { id = params.id or "find", value = "" } }))
	end
	self:verify_later()
	return nil
end

-- Per l'azione "Dump Extras To Log" : l'XML inviato, per confrontarlo con quello che il Navigator mostra
function M:describe()
	return "extras enabled=" .. tostring(self.enabled) .. "\nSETUP: " .. self:setup_xml() .. "\nSTATE: " .. self:state_xml()
end

return M
