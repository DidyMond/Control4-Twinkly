#!/usr/bin/env python3
"""
Simulatore di un dispositivo Twinkly (HTTP + discovery UDP). Solo libreria standard.

Serve a due cose:
  * test d'integrazione del driver (tests/integration): il driver Lua vero parla,
    tramite un bridge, con questo server tramite HTTP vero;
  * prova manuale sul controller senza un Twinkly acceso: avvia il simulatore sul PC
    e imposta nel driver IP Address = IP del PC e Port = la porta scelta.

    python tools/sim/twinkly_sim.py --profile ab-2.11.0-rgbw-500 --port 8080 -v
    python tools/sim/twinkly_sim.py --list

Le risposte seguono la documentazione xled e le osservazioni su un dispositivo reale
(fw 2.11.0, famiglia "AB"): vedi docs/ARCHITECTURE.md. I profili piu' vecchi (Gen I,
famiglie D/F/G) sono ricostruiti dalla documentazione e NON verificati su hardware.
Identificativi (MAC, UUID, nomi) sono finti.

Licenza MIT. Il protocollo e' non ufficiale; riferimenti: xled (MIT) e xled-docs.
"""
import argparse
import base64
import hashlib
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = "/xled/v1/"

MOVIE_NAMES = ["Rotor", "Snow", "Peachy", "Christmas Spiri"]


def _uuid(n):
    return "00000000-0000-4000-8000-%012d" % n


