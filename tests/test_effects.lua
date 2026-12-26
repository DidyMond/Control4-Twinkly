-- Galleria (movies + effetti), voce corrente, selezione, comandi di programmazione, timer del dispositivo
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"
local gallery = require "twinkly.gallery"
local protocol = require "twinkly.protocol"

-- ---------------- gallery (puro) ----------------
local MOVIES = {
	{ id = 0, uid = "m-0", name = "Rotor" },
	{ id = 1, uid = "m-1", name = "Snow" },
}
local EFFECTS = { { id = 0, uid = "e-0" }, { id = 1, uid = "e-1" } }

t.test("gallery.build: movies col nome del dispositivo, effetti come 'Effect N', chiave = unique_id", function()
	local e = gallery.build(MOVIES, EFFECTS)
	t.same(gallery.labels(e), { "Rotor", "Snow", "Effect 1", "Effect 2" })
	t.eq(e[1].key, "m-0")
	t.eq(e[3].kind, "effect")
	t.eq(e[4].id, 1)
end)

t.test("gallery.build: senza effetti di fabbrica; senza unique_id la chiave e' kind:id", function()
	local e = gallery.build({ { id = 4, name = "X" } }, EFFECTS, { show_effects = false })
	t.eq(#e, 1)
	t.eq(e[1].key, "movie:4")
end)

t.test("gallery.build: etichette univoche, virgole tolte, nome vuoto", function()
	local e = gallery.build({
		{ id = 0, uid = "a", name = "Snow" }, { id = 1, uid = "b", name = "snow" },
		{ id = 2, uid = "c", name = "Effect 1" }, { id = 3, uid = "d", name = "A,B" }, { id = 4, uid = "f", name = "" },
	}, EFFECTS)
	local seen = {}
	for _, x in ipairs(e) do
		t.falsy(seen[x.label:lower()], "etichetta duplicata: " .. x.label)
		seen[x.label:lower()] = true
		t.falsy(x.label:find(",", 1, true))
	end
	t.eq(e[1].label, "Snow (M0)")
	t.eq(e[5].label, "Movie 5")
end)

t.test("gallery: find_by_id (UUID, movie:N, effect:N), find_by_label senza maiuscole, neighbor circolare", function()
	local e = gallery.build(MOVIES, EFFECTS)
	t.eq(gallery.find_by_id(e, "M-1").label, "Snow")
	t.eq(gallery.find_by_id(e, "effect:1").label, "Effect 2")
	t.eq(gallery.find_by_id(e, "movie : 0").label, "Rotor")
	t.falsy(gallery.find_by_id(e, "nope"))
	t.eq(gallery.find_by_label(e, " effect 1 ").key, "e-0")
	t.eq(gallery.neighbor(e, "e-1", 1).key, "m-0")     -- dopo l'ultimo: il primo
	t.eq(gallery.neighbor(e, "m-0", -1).key, "e-1")    -- prima del primo: l'ultimo
	t.eq(gallery.neighbor(e, nil, 1).key, "m-0")
	t.eq(gallery.neighbor(e, nil, -1).key, "e-1")
	t.falsy(gallery.neighbor({}, nil, 1))
end)

t.test("gallery.current: movie per unique_id, effetto da led/effects/current", function()
	local e = gallery.build(MOVIES, EFFECTS)
	t.eq(gallery.current(e, { mode = "movie", unique_id = "m-1" }).label, "Snow")
	t.eq(gallery.current(e, { mode = "movie", id = 0 }).label, "Rotor")
	t.eq(gallery.current(e, { mode = "effect" }, { id = 1, uid = "e-1" }).label, "Effect 2")
	t.falsy(gallery.current(e, { mode = "color" }))
	t.falsy(gallery.current(e, { mode = "effect" }))   -- id dell'effetto non ancora letto
end)

t.test("gallery.same", function()
	t.truthy(gallery.same(gallery.build(MOVIES, EFFECTS), gallery.build(MOVIES, EFFECTS)))
	t.falsy(gallery.same(gallery.build(MOVIES, EFFECTS), gallery.build(MOVIES, {})))
end)

-- ---------------- protocol ----------------
t.test("protocol: parse_movies / parse_effects / parse_effect_current", function()
	local m = protocol.parse_movies({ movies = { { id = 0, unique_id = "u", name = "Rotor" }, { id = "2" }, "x" } })
	t.eq(#m, 2)
	t.eq(m[1].name, "Rotor")
	t.eq(m[2].id, 2)
	t.eq(#protocol.parse_movies({}), 0)
	t.eq(#protocol.parse_movies({ code = 1000 }), 0)
	local e = protocol.parse_effects({ effects_number = 3, unique_ids = { "a", "b", "c" } })
	t.eq(#e, 3)
	t.eq(e[3].id, 2)
	t.eq(e[3].uid, "c")
	t.eq(#protocol.parse_effects({ effects_number = 2 }), 2)
	t.eq(protocol.parse_effect_current({ preset_id = 4, unique_id = "u" }).id, 4)
	t.eq(protocol.parse_effect_current({ effect_id = 1 }).id, 1)
	t.falsy(protocol.parse_effect_current({}))
	t.same(protocol.timer_disable_body(3600.7), { time_on = -1, time_off = -1, time_now = 3600 })
	t.eq(protocol.parse_timer({ time_on = 1, time_off = 2, time_now = 99 }).time_now, 99)
end)

-- ---------------- device + effects ----------------
local function started(opts)
	local rig = Rig.new(opts)
	t.truthy(rig.online())
	rig.env.clear_notifies()
	rig.stub.posts = {}
	return rig
end

local function labels(rig)
	return gallery.labels(rig.device.effects.entries)
end

local function last_effect(rig)
	return rig.events.effect[#rig.events.effect]
end

local function posts(rig)
	local out = {}
	for _, p in ipairs(rig.stub.posts) do out[#out + 1] = p.path end
	return out
end

t.test("connessione: la galleria si legge e la voce corrente e' quella del dispositivo (senza evento)", function()
	local rig = started()
	t.same(labels(rig), { "Rotor", "Snow", "Peachy", "Effect 1", "Effect 2", "Effect 3" })
	t.eq(#rig.events.gallery, 1)
	local cur = last_effect(rig)
	t.eq(cur.entry.label, "Rotor")
	t.falsy(cur.announce)   -- la prima lettura dopo la connessione non e' un cambiamento
end)

t.test("luce spenta all'avvio e poi accesa: la voce corrente non e' un 'cambiamento' (niente Effect Changed)", function()
	local rig = Rig.new({ stub = { mode = "off" } })
	t.truthy(rig.online())
	t.falsy(rig.device.effects.current)
	rig.stub.mode = "movie"
	rig.env.advance(10000)
	t.eq(last_effect(rig).entry.label, "Rotor")
	t.falsy(last_effect(rig).announce)
	rig.stub.movie = rig.stub.movies[2]      -- un cambio vero, dopo: si annuncia
	rig.env.advance(10000)
	t.eq(last_effect(rig).entry.label, "Snow")
	t.truthy(last_effect(rig).announce)
end)

t.test("selezione esplicita a luce spenta all'avvio: l'evento parte", function()
	local rig = Rig.new({ stub = { mode = "off" } })
	t.truthy(rig.online())
	rig.device.effects:select_label("Snow")
	rig.env.advance(0)
	t.truthy(last_effect(rig).announce)
end)

t.test("Dump State mostra la voce corrente", function()
	local rig = started()
	t.contains(rig.device:describe(), "effect=Rotor gallery=6")
end)

t.test("selezione di un movie: POST movies/current poi led/mode; voce corrente e notifica con evento", function()
	local rig = started()
	rig.device.effects:select_label("snow")
	rig.env.advance(0)
	t.same(posts(rig), { "movies/current", "led/mode" })
	t.eq(rig.stub.posts[1].body.id, 1)
	t.eq(rig.stub.posts[2].body.mode, "movie")
	t.eq(rig.stub.movie.name, "Snow")
	t.eq(last_effect(rig).entry.label, "Snow")
	t.truthy(last_effect(rig).announce)
end)

t.test("selezione di un movie: ripiego sul percorso di xled-docs (led/movies/current)", function()
	local rig = started({ stub = { movie_post_path = "led/movies/current" } })
	rig.device.effects:select_label("Peachy")
	rig.env.advance(0)
	t.same(posts(rig), { "movies/current", "led/movies/current", "led/mode" })
	t.eq(rig.stub.movie.name, "Peachy")
end)

t.test("selezione di un effetto: effect_id, poi il modo (che qui vuole l'effect_id)", function()
	local rig = started()
	rig.device.effects:select_label("Effect 2")
	rig.env.advance(0)
	t.same(posts(rig), { "led/effects/current", "led/mode", "led/mode" })
	t.eq(rig.stub.posts[1].body.effect_id, 1)
	t.same(rig.stub.posts[2].body, { mode = "effect" })
	t.same(rig.stub.posts[3].body, { mode = "effect", effect_id = 1 })
	t.eq(rig.stub.mode, "effect")
	t.eq(rig.stub.effect_preset, 1)
	t.eq(last_effect(rig).entry.label, "Effect 2")
	t.eq(rig.device.persist.get("last_effect_id"), "1")
end)

t.test("selezione di un effetto: se led/mode effect basta da solo, nessuna richiesta in piu'", function()
	local rig = started({ stub = { effect_mode_needs_id = false } })
	rig.device.effects:select_label("Effect 3")
	rig.env.advance(0)
	t.same(posts(rig), { "led/effects/current", "led/mode" })
end)

t.test("selezione di un effetto: chiave preset_id quando effect_id non e' valida (code 1105)", function()
	local rig = started({ stub = { effect_key = "preset_id", effect_mode_needs_id = false } })
	rig.device.effects:select_label("Effect 2")
	rig.env.advance(0)
	t.same(posts(rig), { "led/effects/current", "led/effects/current", "led/mode" })
	t.eq(rig.stub.posts[2].body.preset_id, 1)
	t.eq(rig.stub.effect_preset, 1)
	t.eq(last_effect(rig).entry.label, "Effect 2")
end)

t.test("selezione di un effetto: ultima risorsa, led/mode effect con effect_id", function()
	local rig = started({ stub = { effect_key = "boh" } })
	rig.device.effects:select_label("Effect 3")
	rig.env.advance(0)
	t.same(posts(rig), { "led/effects/current", "led/effects/current", "led/mode" })
	t.same(rig.stub.posts[3].body, { mode = "effect", effect_id = 2 })
	t.eq(rig.stub.mode, "effect")
	t.eq(last_effect(rig).entry.label, "Effect 3")
end)

t.test("selezione che fallisce: nessuna voce corrente nuova e il proxy si riallinea", function()
	local rig = started({ stub = { effect_key = "boh", rejects = { effect = true } } })
	rig.device.effects:select_label("Effect 1")
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Rotor")
	t.eq(rig.stub.mode, "movie")
end)

t.test("selezione a luce spenta: accende e riparte dal livello ricordato", function()
	local rig = started()
	rig.stub.mode = "off"
	rig.env.advance(10000)   -- il polling vede lo spento
	rig.device.resume_brightness = 40
	rig.stub.posts = {}
	rig.device.effects:select_label("Snow")
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.brightness, 40)
	t.eq(rig.reported_level(), 40)
	t.falsy(rig.device.resume_brightness)
end)

t.test("Next / Previous Effect: circolari, a partire dalla voce corrente", function()
	local rig = started()
	rig.device.effects:step(-1)           -- prima di Rotor: l'ultimo
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Effect 3")
	rig.device.effects:step(1)            -- dopo l'ultimo: il primo
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Rotor")
	rig.device.effects:step(1)
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Snow")
end)

t.test("cambio fatto fuori (app Twinkly): il polling lo vede e genera l'evento", function()
	local rig = started()
	rig.stub.movie = rig.stub.movies[2]
	rig.env.advance(10000)
	t.eq(last_effect(rig).entry.label, "Snow")
	t.truthy(last_effect(rig).announce)
	rig.stub.mode, rig.stub.effect_preset = "effect", 2
	rig.env.advance(10000)
	t.eq(last_effect(rig).entry.label, "Effect 3")
	rig.stub.mode, rig.stub.color = "color", { red = 1, green = 2, blue = 3 }
	rig.env.advance(10000)
	t.falsy(last_effect(rig).entry)       -- in modo colore non c'e' una voce corrente
end)

t.test("movie aggiunto con l'app: la galleria si rilegge dopo qualche ciclo", function()
	local rig = started()
	rig.stub.movies[#rig.stub.movies + 1] = { id = 3, unique_id = "00000000-0000-0000-0000-000000000009", name = "Aurora" }
	rig.env.advance(10000 * 6 + 500)
	t.eq(labels(rig)[4], "Aurora")
	t.eq(#rig.events.gallery, 2)
end)

t.test("Show Built-in Effects = No: solo i movies", function()
	local rig = started()
	rig.device.effects:set_show_builtin(false)
	t.same(labels(rig), { "Rotor", "Snow", "Peachy" })
	rig.device.effects:set_show_builtin(true)
	t.eq(#labels(rig), 6)
end)

t.test("firmware senza movies (404): solo effetti, e non si richiede piu' a ogni ciclo", function()
	local rig = Rig.new({ stub = { disabled = { movies = true } } })
	t.truthy(rig.online())
	t.same(labels(rig), { "Effect 1", "Effect 2", "Effect 3" })
	local before = #rig.env.calls("GET", "movies")
	rig.env.advance(10000 * 12 + 500)
	t.eq(#rig.env.calls("GET", "movies"), before)
end)

t.test("Set Mode: Color, Effect (con ripiego sull'effect_id), Off", function()
	local rig = started()
	rig.device.effects:set_mode("Color")
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	rig.device.effects:set_mode("Effect")
	rig.env.advance(0)
	t.eq(rig.stub.mode, "effect")
	rig.device.effects:set_mode("Off")
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.falsy(rig.device.effects:set_mode("Boh"))
end)

t.test("offline: nessuna scrittura e nessun crash", function()
	local rig = Rig.new()
	t.falsy(rig.device.effects:select_label("Snow"))
	t.falsy(rig.device.effects:set_mode("Color"))
	t.eq(#rig.stub.posts, 0)
end)

t.test("etichetta sconosciuta e galleria vuota: avviso, nessuna scrittura", function()
	local rig = started()
	t.falsy(rig.device.effects:select_label("Non esiste"))
	t.falsy(rig.device.effects:select_id("movie:99"))
	t.eq(#rig.stub.posts, 0)
end)

-- ---------------- comandi di programmazione ----------------
t.test("comandi: Select Effect, Select Effect By ID, Next/Previous, Set Mode, Refresh Effects (nomi con spazi)", function()
	local rig = started()
	local Commands = require "twinkly.commands"
	local cmd = Commands.new({ device = rig.device })
	t.truthy(cmd.execute("Select Effect", { Effect = "Snow" }))
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Snow")
	t.truthy(cmd.execute("Select Effect By ID", { ID = "effect:2" }))
	rig.env.advance(0)
	t.eq(rig.stub.effect_preset, 2)
	t.truthy(cmd.execute("Next Effect", {}))
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Rotor")
	t.truthy(cmd.execute("Previous Effect", {}))
	rig.env.advance(0)
	t.eq(last_effect(rig).entry.label, "Effect 3")
	t.truthy(cmd.execute("Set Mode", { Mode = "Color" }))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	local n = #rig.env.calls("GET", "movies")
	t.truthy(cmd.execute("Refresh Effects", {}))
	rig.env.advance(0)
	t.eq(#rig.env.calls("GET", "movies"), n + 1)
	-- anche come azione (LUA_ACTION) e con il nome interno
	t.truthy(cmd.execute("LUA_ACTION", { ACTION = "NEXT_EFFECT" }))
	t.falsy(cmd.execute("Comando che non esiste", {}))
end)

t.test("Disable Device Timer: legge l'ora dal dispositivo e scrive time_on/off = -1", function()
	local rig = started()
	rig.stub.timer = { time_on = 64800, time_off = 84600, time_now = 43210, tz = "CET" }
	rig.env.advance(10000)
	t.eq(rig.events.info.timer_text, "18:00 -> 23:30")
	rig.stub.posts = {}
	local Commands = require "twinkly.commands"
	Commands.new({ device = rig.device }).execute("Disable Device Timer", {})
	rig.env.advance(0)
	t.same(posts(rig), { "timer" })
	t.same(rig.stub.posts[1].body, { time_on = -1, time_off = -1, time_now = 43210 })
	t.eq(rig.events.info.timer_text, "Disabled")
end)

t.test("Disable Device Timer: se e' gia' disattivo non scrive niente", function()
	local rig = started()
	Rig = Rig
	require("twinkly.commands").new({ device = rig.device }).execute("Disable Device Timer", {})
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

-- ---------------- solo i movies salvati ----------------
t.test("Next/Previous Movie: solo i movies, circolari, saltando gli effetti di fabbrica", function()
	local rig = started()
	rig.device.effects:step_movie(1)
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Snow")
	rig.device.effects:step_movie(1)
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Peachy")
	rig.device.effects:step_movie(1)          -- dopo l'ultimo movie: il primo, non Effect 1
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Rotor")
	rig.device.effects:step_movie(-1)         -- prima del primo: l'ultimo movie, non Effect 3
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Peachy")
	t.eq(rig.stub.mode, "movie")
end)

t.test("Next Movie quando suona un effetto di fabbrica: riparte dal primo movie", function()
	local rig = started()
	rig.device.effects:select_label("Effect 2")
	rig.env.advance(0)
	t.eq(rig.stub.mode, "effect")
	rig.device.effects:step_movie(1)
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Rotor")
end)

t.test("Random Movie: un movie salvato diverso dal corrente, mai un effetto", function()
	local rig = started()                      -- rand = 0.5: fra Snow e Peachy sceglie il secondo
	rig.device.effects:random_movie()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Peachy")
end)

t.test("senza movies salvati: i comandi Movie avvisano e non scrivono", function()
	local rig = Rig.new({ stub = { movies = {} } })
	t.truthy(rig.online())
	rig.stub.posts = {}
	t.falsy(rig.device.effects:step_movie(1))
	t.falsy(rig.device.effects:random_movie())
	t.eq(#rig.stub.posts, 0)
end)

t.test("comandi di programmazione Next Movie / Previous Movie / Random Movie", function()
	local rig = started()
	local cmd = require("twinkly.commands").new({ device = rig.device })
	t.truthy(cmd.execute("Next Movie", {}))
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Snow")
	t.truthy(cmd.execute("Previous Movie", {}))
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Rotor")
	t.truthy(cmd.execute("Random Movie", {}))
	rig.env.advance(0)
	t.eq(rig.stub.movie.name, "Peachy")
end)

-- ---------------- un movie diverso a ogni accensione ----------------
local function off_then_on(rig)
	rig.device:turn_off()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	rig.stub.posts = {}
	rig.device:turn_on()
	rig.env.advance(0)
end

t.test("Movie On Turn On = Next Saved Movie: ogni accensione suona il movie successivo", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	off_then_on(rig)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Snow")
	t.same(posts(rig), { "movies/current", "led/mode" })      -- nessun lampo dell'ultimo movie: un solo modo scritto
	t.eq(rig.device.effects.current.label, "Snow")
	off_then_on(rig)
	t.eq(rig.stub.movie.name, "Peachy")
	off_then_on(rig)
	t.eq(rig.stub.movie.name, "Rotor")                          -- giro completo, senza effetti di fabbrica
end)

t.test("Movie On Turn On = Random Saved Movie", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Random Saved Movie")
	off_then_on(rig)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Peachy")
end)

t.test("Movie On Turn On = Keep Current (default): riprende l'ultimo modo, nessuna selezione", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Keep Current")
	off_then_on(rig)
	t.eq(rig.stub.movie.name, "Rotor")
	for _, p in ipairs(posts(rig)) do t.falsy(p == "movies/current") end
end)

t.test("rotazione all'accensione: se la scrittura fallisce si riprende l'ultimo modo (la luce si accende comunque)", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	rig.stub.disabled["movies/current"] = true
	rig.stub.disabled["led/movies/current"] = true
	off_then_on(rig)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Rotor")
end)

t.test("un colore scelto a luce spenta ha la precedenza sulla rotazione", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	rig.device:turn_off()
	rig.env.advance(3000)      -- passata la finestra di spegnimento (un colore subito dopo fa parte dello spegnimento)
	rig.device:set_color(0, 255, 0)
	rig.env.advance(0)
	rig.device:turn_on()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
end)

-- ---------------- On a luce gia' accesa (issue #2) ----------------
-- "Accendi tutte le luci" manda On anche a una luce accesa: non deve cambiare nulla.
local function on_while_on(rig, command)
	rig.stub.posts = {}
	rig.light:handle(command or "ON", {})
	rig.env.advance(5000)
end

t.test("On a luce gia' accesa: nessuna scrittura, qualunque sia Movie On Turn On", function()
	for _, setting in ipairs({ "Next Saved Movie", "Random Saved Movie", "Keep Current" }) do
		for _, command in ipairs({ "ON", "DYNAMIC_ON" }) do
			local rig = started()
			rig.device.effects:set_turn_on_movie(setting)
			on_while_on(rig, command)
			t.same(posts(rig), {})
			t.eq(rig.stub.movie.name, "Rotor")
			t.eq(rig.stub.mode, "movie")
		end
	end
end)

t.test("On a luce gia' accesa: playlist, effetto e colore restano quelli in corso", function()
	for _, mode in ipairs({ "playlist", "effect", "color" }) do
		local rig = started()
		rig.device.effects:set_turn_on_movie("Next Saved Movie")
		rig.stub.mode = mode           -- cambiato dall'app Twinkly, il driver non lo ha ancora letto
		on_while_on(rig)
		t.same(posts(rig), {})
		t.eq(rig.stub.mode, mode)
	end
end)

t.test("On con la luce spenta dall'app dopo l'ultima lettura: si accende davvero", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	rig.stub.mode = "off"
	t.truthy(rig.device.state.on)      -- per il driver e' ancora accesa
	on_while_on(rig)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Snow")
end)

t.test("On con la luce accesa ma a luminosita' 0: torna visibile senza cambiare movie", function()
	local rig = started()
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	rig.stub.brightness = 0
	on_while_on(rig)
	t.same(posts(rig), { "led/out/brightness" })
	t.truthy(rig.stub.brightness > 0)
	t.eq(rig.stub.movie.name, "Rotor")
end)

t.test("On a luce accesa: il livello scelto dall'app non torna a quello ricordato da una rampa", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "2000" })
	rig.env.advance(10000)
	t.eq(rig.stub.mode, "off")
	t.truthy(rig.device.resume_brightness)
	rig.stub.mode = "movie"            -- riaccesa dall'app, al 30 %
	rig.stub.brightness = 30
	rig.env.advance(15000)             -- il polling se ne accorge
	t.truthy(rig.device.state.on)
	on_while_on(rig)
	t.same(posts(rig), {})
	t.eq(rig.stub.brightness, 30)
end)

t.test("Off e On ravvicinati: vince l'ultimo comando", function()
	local rig = started()
	rig.light:handle("OFF", {})
	rig.light:handle("ON", {})
	rig.env.advance(5000)
	t.eq(rig.stub.mode, "movie")
	rig.light:handle("ON", {})
	rig.light:handle("OFF", {})
	rig.env.advance(5000)
	t.eq(rig.stub.mode, "off")
	-- spenta dall'app: la lettura dell'On trova "off", ma nel frattempo e' arrivato un Off
	rig = started()
	rig.stub.mode = "off"
	rig.light:handle("ON", {})
	rig.light:handle("OFF", {})
	rig.env.advance(5000)
	t.eq(rig.stub.mode, "off")
end)

t.test("On a luce accesa su firmware senza summary: stesso comportamento", function()
	local rig = started()
	rig.device.caps.summary = false
	rig.device.effects:set_turn_on_movie("Next Saved Movie")
	on_while_on(rig)
	t.same(posts(rig), {})
	rig.stub.mode = "off"
	on_while_on(rig)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.movie.name, "Snow")
end)

t.finish()
