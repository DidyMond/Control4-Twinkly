-- Discovery UDP, scansione della /24, identita' e riparazione dell'IP
local t = require "tests.support.harness"
local fake = require "tests.support.fake_c4"
local json = require "lib.json"
local discovery = require "twinkly.discovery"

-- ---------------- parti pure ----------------
t.test("parse_reply: IP in ordine inverso, OK e nome", function()
	local data = string.char(135, 1, 168, 192) .. "OK" .. "Twinkly_ABC123" .. "\0"
	t.same(discovery.parse_reply(data), { ip = "192.168.1.135", name = "Twinkly_ABC123" })
	-- senza lo zero finale e con byte in piu'
	t.eq(discovery.parse_reply(string.char(50, 1, 168, 192) .. "OKX").ip, "192.168.1.50")
end)

t.test("parse_reply: scarta tutto cio' che non e' una risposta", function()
	t.eq(discovery.parse_reply(nil), nil)
	t.eq(discovery.parse_reply("short"), nil)
	t.eq(discovery.parse_reply(string.char(1, 2, 3, 4) .. "NOxxxx"), nil)
	t.eq(discovery.parse_reply(string.char(0, 0, 0, 0) .. "OKxxxx"), nil)
end)

t.test("prefisso e host della /24; IP non validi", function()
	t.eq(discovery.prefix_of("192.168.1.50"), "192.168.1")
	t.eq(discovery.prefix_of(" 10.0.7.9 "), "10.0.7")
	t.eq(discovery.prefix_of("300.1.1.1"), nil)
	t.eq(discovery.prefix_of("mia-lampada.local"), nil)
	t.eq(discovery.prefix_of(nil), nil)
	local hosts = discovery.hosts("192.168.1")
	t.eq(#hosts, 254)
	t.eq(hosts[1], "192.168.1.1")
	t.eq(hosts[254], "192.168.1.254")
	t.eq(#discovery.hosts(nil), 0)
end)

t.test("identita': MAC senza separatori e minuscolo, altrimenti hw_id", function()
	t.eq(discovery.identity({ mac = "AA:BB:CC:00:11:22", hw_id = "x" }), "aabbcc001122")
	t.eq(discovery.identity({ hw_id = "00ABCD" }), "00abcd")
	t.eq(discovery.identity({}), nil)
	t.eq(discovery.identity(nil), nil)
	t.truthy(discovery.matches({ mac = "aa-bb-cc-00-11-22" }, "aabbcc001122"))
	t.falsy(discovery.matches({ mac = "aa-bb-cc-00-11-23" }, "aabbcc001122"))
	t.falsy(discovery.matches({ mac = "aa" }, nil))
end)

-- ---------------- ambiente con piu' host ----------------
-- Una piccola LAN: ogni indirizzo risponde (o no) a gestalt. hosts[ip] = gestalt (tabella) | "other" (un server HTTP
-- qualunque) ; gli indirizzi assenti non rispondono (errore di connessione)
local function lan(hosts)
	local env = fake.install()
	local stats = { probes = {}, active = 0, max_active = 0 }
	env.responder = function(req)
		local ip = req.url:match("^http://([^:/]+)")
		stats.probes[#stats.probes + 1] = ip
		local h = hosts[ip]
		if h == nil then return nil, 7, "Couldn't connect to server" end
		if h == "other" then return 404, "not here" end
		if req.path == "gestalt" then return 200, json.encode(h) end
		return 200, json.encode({ code = 1000 })
	end
	return env, stats
end

local function gest(name, mac)
	return { device_name = name, mac = mac, number_of_led = 100, product_code = "TW", code = 1000 }
end

local function probe_factory()
	local Http = require "twinkly.http"
	local protocol = require "twinkly.protocol"
	return function(ip, cb)
		local h = Http.new({ base = function() return "http://" .. ip .. ":80/xled/v1/" end, timeout = 3, connect_timeout = 1 })
		h:send({ method = "GET", path = "gestalt" }, function(res)
			if res.kind == "ok" and type(res.data) == "table" then
				local info = protocol.parse_gestalt(res.data)
				if discovery.identity(info) then return cb(info) end
			end
			cb(nil)
		end)
	end
end

local function new_finder(udp)
	local Finder = require "twinkly.finder"
	return Finder.new({ probe = probe_factory(), udp = udp })
end

t.test("scansione: trova il Twinkly con il MAC giusto e si ferma", function()
	local env, stats = lan({
		["192.168.1.20"] = "other",
		["192.168.1.31"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa"),
		["192.168.1.77"] = gest("Twinkly_BBBBBB", "bb:bb:bb:bb:bb:bb"),
	})
	local finder = new_finder()
	local got
	t.truthy(finder:search({ prefix = "192.168.1", want = "bbbbbbbbbbbb" }, function(results, matched)
		got = { results = results, matched = matched }
	end))
	env.advance(0)
	t.truthy(got)
	t.eq(got.matched.ip, "192.168.1.77")
	t.falsy(finder:is_busy())
	-- si e' fermato prima di sondare tutto (con 8 richieste in parallelo qualcuna oltre .77 e' gia' partita)
	t.truthy(#stats.probes < 120)
end)

t.test("scansione: nessuna corrispondenza = elenco di quelli visti e nessun matched", function()
	local env = lan({ ["192.168.1.31"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local finder = new_finder()
	local got
	finder:search({ prefix = "192.168.1", want = "cccccccccccc" }, function(results, matched) got = { results, matched } end)
	env.advance(0)
	t.eq(#got[1], 1)
	t.eq(got[2], nil)
end)

t.test("scansione: al massimo 8 richieste insieme e una ricerca alla volta", function()
	local env = fake.install()
	local inflight, peak = 0, 0
	env.responder = function(req) return "hang" end
	local finder = new_finder()
	finder:search({ prefix = "10.0.0" }, function() end)
	t.eq(#env.requests, 8)
	t.falsy(finder:search({ prefix = "10.0.0" }, function() end))   -- gia' in corso
	finder:cancel()
	t.falsy(finder:is_busy())
end)

t.test("senza sottorete e senza UDP: nessuna ricerca possibile", function()
	local env = lan({})
	local finder = new_finder()
	local got
	finder:search({ prefix = nil, want = "x" }, function(results, matched) got = { results, matched } end)
	env.advance(0)
	t.eq(#got[1], 0)
	t.eq(got[2], nil)
end)

t.test("UDP: un candidato che risponde e ha l'identita' giusta evita la scansione", function()
	local env, stats = lan({ ["192.168.1.99"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local finder = new_finder(function(cb) cb({ { ip = "192.168.1.99", name = "Twinkly_AAAAAA" } }) end)
	local got
	finder:search({ prefix = "192.168.1", want = "aaaaaaaaaaaa" }, function(results, matched) got = matched end)
	env.advance(0)
	t.eq(got.ip, "192.168.1.99")
	t.eq(#stats.probes, 1)
end)

t.test("UDP senza risposte o con l'identita' sbagliata: si passa alla scansione", function()
	local env, stats = lan({ ["192.168.1.40"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local finder = new_finder(function(cb) cb({}) end)
	local got
	finder:search({ prefix = "192.168.1", want = "aaaaaaaaaaaa" }, function(results, matched) got = matched end)
	env.advance(0)
	t.eq(got.ip, "192.168.1.40")

	-- UDP risponde con un altro Twinkly: lo si verifica, non basta, e si scansiona (lo stesso IP non si ripete)
	local env2, stats2 = lan({
		["192.168.1.5"] = gest("Twinkly_BBBBBB", "bb:bb:bb:bb:bb:bb"),
		["192.168.1.40"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa"),
	})
	local finder2 = new_finder(function(cb) cb({ { ip = "192.168.1.5", name = "Twinkly_BBBBBB" } }) end)
	local got2
	finder2:search({ prefix = "192.168.1", want = "aaaaaaaaaaaa" }, function(results, matched) got2 = { results, matched } end)
	env2.advance(0)
	t.eq(got2[2].ip, "192.168.1.40")
	local n5 = 0
	for _, ip in ipairs(stats2.probes) do if ip == "192.168.1.5" then n5 = n5 + 1 end end
	t.eq(n5, 1)
end)

t.test("elenco senza identita' cercata: bastano le risposte UDP", function()
	local env, stats = lan({ ["192.168.1.99"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local finder = new_finder(function(cb) cb({ { ip = "192.168.1.99", name = "x" } }) end)
	local got
	finder:search({ prefix = "192.168.1" }, function(results) got = results end)
	env.advance(0)
	t.eq(#got, 1)
	t.eq(#stats.probes, 1)
end)

-- ---------------- politica di riparazione ----------------
local function new_healing(opts)
	local Healing = require "twinkly.healing"
	local state = { ip = opts.ip or "192.168.1.50", set = {}, lists = {}, now = 0, wakes = 0 }
	local device = { identity = function() return opts.id end, wake = function() state.wakes = state.wakes + 1 end }
	local finder = new_finder(opts.udp)
	local h = Healing.new({
		device = device, finder = finder,
		enabled = function() return opts.enabled ~= false end,
		current_ip = function() return state.ip end,
		fallback_ips = function() return opts.fallback or {} end,
		set_ip = function(ip) state.set[#state.set + 1] = ip state.ip = ip end,
		on_found_list = function(r) state.lists[#state.lists + 1] = r end,
		now = function() return state.now end,
	})
	return h, state
end

t.test("on_lost: cerca il Twinkly con la stessa identita' e aggiorna l'IP", function()
	local env = lan({ ["192.168.1.88"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h, state = new_healing({ id = "aaaaaaaaaaaa" })
	h:on_lost(3)
	env.advance(0)
	t.same(state.set, { "192.168.1.88" })
end)

t.test("on_lost: non cerca se disabilitato o se l'identita' non e' nota", function()
	local env, stats = lan({ ["192.168.1.88"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h = new_healing({ id = "aaaaaaaaaaaa", enabled = false })
	h:on_lost(3)
	local h2 = new_healing({ id = nil })
	h2:on_lost(3)
	env.advance(0)
	t.eq(#stats.probes, 0)
end)

t.test("non trovato: cadenza crescente 5, 15, 30, 60 minuti", function()
	local env, stats = lan({})
	local h, state = new_healing({ id = "aaaaaaaaaaaa" })
	h:on_lost(3)
	env.advance(0)
	local n1 = #stats.probes
	t.eq(n1, 254)
	h:on_lost(4)                     -- subito dopo: in pausa
	env.advance(0)
	t.eq(#stats.probes, n1)
	state.now = 5 * 60000 + 1
	h:on_lost(5)
	env.advance(0)
	t.eq(#stats.probes, n1 * 2)
	state.now = state.now + 10 * 60000   -- solo 10 min dopo la seconda: la pausa e' di 15
	h:on_lost(6)
	env.advance(0)
	t.eq(#stats.probes, n1 * 2)
	state.now = state.now + 6 * 60000
	h:on_lost(7)
	env.advance(0)
	t.eq(#stats.probes, n1 * 3)
	-- trovato: si riparte da zero
	h:reset_cooldown()
	t.eq(h.next_at, 0)
end)

t.test("albero tolto per mesi: dopo 5 ricerche a vuoto la ricerca automatica si ferma", function()
	local env, stats = lan({})
	local h, state = new_healing({ id = "aaaaaaaaaaaa" })
	local waits = { 0, 5, 15, 30, 60 }          -- minuti di attesa prima di ciascuna delle 5 ricerche
	for i, w in ipairs(waits) do
		state.now = state.now + w * 60000 + 1
		h:on_lost(3)
		env.advance(0)
		t.eq(#stats.probes, 254 * i)
	end
	-- da qui in poi, per mesi: nessuna ricerca
	for _ = 1, 10 do
		state.now = state.now + 24 * 3600000
		h:on_lost(50)
		env.advance(0)
	end
	t.eq(#stats.probes, 254 * 5)
	t.truthy(h.paused)
	-- l'azione Find Twinkly funziona comunque, e un fallimento manuale non cambia la sospensione
	t.truthy(h:find_now())
	env.advance(0)
	t.eq(#stats.probes, 254 * 6)
	t.truthy(h.paused)
	-- il Twinkly torna online: si ricomincia da capo
	h:on_online()
	t.falsy(h.paused)
	h:on_lost(3)
	env.advance(0)
	t.eq(#stats.probes, 254 * 7)
end)

t.test("la sospensione finisce anche se l'utente cambia l'IP; se la ricerca riesce si riparte da capo", function()
	local env = lan({ ["192.168.1.88"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h, state = new_healing({ id = "aaaaaaaaaaaa" })
	h.paused = true
	h.failures = 5
	h:on_lost(3)
	env.advance(0)
	t.eq(#state.set, 0)                 -- sospesa: non cerca
	h:reset_cooldown()                  -- IP Address cambiato dall'utente
	h:on_lost(3)
	env.advance(0)
	t.same(state.set, { "192.168.1.88" })
	t.eq(h.failures, 0)
	t.falsy(h.paused)
end)

t.test("sottorete: dall'IP configurato, altrimenti dai fallback", function()
	local h = new_healing({ id = "x", ip = "10.1.2.3" })
	t.eq(h:prefix(), "10.1.2")
	local h2, st2 = new_healing({ id = "x", fallback = { "nonsense", "172.16.4.9" } })
	st2.ip = ""
	t.eq(h2:prefix(), "172.16.4")
	st2.ip = nil
	t.eq(h2:prefix(), "172.16.4")
	local h3, st3 = new_healing({ id = "x" })
	st3.ip = nil
	t.eq(h3:prefix(), nil)
end)

t.test("find_now senza identita': elenca e, con IP vuoto e uno solo trovato, lo adotta", function()
	local env = lan({ ["192.168.1.9"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h, state = new_healing({ id = nil, fallback = { "192.168.1.1" } })
	state.ip = ""
	t.truthy(h:find_now())
	env.advance(0)
	t.eq(#state.lists, 1)
	t.eq(#state.lists[1], 1)
	t.same(state.set, { "192.168.1.9" })
end)

t.test("find_now senza identita': due Twinkly = solo elenco, nessun IP scritto", function()
	local env = lan({
		["192.168.1.9"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa"),
		["192.168.1.10"] = gest("Twinkly_BBBBBB", "bb:bb:bb:bb:bb:bb"),
	})
	local h, state = new_healing({ id = nil, fallback = { "192.168.1.1" } })
	state.ip = ""
	h:find_now()
	env.advance(0)
	t.eq(#state.lists[1], 2)
	t.eq(#state.set, 0)
end)

t.test("find_now con IP gia' impostato e nessuna identita': non cambia l'IP", function()
	local env = lan({ ["192.168.1.9"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h, state = new_healing({ id = nil, ip = "192.168.1.50" })
	h:find_now()
	env.advance(0)
	t.eq(#state.set, 0)
	t.eq(#state.lists[1], 1)
end)

t.test("trovato allo stesso indirizzo: nessun aggiornamento", function()
	local env = lan({ ["192.168.1.50"] = gest("Twinkly_AAAAAA", "aa:aa:aa:aa:aa:aa") })
	local h, state = new_healing({ id = "aaaaaaaaaaaa" })
	h:on_lost(3)
	env.advance(0)
	t.eq(#state.set, 0)
	t.eq(state.wakes, 1)             -- risponde: se era sospeso, il device riparte
end)

t.finish()