# --------------------------------------------------------------------------- profili
# Ogni profilo dichiara cosa il "firmware" supporta: cio' che manca risponde 404.
PROFILES = {
    "ab-2.11.0-rgbw-500": dict(
        label="AB 2.11.0 RGBW 500 LED (dispositivo reale, risposte registrate)",
        fw="2.11.0", fw_family="AB", led_profile="RGBW", leds=500, bytes_per_led=4,
        brightness=True, summary=True, movies=True, color=True, effects=5, notfound="This URI does not exist",
        effects_current_key="preset_id", product="TWS500SPP1"),
    "d-1.99.24": dict(
        label="Gen I, famiglia D 1.99.24: niente luminosita', summary, movies, colore (da documentazione)",
        fw="1.99.24", fw_family=None, led_profile="RGB", leds=105, bytes_per_led=3,
        brightness=False, summary=False, movies=False, color=False, effects=0, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW105S"),
    "d-2.3.8": dict(
        label="Gen I, famiglia D 2.3.8: luminosita', niente summary/movies/colore (da documentazione)",
        fw="2.3.8", fw_family=None, led_profile="RGB", leds=105, bytes_per_led=3,
        brightness=True, summary=False, movies=False, color=False, effects=5, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW105S"),
    "f-2.4.30": dict(
        label="Gen II, famiglia F 2.4.30: luminosita', niente summary/movies/colore (da documentazione)",
        fw="2.4.30", fw_family="F", led_profile="RGB", leds=250, bytes_per_led=3,
        brightness=True, summary=False, movies=False, color=False, effects=5, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW250S"),
    "f-2.5.6": dict(
        label="Gen II, famiglia F 2.5.6: summary e movies, niente colore (da documentazione)",
        fw="2.5.6", fw_family="F", led_profile="RGB", leds=250, bytes_per_led=3,
        brightness=True, summary=True, movies=True, color=False, effects=15, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW250S"),
    "f-2.7.1": dict(
        label="Gen II, famiglia F 2.7.1: colore (da documentazione)",
        fw="2.7.1", fw_family="F", led_profile="RGB", leds=250, bytes_per_led=3,
        brightness=True, summary=True, movies=True, color=True, effects=15, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW250S"),
    "g-2.7.1-rgbw": dict(
        label="Gen II RGBW, famiglia G 2.7.1 (da documentazione)",
        fw="2.7.1", fw_family="G", led_profile="RGBW", leds=250, bytes_per_led=4,
        brightness=True, summary=True, movies=True, color=True, effects=15, notfound="Resource not found.",
        effects_current_key="effect_id", product="TW250SPP"),
}


class TwinklyState:
    """Stato e logica di un dispositivo. Thread-safe (un lock per richiesta)."""

    def __init__(self, profile="ab-2.11.0-rgbw-500", verbose=False):
        if profile not in PROFILES:
            raise KeyError("profilo sconosciuto: %s (vedi --list)" % profile)
        self.p = PROFILES[profile]
        self.profile = profile
        self.verbose = verbose
        self.lock = threading.Lock()

        self.mode = "movie" if self.p["movies"] else ("effect" if self.p["effects"] else "color")
        self.brightness = 60
        self.brightness_mode = "enabled"
        self.color = {"red": 255, "green": 255, "blue": 255, "white": 0}
        self.movie_id = 0
        self.effect = 1 if self.p["effects"] else 0
        self.timer = {"time_on": -1, "time_off": -1, "time_now": 3600, "tz": "CET-1CEST,M3.5.0,M10.5.0/3"}
        self.movies = [{"id": i, "unique_id": _uuid(100 + i), "name": n, "descriptor_type": "rgb_raw",
                        "leds_per_frame": self.p["leds"], "frames_number": 40, "fps": 25.0}
                       for i, n in enumerate(MOVIE_NAMES)] if self.p["movies"] else []

        self.legacy_movie = None    # ultimo corpo di POST led/movie/full (fallback colore fw < 2.7.1)
        self.legacy_config = None
        self.token = None
        self.token_expires = 0.0
        self.logins = 0
        self.token_counter = 0
        self.requests = []          # (metodo, percorso) di tutte le richieste ricevute

        # fault injection (modificabili dai test)
        self.delay_s = 0.0
        self.deny_next = 0          # prossime N richieste autenticate: 401
        self.drop_next = 0          # prossime N richieste: connessione chiusa senza risposta
        self.verify_underscore_only = False

    # -- utilita' dei test -------------------------------------------------
    def app_login(self):
        """Come se l'app Twinkly facesse login: il token del chiamante non vale piu'."""
        with self.lock:
            self._new_token()

    def expire_token(self):
        with self.lock:
            self.token = None

    def _new_token(self):
        self.token_counter += 1
        raw = hashlib.sha1(("%d-%f" % (self.token_counter, time.time())).encode()).digest()[:8]
        self.token = base64.b64encode(raw).decode()
        self.token_expires = time.monotonic() + 14400
        return self.token

    # -- risposte ------------------------------------------------------------
    @staticmethod
    def _ok(data=None):
        d = dict(data or {})
        d["code"] = 1000
        return 200, json.dumps(d, separators=(",", ":"))

    @staticmethod
    def _err(code):
        return 200, json.dumps({"code": code}, separators=(",", ":"))

    def _gestalt(self):
        g = {"product_name": "Twinkly", "product_version": "1", "hardware_version": "100", "flash_size": 16,
             "led_type": 6, "led_version": "1", "product_code": self.p["product"],
             "device_name": "Twinkly_SIM001", "uptime": "123456", "rssi": -50, "hw_id": "0000abcd",
             "mac": "00:00:00:00:00:01", "uuid": _uuid(1), "max_supported_led": self.p["leds"],
             "base_leds_number": self.p["leds"], "number_of_led": self.p["leds"],
             "led_profile": self.p["led_profile"], "frame_rate": 25.0, "movie_capacity": 2029,
             "copyright": "LEDWORKS 2024", "code": 1000}
        if self.p["fw_family"]:
            g["fw_family"] = self.p["fw_family"]
        if self.p["movies"]:
            g["max_movies"] = 55
        return 200, json.dumps(g, separators=(",", ":"))

    def _mode_payload(self):
        d = {"mode": self.mode}
        if self.mode == "movie" and self.movies:
            m = self.movies[self.movie_id]
            d.update(id=m["id"], unique_id=m["unique_id"], name=m["name"])
        return d

    def _brightness_payload(self):
        return {"mode": self.brightness_mode, "value": self.brightness}

    def handle(self, method, path, headers, body):
        """Restituisce (status, corpo, tipo). Il percorso e' quello dopo /xled/v1/."""
        with self.lock:
            self.requests.append((method, path))
            if self.verbose:
                print("%s %s %s" % (time.strftime("%H:%M:%S"), method, path), file=sys.stderr)
            p = self.p
            data = None
            if body and path not in ("led/movie/full", "led/rt/frame"):   # corpi binari: non JSON
                try:
                    data = json.loads(body)
                except ValueError:
                    return 200, json.dumps({"code": 1104}), "application/json"

            def nf():
                return 404, p["notfound"], "text/plain"

            # ---- senza token
            if path == "gestalt":
                s, b = self._gestalt()
                return s, b, "application/json"
            if path == "fw/version":
                return (*self._ok({"version": p["fw"]}), "application/json")
            if path == "status":
                return (*self._ok({}), "application/json")
            if path == "login":
                if not isinstance(data, dict) or "challenge" not in data:
                    return (*self._err(1104), "application/json")
                self.logins += 1
                tok = self._new_token()
                resp = hashlib.sha1((data["challenge"] + tok).encode()).hexdigest()
                return (*self._ok({"authentication_token": tok, "authentication_token_expires_in": 14400,
                                   "challenge-response": resp}), "application/json")

            # ---- con token
            given = headers.get("X-Auth-Token") or headers.get("x-auth-token")
            valid = self.token is not None and given == self.token and time.monotonic() < self.token_expires
            if self.deny_next > 0 and given:
                self.deny_next -= 1
                return 401, "Invalid Token", "text/plain"
            if not valid:
                return 401, "Invalid Token", "text/plain"

            if path == "verify":
                key = "challenge_response" if self.verify_underscore_only else "challenge-response"
                if isinstance(data, dict) and key in data:
                    return (*self._ok({}), "application/json")
                return (*self._err(1104), "application/json")

            if path == "led/mode":
                if method == "GET":
                    return (*self._ok(self._mode_payload()), "application/json")
                mode = data.get("mode") if isinstance(data, dict) else None
                if mode not in ("off", "color", "demo", "effect", "movie", "playlist", "rt"):
                    return (*self._err(1105), "application/json")
                if mode == "effect":
                    eid = data.get("effect_id")
                    if eid is None or not p["effects"] or not (0 <= int(eid) < p["effects"]):
                        return (*self._err(1104), "application/json")
                    self.effect = int(eid)
                if mode in ("movie", "playlist") and not p["movies"] and mode == "playlist":
                    return (*self._err(1104), "application/json")
                self.mode = mode
                return (*self._ok({}), "application/json")

            if path == "led/out/brightness":
                if not p["brightness"]:
                    return nf()
                if method == "GET":
                    return (*self._ok(self._brightness_payload()), "application/json")
                if not isinstance(data, dict):
                    return (*self._err(1104), "application/json")
                if "mode" in data:
                    self.brightness_mode = data["mode"]
                if "value" in data:
                    if data.get("type", "A") == "R":
                        self.brightness = max(0, min(100, self.brightness + int(data["value"])))
                    else:
                        self.brightness = max(0, min(100, int(data["value"])))
                return (*self._ok({}), "application/json")

            if path == "summary":
                if not p["summary"]:
                    return nf()
                s = {"led_mode": self._mode_payload(), "timer": dict(self.timer),
                     "music": {"enabled": 0, "active": 0, "current_driverset": 1},
                     "filters": [{"filter": "hue", "config": {"value": 0, "mode": "disabled"}},
                                 {"filter": "saturation", "config": {"value": 0, "mode": "disabled"}},
                                 {"filter": "brightness", "config": {"value": self.brightness,
                                                                      "mode": self.brightness_mode}}] if p["brightness"] else [],
                     "layout": {"uuid": _uuid(2)}}
                if p["color"]:
                    s["color"] = dict(self.color)
                return (*self._ok(s), "application/json")

            if path == "led/color":
                if not p["color"]:
                    return nf()
                if method == "GET":
                    c = dict(self.color)
                    if p["led_profile"] != "RGBW":
                        c.pop("white", None)
                    return (*self._ok(c), "application/json")
                if isinstance(data, dict):
                    for k in ("red", "green", "blue", "white"):
                        if k in data:
                            self.color[k] = int(data[k])
                return (*self._ok({}), "application/json")

            if path == "led/reset":
                return (*self._ok({}), "application/json")

            if path == "led/movie/full":
                self.legacy_movie = bytes(body)
                return (*self._ok({"frames_number": 1}), "application/json")

            if path == "led/movie/config":
                if isinstance(data, dict):
                    self.legacy_config = dict(data)
                return (*self._ok({}), "application/json")

            if path == "led/effects":
                if not p["effects"]:
                    return nf()
                return (*self._ok({"effects_number": p["effects"],
                                   "unique_ids": [_uuid(200 + i) for i in range(p["effects"])]}), "application/json")

            if path == "led/effects/current":
                if not p["effects"]:
                    return nf()
                if method == "GET":
                    return (*self._ok({p["effects_current_key"]: self.effect, "unique_id": _uuid(200 + self.effect)}),
                            "application/json")
                if isinstance(data, dict) and "effect_id" in data and 0 <= int(data["effect_id"]) < p["effects"]:
                    self.effect = int(data["effect_id"])
                    return (*self._ok({}), "application/json")
                return (*self._err(1104), "application/json")

            if path == "movies":
                if not p["movies"]:
                    return nf()
                return (*self._ok({"movies": self.movies, "available_frames": 1000, "max_capacity": 2029,
                                   "max_movies": 55}), "application/json")

            if path == "movies/current":
                if not p["movies"]:
                    return nf()
                if method == "GET":
                    m = self.movies[self.movie_id]
                    return (*self._ok({"id": m["id"], "unique_id": m["unique_id"], "name": m["name"]}),
                            "application/json")
                if isinstance(data, dict) and 0 <= int(data.get("id", -1)) < len(self.movies):
                    self.movie_id = int(data["id"])
                    return (*self._ok({}), "application/json")
                return (*self._err(1104), "application/json")

            if path == "playlist/current":
                return 204, "", "text/plain"

            if path == "timer":
                if method == "GET":
                    return (*self._ok(dict(self.timer)), "application/json")
                if isinstance(data, dict):
                    for k in ("time_on", "time_off", "time_now"):
                        if k in data:
                            self.timer[k] = int(data[k])
                return (*self._ok({}), "application/json")

            return nf()


# --------------------------------------------------------------------------- server
def _make_handler(state):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):  # silenzioso: -v stampa da TwinklyState
            pass

        def _serve(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            if state.drop_next > 0:
                state.drop_next -= 1
                self.close_connection = True
                self.connection.close()
                return
            if state.delay_s:
                time.sleep(state.delay_s)
            if not self.path.startswith(BASE):
                status, payload, ctype = 404, state.p["notfound"], "text/plain"
            else:
                status, payload, ctype = state.handle(self.command, self.path[len(BASE):], dict(self.headers), body)
            raw = payload.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(raw)
            self.close_connection = True

        do_GET = do_POST = do_PUT = do_DELETE = _serve

    return Handler


class Sim:
    """Un Twinkly simulato in ascolto su una porta (0 = scelta dal sistema)."""

    def __init__(self, profile="ab-2.11.0-rgbw-500", host="127.0.0.1", port=0, verbose=False):
        self.state = TwinklyState(profile, verbose)
        self.server = ThreadingHTTPServer((host, port), _make_handler(self.state))
        self.server.daemon_threads = True
        self.host, self.port = self.server.server_address[:2]
        self.thread = None

    def start(self):
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    def restart(self):
        """Dopo stop(): ricrea il server sulla stessa porta, conservando lo stato."""
        self.server = ThreadingHTTPServer((self.host, self.port), _make_handler(self.state))
        self.server.daemon_threads = True
        return self.start()


def discovery_loop(state, port=5555, stop=None):
    """Risponde a '\\x01discover' come un Twinkly: IP in ordine inverso + 'OK' + nome + NUL."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("", port))
    sock.settimeout(0.5)
    while not (stop and stop.is_set()):
        try:
            data, addr = sock.recvfrom(64)
        except socket.timeout:
            continue
        if data == b"\x01discover":
            ip = socket.gethostbyname(socket.gethostname())
            packed = bytes(reversed(socket.inet_aton(ip)))
            sock.sendto(packed + b"OK" + b"Twinkly_SIM001" + b"\x00", addr)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Simulatore Twinkly (HTTP + discovery UDP)")
    ap.add_argument("--profile", default="ab-2.11.0-rgbw-500")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--discovery", action="store_true", help="rispondi anche alla discovery UDP sulla 5555")
    ap.add_argument("--list", action="store_true", help="elenca i profili")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)

    if args.list:
        for name, p in PROFILES.items():
            print("%-22s %s" % (name, p["label"]))
        return 0

    sim = Sim(args.profile, args.host, args.port, args.verbose).start()
    print("Twinkly simulato '%s' su http://%s:%d%s  (Ctrl+C per fermare)" % (args.profile, args.host, sim.port, BASE))
    print("Nel driver: IP Address = IP di questo PC, Port = %d" % sim.port)
    stop = threading.Event()
    if args.discovery:
        threading.Thread(target=discovery_loop, args=(sim.state, 5555, stop), daemon=True).start()
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        stop.set()
        sim.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
