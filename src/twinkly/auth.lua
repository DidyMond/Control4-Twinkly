-- ============================================================
-- twinkly/auth.lua - login/verify, scadenza del token, anti ping-pong
--
-- Il Twinkly ha UN solo token valido alla volta: un nuovo login invalida il
-- precedente, anche quello dell'app Twinkly. Se app e driver fanno login a
-- turno, ciascuno invalida l'altro all'infinito ("ping-pong"). Regole:
--   * reattivo: 401 -> invalidate() -> nuovo login e un solo retry (client.lua);
--   * proattivo: un token piu' vecchio di REFRESH_AFTER_S si rinnova al momento
--     della richiesta (nessun timer: non servono login in piu');
--   * anti ping-pong: al massimo MAX_RELOGINS re-login in WINDOW_S secondi;
--     superato il limite, ensure() fallisce con "contention" per un periodo che
--     raddoppia (30, 60, 120, 240, 300 s) e il driver non fa login.
-- Il token non si logga mai e non si salva su disco.
-- ============================================================

local log = require "lib.log"
local util = require "lib.util"
local protocol = require "twinkly.protocol"

local TAG = "AUTH"

local M = {}
M.__index = M

local TOKEN_TTL_S = 14400        -- expires_in dichiarato dal dispositivo
local REFRESH_AFTER_S = 12600    -- 3,5 h
local WINDOW_S = 30
local MAX_RELOGINS = 2
local BLOCK_STEPS_S = { 30, 60, 120, 240, 300 }

-- opts: http (twinkly.http), clock (function -> secondi), rng (function -> byte 0..255)
function M.new(opts)
	local self = setmetatable({
		http = opts.http,
		clock = opts.clock or os.time,
		rng = opts.rng,
		token_value = nil,
		login_at = nil,
		ttl = TOKEN_TTL_S,
		relogins = {},        -- istanti dei re-login recenti (dopo un 401/scadenza)
		invalidations = 0,
		blocked_until = 0,
		block_level = 0,
		last_block_at = nil,
		logging_in = false,
		waiters = {},
		last_failure = nil,
	}, M)
	return self
end

function M:token()
	return self.token_value
end

function M:has_token()
	return self.token_value ~= nil
end

-- Vero se siamo in "contesa" (login sospesi per l'anti ping-pong).
function M:is_blocked()
	return self.clock() < self.blocked_until
end

function M:blocked_for()
	return math.max(0, self.blocked_until - self.clock())
end

-- Il token non e' piu' valido (401, cambio IP, ...). reason e' solo per il log.
function M:invalidate(reason)
	if self.token_value then
		log.debug(TAG, "token discarded (" .. tostring(reason or "?") .. ")")
	end
	self.token_value = nil
	self.login_at = nil
	if reason == "401" then
		self.invalidations = self.invalidations + 1
	end
end

-- Azzera tutto (cambio di IP: il token vale solo per quel dispositivo).
function M:reset()
	self.token_value = nil
	self.login_at = nil
	self.relogins = {}
	self.blocked_until = 0
	self.block_level = 0
	self.last_block_at = nil
	self.last_failure = nil
	-- un eventuale login in corso finira' da solo e verra' scartato dal generation counter;
	-- chi aspettava non viene richiamato (il chiamante sta azzerando tutto)
	self.generation = (self.generation or 0) + 1
	self.logging_in = false
	self.waiters = {}
end

local function token_is_fresh(self)
	if not self.token_value or not self.login_at then return false end
	return (self.clock() - self.login_at) < REFRESH_AFTER_S
end

-- Registra un re-login (cioe' un login dopo un token invalidato) e decide se
-- il limite anti ping-pong e' stato superato.
local function register_relogin(self)
	local now = self.clock()
	local recent = {}
	for _, t in ipairs(self.relogins) do
		if now - t < WINDOW_S then recent[#recent + 1] = t end
	end
	self.relogins = recent
	if #recent >= MAX_RELOGINS then
		-- se l'ultimo blocco e' lontano, riparte dal primo gradino
		if self.last_block_at and now - self.last_block_at > 600 then self.block_level = 0 end
		self.block_level = math.min(self.block_level + 1, #BLOCK_STEPS_S)
		local wait = BLOCK_STEPS_S[self.block_level]
		self.blocked_until = now + wait
		self.last_block_at = now
		self.relogins = {}
		log.warn(TAG, string.format(
			"token invalidated %d times in %d s: another client (the Twinkly app?) keeps logging in. " ..
			"Pausing logins for %d s", MAX_RELOGINS, WINDOW_S, wait))
		return false
	end
	recent[#recent + 1] = now
	return true
end

-- Chiama cb(ok, err) quando c'e' un token valido (err: "contention" | "login" | "verify" | "transport" | "unsupported").
-- Se il token e' fresco risponde subito; altrimenti fa login + verify.
function M:ensure(cb)
	if token_is_fresh(self) then
		cb(true)
		return
	end
	if self:is_blocked() then
		cb(false, "contention")
		return
	end
	table.insert(self.waiters, cb)
	if self.logging_in then return end

	-- un re-login conta per l'anti ping-pong solo se c'e' stato un token prima
	if self.invalidations > 0 or self.login_at ~= nil then
		if not register_relogin(self) then
			local waiters = self.waiters
			self.waiters = {}
			for _, w in ipairs(waiters) do w(false, "contention") end
			return
		end
	end
	self:login()
end

local function finish_login(self, generation, ok, err)
	if generation ~= self.generation then return end -- reset() nel frattempo: scarta
	self.logging_in = false
	self.last_failure = (not ok) and err or nil
	local waiters = self.waiters
	self.waiters = {}
	for _, w in ipairs(waiters) do
		local good, bad = pcall(w, ok, err)
		if not good then log.unhandled(TAG, "error in auth waiter: " .. tostring(bad)) end
	end
end

-- login + verify (usati direttamente anche dai test)
function M:login()
	self.logging_in = true
	self.generation = self.generation or 0
	local generation = self.generation

	local challenge = util.base64_encode(util.random_bytes(32, self.rng))
	log.debug(TAG, "login")
	self.http:send({ method = "POST", path = "login", body = { challenge = challenge } }, function(res)
		if res.kind == "transport" then
			return finish_login(self, generation, false, "transport")
		end
		if res.kind ~= "ok" then
			log.warn(TAG, "login rejected: " .. protocol.describe(res))
			return finish_login(self, generation, false, "login")
		end
		local token = res.data.authentication_token
		local response = res.data["challenge-response"]
		if type(token) ~= "string" or token == "" then
			log.warn(TAG, "login answered without a token")
			return finish_login(self, generation, false, "login")
		end
		local ttl = tonumber(res.data.authentication_token_expires_in)

		-- verify: il challenge-response si rimanda com'e' (non lo validiamo: serve a un
		-- client per autenticare il dispositivo, non al contrario)
		local function after_verify(vres, retried)
			if vres.kind == "transport" then
				return finish_login(self, generation, false, "transport")
			end
			if vres.kind == "ok" then
				self.token_value = token
				self.login_at = self.clock()
				self.ttl = ttl or TOKEN_TTL_S
				self.invalidations = 0
				log.info(TAG, "authenticated")
				return finish_login(self, generation, true)
			end
			if not retried then
				-- xled ha due varianti della chiave: "challenge-response" (documentata) e
				-- "challenge_response". Un solo secondo tentativo con l'altra.
				log.debug(TAG, "verify refused (" .. protocol.describe(vres) .. "), retrying with underscore key")
				self.http:send({ method = "POST", path = "verify", token = token,
					body = { challenge_response = response } }, function(r2) after_verify(r2, true) end)
				return
			end
			log.warn(TAG, "verify rejected: " .. protocol.describe(vres))
			return finish_login(self, generation, false, "verify")
		end

		self.http:send({ method = "POST", path = "verify", token = token,
			body = { ["challenge-response"] = response } }, function(vres) after_verify(vres, false) end)
	end)
end

return M
