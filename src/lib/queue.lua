-- ============================================================
-- lib/queue.lua - coda di job SERIALIZZATA con priorita' (Lua 5.1 puro)
--
-- Un solo job alla volta: il Twinkly e' un microcontrollore e non e'
-- documentato che regga richieste parallele. Ogni job e' una funzione
-- fn(done) che DEVE chiamare done() una volta sola quando ha finito.
--
--   local q = Queue.new({ max = 20, now = function() return ms end })
--   q:push({ fn = function(done) ... done() end,
--            priority = 1,          -- 1 = comando utente, 2 = conferma, 3 = polling
--            key = "brightness",    -- opzionale: un job in attesa con la stessa chiave e' sostituito
--            expires = 10000,       -- opzionale: ms di attesa massima in coda
--            on_drop = function(reason) end })  -- "superseded" | "expired" | "overflow" | "cleared"
--
-- Un job gia' in esecuzione non si interrompe mai (clear() svuota solo l'attesa).
-- ============================================================

local M = {}
M.__index = M

function M.new(opts)
	opts = opts or {}
	return setmetatable({
		max = opts.max or 20,
		now = opts.now or function() return 0 end,
		on_error = opts.on_error,   -- function(err): errore lanciato da un job
		pending = {},               -- job in attesa, ordine di arrivo
		busy = false,
		pumping = false,
		seq = 0,
	}, M)
end

local function drop(job, reason)
	if job.on_drop then pcall(job.on_drop, reason) end
end

-- Posizione del job da eliminare per far posto: priorita' piu' bassa (numero piu' alto),
-- a parita' il piu' vecchio. nil se il nuovo job vale meno di tutti.
local function overflow_victim(self, new_priority)
	local victim, vi
	for i, job in ipairs(self.pending) do
		if not victim or job.priority > victim.priority then
			victim, vi = job, i
		end
	end
	if victim and victim.priority >= new_priority then return vi end
	return nil
end

function M:push(job)
	job.priority = job.priority or 2
	job.queued_at = self.now()
	self.seq = self.seq + 1
	job.seq = self.seq

	if job.key then
		for i, other in ipairs(self.pending) do
			if other.key == job.key then
				table.remove(self.pending, i)
				drop(other, "superseded")
				break
			end
		end
	end

	if #self.pending >= self.max then
		local vi = overflow_victim(self, job.priority)
		if not vi then
			drop(job, "overflow")
			return false
		end
		drop(table.remove(self.pending, vi), "overflow")
	end

	-- inserimento ordinato: priorita' crescente, a parita' per ordine di arrivo
	local pos = #self.pending + 1
	for i, other in ipairs(self.pending) do
		if other.priority > job.priority then pos = i break end
	end
	table.insert(self.pending, pos, job)
	self:pump()
	return true
end

function M:pump()
	if self.pumping then return end
	self.pumping = true
	while not self.busy and #self.pending > 0 do
		local job = table.remove(self.pending, 1)
		if job.expires and self.now() - job.queued_at > job.expires then
			drop(job, "expired")
		else
			self.busy = true
			local finished = false
			local function done()
				if finished then return end
				finished = true
				self.busy = false
				self:pump()
			end
			local ok, err = pcall(job.fn, done)
			if not ok then
				if self.on_error then pcall(self.on_error, err) end
				done()
			end
		end
	end
	self.pumping = false
end

-- Svuota i job in attesa (quello in corso finisce da solo).
function M:clear(reason)
	local old = self.pending
	self.pending = {}
	for _, job in ipairs(old) do drop(job, reason or "cleared") end
end

function M:length()
	return #self.pending
end

return M
