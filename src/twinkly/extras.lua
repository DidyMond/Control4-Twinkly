-- ============================================================
-- twinkly/extras.lua - costruttore XML per i Lighting Extras (PURO: Lua 5.1, nessun C4)
--
-- ORIGINALE (nessun codice della libreria Extras di Snap One): costruisce solo le stringhe XML del modello
-- documentato nel "Light V2 Extras Interface Library" e nell'esempio ufficiale `thermostat_v2/get extras setup.xml`:
--
--   <extras_setup><extra><section label="...">
--       <object type="list" id="..." label="..." command="..." value="...">
--           <list maxselections="1" minselections="1"><item text="..." value="..."/></list></object>
--       <object type="button" id="..." label="..." command="..."><buttontext>...</buttontext></object>
--   </section></extra></extras_setup>
--
--   <extras_state><extra><object id="..." value="..."/></extra></extras_state>
--
-- Lo schema esatto non e' documentato per intero: per questo il driver ha l'azione "Dump Extras To Log".
-- ============================================================

local M = {}

-- (il carattere e commerciale si costruisce con string.char: il lint dei moduli puri vieta i simboli bit a bit)
local AMP = string.char(38)
local ENTITIES = {
	[AMP] = AMP .. "amp;", ["<"] = AMP .. "lt;", [">"] = AMP .. "gt;", ['"'] = AMP .. "quot;", ["'"] = AMP .. "apos;",
}

function M.escape(text)
	text = tostring(text == nil and "" or text)
	return (text:gsub("[" .. AMP .. "<>\"']", ENTITIES))
end

local function attr(name, value)
	if value == nil then return "" end
	return string.format(' %s="%s"', name, M.escape(value))
end

-- object = { type = "list"|"button", id, label, command, value, hidden, readonly,
--            text (button), items = { {text, value}... } (list), extraparams = { {name, link}... } }
function M.object_xml(o)
	local out = { "<object" .. attr("type", o.type) .. attr("id", o.id) .. attr("label", o.label) ..
		attr("command", o.command) .. attr("value", o.value) ..
		(o.hidden and attr("hidden", "true") or "") .. (o.readonly and attr("readonly", "true") or "") .. ">" }
	if o.type == "button" then
		out[#out + 1] = "<buttontext>" .. M.escape(o.text or o.label) .. "</buttontext>"
	elseif o.type == "list" then
		out[#out + 1] = '<list maxselections="' .. (o.max_selections or 1) .. '" minselections="' ..
			(o.min_selections or 1) .. '">'
		for _, item in ipairs(o.items or {}) do
			out[#out + 1] = "<item" .. attr("text", item.text) .. attr("value", item.value) .. "/>"
		end
		out[#out + 1] = "</list>"
	end
	if o.extraparams and #o.extraparams > 0 then
		out[#out + 1] = "<extraparameters>"
		for _, p in ipairs(o.extraparams) do
			out[#out + 1] = "<param" .. attr("name", p.name) .. attr("object_link_id", p.link) .. "/>"
		end
		out[#out + 1] = "</extraparameters>"
	end
	out[#out + 1] = "</object>"
	return table.concat(out)
end

-- sections = { { label = "...", objects = { object... } }... }
function M.setup_xml(sections)
	local out = { "<extras_setup><extra>" }
	for _, s in ipairs(sections or {}) do
		out[#out + 1] = "<section" .. attr("label", s.label) .. ">"
		for _, o in ipairs(s.objects or {}) do out[#out + 1] = M.object_xml(o) end
		out[#out + 1] = "</section>"
	end
	out[#out + 1] = "</extra></extras_setup>"
	return table.concat(out)
end

-- states = { { id, value, hidden }... }: solo gli oggetti che si vogliono aggiornare o confermare
function M.state_xml(states)
	local out = { "<extras_state><extra>" }
	for _, s in ipairs(states or {}) do
		out[#out + 1] = "<object" .. attr("id", s.id) .. attr("value", s.value) ..
			(s.hidden ~= nil and attr("hidden", s.hidden and "true" or "false") or "") .. "/>"
	end
	out[#out + 1] = "</extra></extras_state>"
	return table.concat(out)
end

return M
