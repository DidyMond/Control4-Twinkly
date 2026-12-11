-- M3b: Lighting Extras (XML, scheda "Effects" del Navigator, comandi dal proxy)
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"
local extras = require "twinkly.extras"

-- ---------------- XML (puro) ----------------
t.test("escape dei caratteri speciali", function()
	t.eq(extras.escape([[a&b<c>"d'e]]), "a&amp;b&lt;c&gt;&quot;d&apos;e")
	t.eq(extras.escape(nil), "")
end)

t.test("setup_xml: sezioni, lista con elementi, pulsante con testo", function()
	local xml = extras.setup_xml({
		{ label = "Effects", objects = {
			{ type = "list", id = "effect", label = "Effect", command = "CMD", value = "u1",
				items = { { text = "Rotor & Co", value = "u1" }, { text = "Snow", value = "u2" } } },
			{ type = "button", id = "next", label = "Next", command = "NEXT", text = "Next" },
		} },
	})
	t.eq(xml, '<extras_setup><extra><section label="Effects">' ..
		'<object type="list" id="effect" label="Effect" command="CMD" value="u1">' ..
		'<list maxselections="1" minselections="1"><item text="Rotor &amp; Co" value="u1"/>' ..
		'<item text="Snow" value="u2"/></list></object>' ..
		'<object type="button" id="next" label="Next" command="NEXT"><buttontext>Next</buttontext></object>' ..
		'</section></extra></extras_setup>')
end)

t.test("state_xml: solo gli oggetti indicati; extraparams", function()
	t.eq(extras.state_xml({ { id = "effect", value = "u2" } }),
		'<extras_state><extra><object id="effect" value="u2"/></extra></extras_state>')
	t.eq(extras.state_xml({ { id = "x", hidden = true } }),
		'<extras_state><extra><object id="x" hidden="true"/></extra></extras_state>')
	t.contains(extras.object_xml({ type = "button", id = "b", extraparams = { { name = "possibleoptions", link = "2" } } }),
		'<extraparameters><param name="possibleoptions" object_link_id="2"/></extraparameters>')
end)

-- ---------------- scheda Effects (device reale su stub) ----------------
local function setup()
	local rig = Rig.new()
	t.truthy(rig.online())
	local ExtrasUI = require "twinkly.extras_ui"
	local sent = {}
	local ui = ExtrasUI.new({ effects = rig.device.effects, send = function(command, params)
		sent[#sent + 1] = { command = command, params = params }
	end })
	return rig, ui, sent
end

local function clear(list)
	for i = #list, 1, -1 do list[i] = nil end
end

local function of(sent, command)
	local out = {}
	for _, s in ipairs(sent) do if s.command == command then out[#out + 1] = s end end
	return out
end

t.test("on_gallery: has_extras e EXTRAS_SETUP_CHANGED con tutta la galleria (parametro XML)", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	local caps = of(sent, "DYNAMIC_CAPABILITIES_CHANGED")
	t.eq(caps[1].params.HAS_EXTRAS, true)    -- in maiuscolo e in minuscolo, come i driver Control4
	t.eq(caps[2].params.has_extras, true)
	local xml = of(sent, "EXTRAS_SETUP_CHANGED")[1].params.XML
	t.contains(xml, '<object type="list" id="effect" label="Effect" command="EXTRAS_EFFECT" value="00000000-0000-0000-0000-000000000001">')
	t.contains(xml, '<item text="Rotor" value="00000000-0000-0000-0000-000000000001"/>')
	t.contains(xml, '<item text="Effect 3" value="10000000-0000-0000-0000-000000000002"/>')
	t.contains(xml, 'command="EXTRAS_NEXT"')
	ui:on_gallery()      -- ogni invio della configurazione conferma anche la capability
	t.eq(#of(sent, "DYNAMIC_CAPABILITIES_CHANGED"), 4)
	t.eq(#of(sent, "EXTRAS_SETUP_CHANGED"), 2)
end)

t.test("galleria vuota (albero offline da prima dell'avvio): la scheda resta, col solo pulsante Find Twinkly", function()
	local rig, ui, sent = setup()
	rig.device.effects.entries = {}
	ui:on_gallery()
	t.eq(of(sent, "DYNAMIC_CAPABILITIES_CHANGED")[2].params.has_extras, true)
	local xml = of(sent, "EXTRAS_SETUP_CHANGED")[1].params.XML
	t.contains(xml, '<section label="Connection"><object type="button" id="find" label="Find Twinkly" command="EXTRAS_FIND">')
	t.falsy(xml:find('id="effect"', 1, true))
	t.falsy(xml:find('id="mode"', 1, true))
end)

t.test("con la galleria: sezione Connection con Find Twinkly in coda alle altre", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	local xml = of(sent, "EXTRAS_SETUP_CHANGED")[1].params.XML
	t.contains(xml, '<section label="Mode">')
	t.contains(xml, '<section label="Effects">')
	t.contains(xml, '<section label="Connection">')
	t.truthy(xml:find("Effects", 1, true) < xml:find("Connection", 1, true))
end)

t.test("pulsante Find Twinkly: avvia la ricerca, conferma il pulsante", function()
	local rig = Rig.new()
	t.truthy(rig.online())
	local ExtrasUI = require "twinkly.extras_ui"
	local sent, finds = {}, 0
	local ui = ExtrasUI.new({ effects = rig.device.effects, find = function() finds = finds + 1 end,
		send = function(command, params) sent[#sent + 1] = { command = command, params = params } end })
	t.truthy(ui:handles("EXTRAS_FIND"))
	t.falsy(ui:handle("EXTRAS_FIND", { id = "find" }))
	t.eq(finds, 1)
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'id="find"')
end)

t.test("scelta nella lista: parte il movie, la UI riceve subito il valore richiesto e poi quello vero", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	clear(sent)
	local snow = rig.device.effects.entries[2]
	t.falsy(ui:handle("EXTRAS_EFFECT", { id = "effect", value = snow.key }))
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Snow")
	local states = of(sent, "EXTRAS_STATE_CHANGED")
	t.contains(states[1].params.XML, 'id="effect" value="' .. snow.key .. '"')
	-- dopo qualche secondo lo stato vero
	clear(sent)
	rig.env.advance(3500)
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'value="' .. snow.key .. '"')
end)

t.test("la UI e' sempre aggiornata anche se la selezione fallisce (lo stato vero dopo 3 s)", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	rig.stub.disabled["movies/current"] = true
	rig.stub.disabled["led/movies/current"] = true
	clear(sent)
	ui:handle("EXTRAS_EFFECT", { id = "effect", value = rig.device.effects.entries[2].key })
	rig.env.advance(3500)
	local last = of(sent, "EXTRAS_STATE_CHANGED")
	t.contains(last[#last].params.XML, 'value="00000000-0000-0000-0000-000000000001"')   -- ancora Rotor
end)

t.test("Next / Previous / Refresh: eseguono e confermano il pulsante", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	clear(sent)
	ui:handle("EXTRAS_NEXT", { id = "next" })
	rig.env.advance(0)
	t.eq(rig.device.effects.current.label, "Snow")
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'id="next"')
	ui:handle("EXTRAS_PREVIOUS", { id = "previous" })
	rig.env.advance(0)
	t.eq(rig.device.effects.current.label, "Rotor")
	local n = #rig.env.calls("GET", "movies")
	ui:handle("EXTRAS_REFRESH", { id = "refresh" })
	rig.env.advance(0)
	t.eq(#rig.env.calls("GET", "movies"), n + 1)
end)

t.test("GET_EXTRAS_SETUP / GET_EXTRAS_STATE: notify e valore di ritorno", function()
	local rig, ui, sent = setup()
	local xml = ui:handle("GET_EXTRAS_SETUP", {})
	t.contains(xml, "<extras_setup>")
	t.eq(of(sent, "EXTRAS_SETUP_CHANGED")[1].params.XML, xml)
	t.contains(ui:handle("GET_EXTRAS_STATE", {}), "<extras_state>")
	t.truthy(ui:handles("EXTRAS_NEXT"))
	t.falsy(ui:handles("SET_BRIGHTNESS_TARGET"))
	t.contains(ui:describe(), "SETUP: <extras_setup>")
end)

t.test("valore sconosciuto: nessuna scrittura e la UI torna alla voce corrente", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	rig.stub.posts = {}
	clear(sent)
	ui:handle("EXTRAS_EFFECT", { id = "effect", value = "boh" })
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'value="00000000-0000-0000-0000-000000000001"')
end)

t.test("lista Mode: Movie / Playlist, con il valore del modo attuale", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	local xml = of(sent, "EXTRAS_SETUP_CHANGED")[1].params.XML
	t.contains(xml, '<section label="Mode"><object type="list" id="mode" label="Mode" command="EXTRAS_MODE" value="movie">')
	t.contains(xml, '<item text="Playlist" value="playlist"/><item text="Color" value="color"/>')
	t.contains(ui:state_xml(), '<object id="mode" value="movie"/>')
end)

t.test("scelta Playlist dalla scheda: POST led/mode playlist, conferma subito e poi lo stato vero", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	clear(sent)
	rig.stub.posts = {}
	t.falsy(ui:handle("EXTRAS_MODE", { id = "mode", value = "playlist" }))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "playlist")
	t.same(rig.stub.posts[1].body, { mode = "playlist" })
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'id="mode" value="playlist"')
	clear(sent)
	rig.env.advance(3500)
	t.contains(of(sent, "EXTRAS_STATE_CHANGED")[1].params.XML, 'id="mode" value="playlist"')
	-- e di nuovo Movie
	ui:handle("EXTRAS_MODE", { id = "mode", value = "movie" })
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("cambio di modo fatto fuori (app Twinkly): la lista Mode lo segue", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	rig.device.handlers.on_mode = function() ui:on_effect() end
	clear(sent)
	rig.stub.mode = "playlist"
	rig.env.advance(10000)
	local states = of(sent, "EXTRAS_STATE_CHANGED")
	t.truthy(#states >= 1)
	t.contains(states[#states].params.XML, 'id="mode" value="playlist"')
	rig.stub.mode = "color"
	rig.env.advance(10000)
	states = of(sent, "EXTRAS_STATE_CHANGED")
	t.contains(states[#states].params.XML, 'id="mode" value="color"')
	rig.stub.mode = "demo"
	rig.env.advance(10000)
	states = of(sent, "EXTRAS_STATE_CHANGED")
	t.contains(states[#states].params.XML, 'id="mode" value=""')    -- demo/effect/off: nessuna voce selezionata
end)

t.test("scelta Color dalla scheda: l'albero torna sull'ultimo colore", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	rig.stub.posts = {}
	ui:handle("EXTRAS_MODE", { id = "mode", value = "color" })
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.same(rig.stub.posts[1].body, { mode = "color" })
end)

t.test("modo sconosciuto dalla scheda: nessuna scrittura", function()
	local rig, ui, sent = setup()
	ui:on_gallery()
	rig.stub.posts = {}
	ui:handle("EXTRAS_MODE", { id = "mode", value = "boh" })
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

t.finish()
