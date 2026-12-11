-- Test di lib/util, lib/json, lib/queue, lib/log, lib/timer
local t = require "tests.support.harness"
local fake = require "tests.support.fake_c4"

local env = fake.install()
local util = require "lib.util"
local json = require "lib.json"
local Queue = require "lib.queue"
local log = require "lib.log"
local timer = require "lib.timer"

-- ---------------- util ----------------
t.test("util.redact oscura token, challenge e challenge-response", function()
	local s = util.redact('{"authentication_token":"abc123=","challenge-response":"deadbeef","challenge":"QUJD"}')
	t.falsy(s:find("abc123", 1, true))
	t.falsy(s:find("deadbeef", 1, true))
	t.falsy(s:find("QUJD", 1, true))
	t.contains(s, '"authentication_token":"***"')
	t.falsy(util.redact("X-Auth-Token: SECRET123"):find("SECRET123", 1, true))
end)

t.test("util.base64_encode: vettori noti", function()
	t.eq(util.base64_encode(""), "")
	t.eq(util.base64_encode("f"), "Zg==")
	t.eq(util.base64_encode("fo"), "Zm8=")
	t.eq(util.base64_encode("foo"), "Zm9v")
	t.eq(util.base64_encode("foobar"), "Zm9vYmFy")
end)

