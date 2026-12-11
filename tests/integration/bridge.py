"""
Bridge Python <-> driver Lua (LuaJIT) per i test d'integrazione.

Il driver vero (src/driver.lua) gira in un processo LuaJIT sopra un C4 finto con tempo
virtuale. Le richieste C4:url() che il driver fa vengono eseguite qui, con HTTP vero,
contro il simulatore (tools/sim/twinkly_sim.py): il driver non sa di non parlare con un
Twinkly vero. Vedi docs/ARCHITECTURE.md.
"""
import http.client
import json
import os
import shutil
import subprocess
import sys
from urllib.parse import urlsplit

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


def find_luajit():
    for name in ("luajit", "lua5.1", "lua51"):
        path = shutil.which(name)
        if path:
            return path
    local = os.path.join(os.environ.get("LOCALAPPDATA", ""), "Programs", "LuaJIT", "bin", "luajit.exe")
    if os.path.exists(local):
        return local
    return None


class Bridge:
    def __init__(self, props):
        lua = find_luajit()
        if not lua:
            raise RuntimeError("LuaJIT non trovato (winget install --id DEVCOM.LuaJIT -e / apt install luajit)")
        self.proc = subprocess.Popen(
            [lua, "tests/integration/run.lua"], cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, encoding="utf-8", bufsize=1)
        self.notifies = []      # tutti i notify al proxy, in ordine
        self.log = []           # righe di log del driver
        self.requests = {}      # richieste ancora in attesa (id -> dict)
        self.props = {}
        self.vars = {}
        self.lists = {}        # elenchi delle proprieta' DYNAMIC_LIST (C4:UpdatePropertyList)
        self.fired = []        # eventi lanciati (C4:FireEvent)
        self.now = 0
        self.http_log = []      # (metodo, percorso) eseguiti
        self.drop_all = False   # simula la rete giu': ogni richiesta fallisce
        self._send({"op": "init", "props": props})

    # ------------------------------------------------------------- basso livello
    def _send(self, msg):
        self.proc.stdin.write(json.dumps(msg) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read()
            raise RuntimeError("il processo Lua e' terminato: " + err)
        reply = json.loads(line)
        if not reply.get("ok"):
            raise RuntimeError("errore dal bridge Lua: %s" % reply.get("error"))
        self.notifies.extend(reply.get("notifies") or [])
        self.log.extend(reply.get("printed") or [])
        reqs = reply.get("requests")
        self.requests = {r["id"]: r for r in reqs} if isinstance(reqs, list) else {}
        self.props = reply.get("props") or {}
        self.vars = reply.get("vars") or {}
        self.lists = reply.get("lists") or {}
        self.fired = reply.get("fired") or []
        self.now = reply.get("now", self.now)
        return reply

    def close(self):
        if getattr(self, "closed", False):
            return
        self.closed = True
        try:
            self.proc.stdin.write(json.dumps({"op": "quit"}) + "\n")
            self.proc.stdin.flush()
        except (OSError, ValueError):
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                pipe.close()
            except (OSError, ValueError):
                pass

    # ------------------------------------------------------------- HTTP verso il simulatore
    def _execute(self, req):
        if self.drop_all:
            self._send({"op": "fail", "id": req["id"], "err": 7, "msg": "Couldn't connect to server"})
            return
        parts = urlsplit(req["url"])
        path = parts.path + (("?" + parts.query) if parts.query else "")
        headers = req.get("headers") or {}
        if not isinstance(headers, dict):
            headers = {}
        body = req.get("body")
        if req.get("body_hex") is not None:
            body = bytes.fromhex(req["body_hex"])
        last_error = None
        # Un timeout sul loopback e' un problema dell'infrastruttura di test (processo appena avviato,
        # antivirus...), non del driver: un solo nuovo tentativo, poi si riporta l'errore.
        for attempt in range(2):
            try:
                conn = http.client.HTTPConnection(parts.hostname, parts.port, timeout=5)
                conn.request(req["method"], path, body=(body if isinstance(body, bytes) else body.encode()) if body else None,
                             headers=headers)
                resp = conn.getresponse()
                raw = resp.read().decode("utf-8", "replace")
                conn.close()
                self.http_log.append((req["method"], req["path"]))
                self._send({"op": "deliver", "id": req["id"], "code": resp.status, "body": raw})
                return
            except TimeoutError as exc:
                last_error = exc
                self.retried_timeouts = getattr(self, "retried_timeouts", 0) + 1
                continue
            except (OSError, http.client.HTTPException) as exc:
                last_error = exc
                break
        self.http_log.append((req["method"], req["path"] + " [transport error]"))
        self._send({"op": "fail", "id": req["id"], "err": 7, "msg": str(last_error)})

    def settle(self):
        """Esegue sul simulatore tutte le richieste in attesa, finche' non ce ne sono piu'."""
        guard = 0
        while self.requests:
            guard += 1
            if guard > 500:
                raise RuntimeError("settle(): troppe richieste, ciclo infinito?")
            req = self.requests[min(self.requests)]
            self._execute(req)

    # ------------------------------------------------------------- operazioni
    def advance(self, ms, step=100):
        """Avanza il tempo virtuale a passi, risolvendo la rete dopo ogni passo."""
        self.settle()
        done = 0
        while done < ms:
            chunk = min(step, ms - done)
            self._send({"op": "advance", "ms": chunk})
            self.settle()
            done += chunk

    def proxy(self, command, params=None):
        self._send({"op": "proxy", "command": command, "params": params or {}})
        self.settle()

    def set_property(self, name, value):
        self._send({"op": "property", "name": name, "value": value})
        self.settle()

    def execute(self, command, params=None):
        self._send({"op": "exec", "command": command, "params": params or {}})
        self.settle()

    def destroy(self):
        self._send({"op": "destroy"})

    # ------------------------------------------------------------- interrogazioni
    def notifies_of(self, command):
        return [n for n in self.notifies if n["command"] == command]

    def last_capability(self, key):
        """Ultimo valore notificato per una capability dinamica (le notify sono parziali: ognuna ha solo le sue chiavi)."""
        for n in reversed(self.notifies_of("DYNAMIC_CAPABILITIES_CHANGED")):
            if key in n["params"]:
                return n["params"][key]
        return None

    def last_level(self):
        found = self.notifies_of("LIGHT_BRIGHTNESS_CHANGED")
        return float(found[-1]["params"]["LIGHT_BRIGHTNESS_CURRENT"]) if found else None

    def last_online(self):
        found = self.notifies_of("ONLINE_CHANGED")
        return found[-1]["params"]["STATE"] == "true" if found else None

    def log_text(self):
        return "\n".join(self.log)
