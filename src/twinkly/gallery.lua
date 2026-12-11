-- ============================================================
-- twinkly/gallery.lua - la "galleria": movies salvati + effetti di fabbrica (PURO: Lua 5.1, nessun C4)
--
-- Nessuna tabella di nomi : i movies hanno il nome che da' il dispositivo, gli effetti di
-- fabbrica compaiono come "Effect N" (N = posizione 1-based nella lista del dispositivo). La chiave stabile di
-- una voce e' lo unique_id (UUID), mai l'indice ne' il nome.
--
--   entry = { kind = "movie"|"effect", id = <id sul dispositivo>, uid = "<UUID>"|nil, key = "<uid o kind:id>",
--             label = "<etichetta univoca>" }
-- ============================================================

local M = {}

local MAX_LABEL = 48

-- Le liste di proprieta' Control4 sono separate da virgole: nelle etichette non devono comparire.
local function clean(text)
	text = tostring(text or ""):gsub("[,\r\n]", " "):gsub("%s+", " ")
	text = text:gsub("^%s+", ""):gsub("%s+$", "")
	if #text > MAX_LABEL then text = text:sub(1, MAX_LABEL) end
	return text
end

local function key_of(kind, id, uid)
	if type(uid) == "string" and uid ~= "" then return uid end
	return kind .. ":" .. tostring(id)
end

-- movies = [ {id, uid, name} ], effects = [ {id, uid} ]; opts.show_effects (default true)
function M.build(movies, effects, opts)
	local show_effects = not (opts and opts.show_effects == false)
	local entries = {}
	for i, m in ipairs(movies or {}) do
		local label = clean(m.name)
		if label == "" then label = "Movie " .. i end
		entries[#entries + 1] = { kind = "movie", id = m.id, uid = m.uid, key = key_of("movie", m.id, m.uid), label = label }
	end
	if show_effects then
		for i, e in ipairs(effects or {}) do
			entries[#entries + 1] = { kind = "effect", id = e.id, uid = e.uid, key = key_of("effect", e.id, e.uid),
				label = "Effect " .. i }
		end
	end

	-- etichette univoche (servono come valori delle liste): i duplicati prendono " (M<id>)" / " (E<id>)"
	local counts = {}
	for _, e in ipairs(entries) do counts[e.label:lower()] = (counts[e.label:lower()] or 0) + 1 end
	for _, e in ipairs(entries) do
		if counts[e.label:lower()] > 1 then
			e.label = e.label .. " (" .. (e.kind == "movie" and "M" or "E") .. tostring(e.id) .. ")"
		end
	end
	local seen = {}
	for _, e in ipairs(entries) do
		local n, base = 1, e.label
		while seen[e.label:lower()] do
			n = n + 1
			e.label = base .. " #" .. n
		end
		seen[e.label:lower()] = true
	end
	return entries
end

function M.labels(entries)
	local out = {}
	for i, e in ipairs(entries or {}) do out[i] = e.label end
	return out
end

function M.find_by_key(entries, key)
	if key == nil then return nil end
	for _, e in ipairs(entries or {}) do
		if e.key == key then return e end
	end
	return nil
end

function M.find_by_label(entries, label)
	if type(label) ~= "string" then return nil end
	local want = label:lower():gsub("^%s+", ""):gsub("%s+$", "")
	for _, e in ipairs(entries or {}) do
		if e.label:lower() == want then return e end
	end
	return nil
end

-- "Select Effect By ID": un UUID, oppure "movie:N" / "effect:N" con N = id sul dispositivo (0-based).
function M.find_by_id(entries, text)
	if type(text) ~= "string" then return nil end
	text = text:gsub("^%s+", ""):gsub("%s+$", "")
	if text == "" then return nil end
	local lower = text:lower()
	for _, e in ipairs(entries or {}) do
		if e.uid and e.uid:lower() == lower then return e end
	end
	local kind, n = lower:match("^(%a+)%s*:%s*(%d+)$")
	if kind == "movie" or kind == "effect" then
		for _, e in ipairs(entries or {}) do
			if e.kind == kind and e.id == tonumber(n) then return e end
		end
	end
	return nil
end

-- Voce successiva/precedente (dir = 1 / -1), circolare. Senza voce corrente: prima / ultima.
function M.neighbor(entries, current_key, dir)
	local n = #(entries or {})
	if n == 0 then return nil end
	local idx
	for i, e in ipairs(entries) do
		if e.key == current_key then idx = i break end
	end
	if not idx then return dir >= 0 and entries[1] or entries[n] end
	return entries[((idx - 1 + (dir >= 0 and 1 or -1)) % n) + 1]
end

-- Le due liste sono uguali (stesse chiavi ed etichette, stesso ordine)?
function M.same(a, b)
	a, b = a or {}, b or {}
	if #a ~= #b then return false end
	for i = 1, #a do
		if a[i].key ~= b[i].key or a[i].label ~= b[i].label then return false end
	end
	return true
end

-- Voce corrente dal modo letto: movie -> per unique_id (o id); effect -> dall'effetto corrente {id, uid}
function M.current(entries, mode, effect_current)
	if not mode then return nil end
	if mode.mode == "movie" then
		for _, e in ipairs(entries or {}) do
			if e.kind == "movie" and ((mode.unique_id and e.uid == mode.unique_id) or
				(mode.unique_id == nil and mode.id ~= nil and e.id == mode.id)) then
				return e
			end
		end
	elseif mode.mode == "effect" and effect_current then
		for _, e in ipairs(entries or {}) do
			if e.kind == "effect" and ((effect_current.uid and e.uid == effect_current.uid) or
				(effect_current.uid == nil and effect_current.id ~= nil and e.id == effect_current.id)) then
				return e
			end
		end
	end
	return nil
end

return M
