-- ============================================================
-- twinkly/healing.lua - ritrova il Twinkly quando il suo IP cambia
--
-- Il Twinkly non ha una DHCP reservation: se il router gli da' un altro indirizzo il driver resta offline.
-- Qui la politica: dopo qualche tentativo di connessione fallito (device -> on_lost) si cerca in rete un
-- Twinkly con la STESSA identita' (MAC) di quello conosciuto e, se lo si trova altrove, si aggiorna l'IP.
--
-- Cadenza: la prima ricerca subito, poi dopo 5, 15, 30 e 60 minuti. Se anche la quinta fallisce la ricerca
-- AUTOMATICA si ferma (un albero tolto a fine feste non deve far scansionare la rete per mesi): riparte da
-- sola solo quando il Twinkly torna online, oppure con l'azione Find Twinkly o cambiando IP Address.
--
-- opts: device, finder, enabled() -> bool, current_ip() -> string|nil, fallback_ips() -> lista di IP da cui
--       ricavare la sottorete, set_ip(ip) (aggiorna la proprieta' e riparte), on_found_list(results), now()
-- ============================================================

local log = require "lib.log"
local discovery = require "twinkly.discovery"

local TAG = "FIND"

local M = {}
M.__index = M

local COOLDOWNS_MS = { 0, 300000, 900000, 1800000, 3600000 }
local MAX_AUTO_SEARCHES = 5

function M.new(opts)
	return setmetatable({
		device = opts.device,
		finder = opts.finder,
		enabled = opts.enabled or function() return true end,
		current_ip = opts.current_ip or function() return nil end,
		fallback_ips = opts.fallback_ips or function() return {} end,
		set_ip = opts.set_ip,
		on_found_list = opts.on_found_list or function() end,
		now = opts.now or function() return 0 end,
		failures = 0,
		next_at = 0,
		paused = false,   -- ricerca automatica sospesa dopo MAX_AUTO_SEARCHES tentativi a vuoto
	}, M)
end

-- Sottorete da scansionare: quella dell'IP configurato; altrimenti l'ultimo IP buono, il controller...
function M:prefix()
	local first = self.current_ip()
	local p = first and discovery.prefix_of(first)
	if p then return p end
	for _, ip in ipairs(self.fallback_ips()) do
		p = discovery.prefix_of(ip)
		if p then return p end
	end
	return nil
end

-- Il device e' irraggiungibile da `streak` tentativi di fila. Parte da solo, con cadenza e solo se abilitato.
function M:on_lost(streak)
	if not self.enabled() then return end
	if self.paused then return end
	if self.finder:is_busy() then return end
	local id = self.device:identity()
	if not id then return end                  -- mai stato online: non si sa chi cercare
	if self.now() < self.next_at then return end
	log.info(TAG, string.format("the Twinkly is not answering at %s (%d attempts): looking for it on the network",
		tostring(self.current_ip()), streak or 0))
	self:run(id)
end

function M:run(id, manual)
	local prefix = self:prefix()
	local started = self.finder:search({ prefix = prefix, want = id }, function(results, matched)
		if matched then
			self:reset_cooldown()
			local old = self.current_ip()
			if old ~= matched.ip then
				log.warn(TAG, string.format("the Twinkly is now at %s (it was %s): updating IP Address",
					matched.ip, tostring(old)))
				self.set_ip(matched.ip)
			else
				log.info(TAG, "the Twinkly answers at the configured address again")
				self.device:wake()
			end
			return
		end
		if manual then
			log.warn(TAG, string.format("the Twinkly was not found on %s.x (%d Twinkly light(s) seen): " ..
				"set the IP Address by hand", tostring(prefix or "?"), #results))
			return
		end
		self.failures = self.failures + 1
		if self.failures >= MAX_AUTO_SEARCHES then
			self.paused = true
			log.warn(TAG, string.format("the Twinkly was not found on %s.x after %d searches: automatic search paused. " ..
				"It restarts when the Twinkly comes back online; use the Find Twinkly action or set IP Address to search again",
				tostring(prefix or "?"), self.failures))
			return
		end
		local wait = COOLDOWNS_MS[math.min(self.failures + 1, #COOLDOWNS_MS)]
		self.next_at = self.now() + wait
		log.warn(TAG, string.format("the Twinkly was not found on %s.x (%d Twinkly light(s) seen): next search in %d min",
			tostring(prefix or "?"), #results, math.floor(wait / 60000)))
	end)
	if not started then log.debug(TAG, "a search is already running") end
end

-- Azione "Find Twinkly": su richiesta. Con un'identita' nota cerca quello e aggiorna l'IP; altrimenti elenca
-- i Twinkly trovati (e se l'IP e' vuoto e ce n'e' uno solo lo adotta).
function M:find_now()
	if self.finder:is_busy() then
		log.info(TAG, "a search is already running")
		return false
	end
	local id = self.device:identity()
	if id then
		log.info(TAG, "looking for the known Twinkly on the network")
		self:run(id, true)
		return true
	end
	local prefix = self:prefix()
	log.info(TAG, "looking for Twinkly lights on the network")
	self.finder:search({ prefix = prefix }, function(results)
		self.on_found_list(results)
		if #results == 0 then
			log.warn(TAG, "no Twinkly found: set the IP Address by hand")
		end
		for _, r in ipairs(results) do
			log.info(TAG, string.format("found %s at %s (id %s)", tostring(r.info.name), r.ip,
				tostring(discovery.identity(r.info))))
		end
		local current = self.current_ip()
		for _, r in ipairs(results) do
			if r.ip == current then self.device:wake() end   -- risponde all'IP configurato: se era sospeso, riparte
		end
		if (current == nil or current == "") and #results == 1 then
			log.info(TAG, "only one Twinkly found: using " .. results[1].ip)
			self.set_ip(results[1].ip)
		elseif (current == nil or current == "") and #results > 1 then
			log.info(TAG, "several Twinkly lights found: copy the right address into IP Address")
		end
	end)
	return true
end

-- Dopo un esito positivo manuale o automatico si riparte da capo con la cadenza
function M:reset_cooldown()
	self.failures = 0
	self.next_at = 0
	self.paused = false
end

-- Il Twinkly e' tornato online: la prossima volta che sparira' si ricomincia da capo
function M:on_online()
	self:reset_cooldown()
end

return M