t.test("util.random_bytes e challenge da 32 byte -> base64 da 44 caratteri", function()
	local b = util.random_bytes(32)
	t.eq(#b, 32)
	t.eq(#util.base64_encode(b), 44)
	t.eq(util.random_bytes(3, function() return 65 end), "AAA")
end)

t.test("util.semver_cmp", function()
	t.eq(util.semver_cmp("2.11.0", "2.7.1"), 1)
	t.eq(util.semver_cmp("2.7.1", "2.7.1"), 0)
	t.eq(util.semver_cmp("1.99.24", "2.0.0"), -1)
	t.eq(util.semver_cmp("2.7", "2.7.0"), 0)
end)

t.test("util.to_number / to_bool / param / clamp / hhmm / jitter", function()
	t.eq(util.to_number(" 42 "), 42)
	t.eq(util.to_number("x"), nil)
	t.eq(util.to_bool("true"), true)
	t.eq(util.to_bool("0"), false)
	local v, k = util.param({ ["LIGHT BRIGHTNESS TARGET"] = "30" }, { "LIGHT_BRIGHTNESS_TARGET", "LIGHT BRIGHTNESS TARGET" })
	t.eq(v, "30")
	t.eq(k, "LIGHT BRIGHTNESS TARGET")
	t.eq(util.clamp(150, 0, 100), 100)
	t.eq(util.hhmm(18 * 3600), "18:00")
	t.eq(util.hhmm(23 * 3600 + 30 * 60), "23:30")
	t.eq(util.jitter(1000, 0.2, function() return 0 end), 800)
	t.eq(util.jitter(1000, 0.2, function() return 1 end), 1200)
end)

-- ---------------- json ----------------
t.test("json: round trip e ordine delle chiavi", function()
	t.eq(json.encode({ b = 1, a = "x" }), '{"a":"x","b":1}')
	t.eq(json.encode({ 1, 2, 3 }), "[1,2,3]")
	t.eq(json.encode({}), "{}")
	t.eq(json.encode(json.array({})), "[]")
	t.eq(json.encode({ mode = "enabled", type = "A", value = 40 }), '{"mode":"enabled","type":"A","value":40}')
	local v = json.decode('{"code":1000,"list":[1,2,{"k":"v"}],"s":"a\\"b\\n\\u00e8","n":-1.5e2,"t":true,"z":null}')
	t.eq(v.code, 1000)
	t.eq(v.list[3].k, "v")
	t.eq(v.s, 'a"b\n\195\168')
	t.eq(v.n, -150)
	t.eq(v.t, true)
	t.eq(v.z, nil)
end)

t.test("json: errori restituiti, non lanciati", function()
	local v, err = json.decode("{oops")
	t.eq(v, nil)
	t.truthy(err)
	t.eq((json.decode("")), nil)
	t.eq((json.decode('{"a":1} x')), nil)
	t.eq((json.encode(function() end)), nil)
end)

t.test("json: stringhe con caratteri di controllo", function()
	t.eq(json.encode("a\tb\1"), '"a\\tb\\u0001"')
	t.eq(json.decode(json.encode("x\"y\\z")), 'x"y\\z')
end)

-- ---------------- queue ----------------
t.test("queue: un job alla volta, in ordine di priorita'", function()
	local now = 0
	local q = Queue.new({ now = function() return now end })
	local order, pending = {}, {}
	local function job(name, priority, extra)
		local j = { priority = priority, fn = function(done) order[#order + 1] = name pending[name] = done end }
		for k, v in pairs(extra or {}) do j[k] = v end
		q:push(j)
	end
	job("a", 3)           -- parte subito (coda vuota)
	job("poll2", 3)
	job("cmd", 1)
	job("confirm", 2)
	t.same(order, { "a" })
	pending.a()
	t.same(order, { "a", "cmd" })
	pending.cmd()
	pending.confirm()
	pending.poll2()
	t.same(order, { "a", "cmd", "confirm", "poll2" })
end)

t.test("queue: coalescenza per chiave, overflow, scadenza, clear", function()
	local now = 0
	local q = Queue.new({ max = 2, now = function() return now end })
	local dropped = {}
	local function mk(name, prio, key, expires)
		return { priority = prio, key = key, expires = expires, fn = function(done) end,
			on_drop = function(reason) dropped[#dropped + 1] = name .. ":" .. reason end }
	end
	q:push(mk("run", 2))                 -- in esecuzione (mai completato)
	q:push(mk("b1", 1, "brightness"))
	q:push(mk("b2", 1, "brightness"))    -- sostituisce b1
	t.same(dropped, { "b1:superseded" })
	q:push(mk("x", 3))                   -- la coda ha 2 posti: b2 + x
	q:push(mk("y", 3))                   -- overflow: scarta il piu' vecchio a priorita' piu' bassa (x)
	t.eq(dropped[2], "x:overflow")
	t.eq(q:push(mk("z", 3)), true)       -- stessa priorita' del meno importante: prende il posto di y
	q:clear("cleared")
	t.eq(q:length(), 0)
end)

t.test("queue: job scaduto in coda non parte; errore in un job non blocca la coda", function()
	local now = 0
	local errors = {}
	local q = Queue.new({ now = function() return now end, on_error = function(e) errors[#errors + 1] = e end })
	local ran = {}
	local release
	q:push({ fn = function(done) release = done end })
	q:push({ expires = 100, fn = function(done) ran[#ran + 1] = "late" done() end, on_drop = function(r) ran[#ran + 1] = r end })
	q:push({ fn = function(done) error("boom") end })
	q:push({ fn = function(done) ran[#ran + 1] = "after" done() end })
	now = 500
	release()
	t.same(ran, { "expired", "after" })
	t.eq(#errors, 1)
end)

t.test("queue: done() chiamato due volte non fa partire due job", function()
	local q = Queue.new({})
	local started = 0
	local first
	q:push({ fn = function(done) first = done end })
	q:push({ fn = function(done) started = started + 1 end })
	q:push({ fn = function(done) started = started + 1 end })
	first()
	first()
	t.eq(started, 1)
end)

-- ---------------- log ----------------
t.test("log: livello e modo, e redazione del token", function()
	env.printed = {}
	log.set_mode("Print")
	log.set_level("3 - Info")
	log.info("T", "visibile")
	log.debug("T", "nascosto")
	log.info("T", '{"authentication_token":"SEGRETO"}')
	t.eq(#env.printed, 2)
	t.falsy(env.printed[2]:find("SEGRETO", 1, true))
	log.set_mode("Off")
	env.printed = {}
	log.info("T", "muto")
	t.eq(#env.printed, 0)
	log.unhandled("T", "errore")      -- con Off compare lo stesso
	t.eq(#env.printed, 1)
	log.set_mode("Print")
	log.set_level(5)
end)

-- ---------------- timer ----------------
t.test("timer: after, every, cancel, cancel_all", function()
	local hits = 0
	local one = timer.after(100, function() hits = hits + 1 end)
	local rep = timer.every(50, function() hits = hits + 10 end)
	env.advance(120)
	t.eq(hits, 1 + 20)
	rep:cancel()
	env.advance(500)
	t.eq(hits, 21)
	local x = timer.after(10, function() hits = 99 end)
	timer.cancel_all()
	env.advance(100)
	t.eq(hits, 21)
end)

t.finish()
