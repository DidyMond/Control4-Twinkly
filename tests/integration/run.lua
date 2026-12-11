-- ============================================================
-- tests/integration/run.lua - bridge LuaJIT <-> Python per i test d'integrazione
--
-- Fa girare il VERO driver.lua sopra fake_c4. LuaJIT non ha socket: le richieste
-- C4:url() non si eseguono qui, ma si restituiscono a Python (che le esegue sul
-- simulatore con HTTP vero) e la risposta rientra con un comando "deliver".
-- Il tempo e' virtuale: avanza solo con il comando "advance".
--
-- Protocollo: una riga JSON per comando su stdin, UNA riga JSON di risposta su stdout.
--   {"op":"init","props":{"IP Address":"127.0.0.1","Port":"8080"}}
--   {"op":"advance","ms":1000}
--   {"op":"proxy","command":"SET_BRIGHTNESS_TARGET","params":{...}}
--   {"op":"property","name":"Poll Interval","value":"3"}
--   {"op":"exec","command":"LUA_ACTION","params":{"ACTION":"DUMP_STATE"}}
--   {"op":"deliver","id":3,"code":200,"body":"..."}
--   {"op":"fail","id":3,"err":28,"msg":"timeout"}
--   {"op":"quit"}
-- Risposta: {"ok":true,"requests":[...in attesa...],"notifies":[...nuovi...],
--            "props":{...},"vars":{...},"lists":{...},"fired":[...],"printed":[...nuove righe di log...],"now":ms}
-- ============================================================

package.path = "src/?.lua;./?.lua;" .. package.path

local json = require "lib.json"
local fake = require "tests.support.fake_c4"

local env
local notified, printed_seen = 0, 0

local function snapshot(extra)
	local reply = extra or {}
	reply.ok = reply.ok ~= false
	reply.requests = json.array({})
	for _, r in ipairs(env.requests) do
		local entry = {
			id = r.id, method = r.method, url = r.url, path = r.path, headers = r.headers,
			timeout = r.options.timeout,
		}
		-- i corpi binari (filmato del fallback colore) non sono UTF-8: viaggiano in esadecimale
		if r.headers and r.headers["Content-Type"] == "application/octet-stream" and r.body then
			entry.body_hex = (r.body:gsub(".", function(c) return string.format("%02x", c:byte()) end))
		else
			entry.body = r.body
		end
		reply.requests[#reply.requests + 1] = entry
	end
	reply.notifies = json.array({})
	for i = notified + 1, #env.notifies do
		local n = env.notifies[i]
		reply.notifies[#reply.notifies + 1] = { binding = n.binding, command = n.command, params = n.params }
	end
	notified = #env.notifies
	reply.printed = json.array({})
	for i = printed_seen + 1, #env.printed do reply.printed[#reply.printed + 1] = env.printed[i] end
	printed_seen = #env.printed
	reply.props = Properties
	reply.vars = env.variables
	reply.lists = env.lists
	reply.fired = env.fired
	reply.now = env.now
	return reply
end

local function find_request(id)
	for _, r in ipairs(env.requests) do
		if r.id == id then return r end
	end
end

local handlers = {}

function handlers.init(msg)
	env = fake.install()
	env.responder = nil -- niente risposte automatiche: le fornisce Python
	for k, v in pairs(msg.props or {}) do Properties[k] = v end
	for _, name in ipairs({ "OnDriverInit", "OnDriverLateInit", "OnDriverDestroyed", "OnTimerExpired",
		"OnPropertyChanged", "ReceivedFromProxy", "ExecuteCommand" }) do
		_G[name] = nil
	end
	dofile("src/driver.lua")
	OnDriverInit()
	OnDriverLateInit()
	env.advance(0)
	return snapshot()
end

function handlers.advance(msg)
	env.advance(msg.ms or 0)
	return snapshot()
end

function handlers.proxy(msg)
	ReceivedFromProxy(msg.binding or 5001, msg.command, msg.params or {})
	env.advance(0)
	return snapshot()
end

function handlers.property(msg)
	Properties[msg.name] = msg.value
	OnPropertyChanged(msg.name)
	env.advance(0)
	return snapshot()
end

function handlers.exec(msg)
	ExecuteCommand(msg.command, msg.params or {})
	env.advance(0)
	return snapshot()
end

function handlers.deliver(msg)
	local req = find_request(msg.id)
	if not req then return snapshot({ ok = false, error = "no such request " .. tostring(msg.id) }) end
	env.respond(req, msg.code, msg.body)
	return snapshot()
end

function handlers.fail(msg)
	local req = find_request(msg.id)
	if not req then return snapshot({ ok = false, error = "no such request " .. tostring(msg.id) }) end
	env.fail(req, msg.err, msg.msg)
	return snapshot()
end

function handlers.destroy()
	OnDriverDestroyed()
	return snapshot()
end

io.stdout:setvbuf("line")
for line in io.lines() do
	local msg, err = json.decode(line)
	local reply
	if not msg then
		reply = { ok = false, error = "bad JSON: " .. tostring(err) }
	elseif msg.op == "quit" then
		break
	else
		local fn = handlers[msg.op]
		if not fn then
			reply = { ok = false, error = "unknown op " .. tostring(msg.op) }
		else
			local ok, result = pcall(fn, msg)
			reply = ok and result or { ok = false, error = tostring(result) }
		end
	end
	io.stdout:write(json.encode(reply), "\n")
	io.stdout:flush() -- su Windows setvbuf("line") non vale per le pipe: flush esplicito
end
