-- ============================================================
-- twinkly/ramp.lua - pianificazione della rampa di luminosita' emulata (PURO)
--
-- led/out/brightness non ha nessuna rampa: e' un valore assoluto istantaneo. Per un
-- RATE lungo (Programming, Scenes) si emula con passi a intervalli regolari.
--   plan(from, to, duration_ms, step_ms, max_steps) -> lista di { dt, value }
-- dt = attesa (ms) dal passo precedente; l'ultimo valore e' sempre `to`.
-- Un passo ogni >= step_ms (default 500): il Twinkly e' un microcontrollore e il
-- limite reale di richieste/s e' da misurare su hardware, quindi si resta prudenti.
-- ============================================================

local M = {}

M.MIN_DURATION_MS = 1000 -- sotto questa durata si imposta direttamente il valore finale
M.STEP_MS = 500
M.MAX_STEPS = 40

function M.plan(from, to, duration_ms, step_ms, max_steps)
	step_ms = step_ms or M.STEP_MS
	max_steps = max_steps or M.MAX_STEPS
	if from == to or duration_ms < step_ms then
		return { { dt = 0, value = to } }
	end
	local n = math.floor(duration_ms / step_ms)
	if n < 1 then n = 1 end
	if n > max_steps then n = max_steps end
	local steps = {}
	local last_value, last_at = from, 0
	for i = 1, n do
		local value = math.floor(from + (to - from) * i / n + 0.5)
		if i == n then value = to end
		local at = math.floor(duration_ms * i / n)
		if value ~= last_value then
			steps[#steps + 1] = { dt = at - last_at, value = value }
			last_value, last_at = value, at
		elseif i == n then
			steps[#steps + 1] = { dt = at - last_at, value = value }
		end
	end
	return steps
end

return M
