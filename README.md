# Control4-Twinkly

![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Control4 OS](https://img.shields.io/badge/Control4%20OS-%E2%89%A5%203.3.0-informational)

**Open-source Control4 driver for Twinkly lights — local control over the LAN, no cloud**

**[Italiano](#italiano) · [English](#english)**

> Driver non ufficiale, non affiliato a Twinkly/LEDWORKS, Snap One o Control4. L'API locale di Twinkly **non è
> ufficiale** e può cambiare con i firmware. / Unofficial driver, not affiliated with Twinkly/LEDWORKS, Snap One
> or Control4. The Twinkly local API is **unofficial** and may change with firmware updates.

---

## Italiano

Driver DriverWorks (`control4_twinkly`) che espone un Twinkly come **luce Control4** (proxy `light_v2`), parlando
direttamente con il dispositivo sulla rete locale: nessun cloud, nessun account, Lua **non cifrato**. Un'istanza del
driver = un dispositivo. Provato su un Twinkly RGBW da 500 LED (firmware 2.11.0) con Control4 OS 3.4.3.

### Cosa offre

- **Accensione, spegnimento e luminosità** da Navigator, Programming, Scenes e **Advanced Lighting**. Alla riaccensione
  riprende ciò che l'albero stava facendo (movie, playlist, effetto, colore).
- **Colore pieno** (color wheel, firmware Twinkly ≥ 2.7.1). Un colore scelto a luce spenta non la accende: si applica alla
  prossima accensione. Annullare la finestra dei colori non cambia ciò che sta suonando.
- **Rampa di luminosità** emulata (*Ramp Emulation*): il Twinkly non ha rampe, quindi per i tempi ≥ 1 s il driver le esegue
  a passi. Comando di programmazione *RAMP_BRIGHTNESS* con durata in secondi.
- **Movies ed effetti**: la proprietà *Effect* elenca i movies salvati sul Twinkly (con il nome che hanno nell'app) e gli
  effetti di fabbrica (*Effect N*: l'API non ne dà i nomi). Si scelgono dalla proprietà, dalla scheda **Extras** del
  Navigator o dai comandi di programmazione.
- **Solo i tuoi movies**: *Next Movie*, *Previous Movie* e *Random Movie* scorrono soltanto i movies salvati. La proprietà
  **Movie On Turn On** fa partire a ogni accensione il movie successivo (o uno a caso), con una sola scrittura. Un comando On a
  luce già accesa ("accendi tutte le luci") non cambia nulla.
- **Extras del Navigator**: sezione *Mode* (Movie / Playlist / Color) e sezione *Effects* (elenco, Previous, Next, Refresh) e sezione *Connection* con il pulsante **Find Twinkly** (sempre presente, anche con l'albero offline).
  Nell'app Control4 si apre con la **pressione prolungata sull'icona della lampadina**.
- **Eventi** *Effect Changed*, *Device Online*, *Device Offline*; variabili `ONLINE`, `LED_MODE`, `NUMBER_OF_LEDS`,
  `FIRMWARE`, `CURRENT_EFFECT_NAME`, `CURRENT_EFFECT_ID`.
- **Ritrova il Twinkly se cambia indirizzo**: ricorda il MAC e, se l'albero non risponde più, lo cerca in rete (discovery UDP,
  poi scansione della /24, solo letture) e aggiorna **IP Address**. Azione *Find Twinkly* per farlo a richiesta o per
  riempire l'indirizzo la prima volta. Non serve una prenotazione DHCP. Se togli l'albero per mesi (fine feste) il driver tace da solo: dopo cinque ricerche a vuoto la ricerca si ferma e, dopo 2 ore senza risposta, smette anche di riconnettersi (nessun traffico sulla rete). I comandi alla luce (anche "Alexa, accendi tutte le luci", scene, routine) non lo svegliano: riparte solo con il pulsante **Find Twinkly** della scheda Extras (o l'azione), con Reconnect, Refresh Status, o cambiando IP Address.
- **Stato reale**: il polling (3–300 s) rispecchia ciò che fai con l'app Twinkly; online/offline con riconnessione
  automatica; protezione dal "ping-pong" del token con l'app Twinkly (stato *Contention*). Il token **non compare mai nei log**.
- **Capacità sondate**, non dedotte dal firmware: funziona anche con firmware non documentati.

### Requisiti

Control4 OS ≥ 3.3.0 (provato su 3.4.3) e Composer Pro; un Twinkly sulla stessa rete del controller (una VLAN diversa non si
trova da sola: serve l'IP a mano). Windows PowerShell solo se vuoi costruire il driver da te.

### Installazione

1. Scarica `control4_twinkly.c4z` dalla pagina [Releases](https://github.com/DidyMond/Control4-Twinkly/releases).
2. Copialo in `Documents\Control4\Drivers`, in Composer Pro aggiungi il driver *Twinkly* (compare tra le luci).
3. Imposta **IP Address** — oppure lascialo vuoto e lancia l'azione **Find Twinkly**. *Connection Status* deve diventare
   **Online**. Poi *Refresh Navigators*.

Consiglio: **disattiva il timer dell'app Twinkly** (la proprietà *Device Timer* ti avvisa se è attivo) e usa la
programmazione di Composer: una sola fonte di verità. Il comando di programmazione *Disable Device Timer* lo spegne per te.

### Proprietà

| Proprietà | A cosa serve |
|---|---|
| IP Address / Port | Indirizzo del Twinkly (porta 80 salvo prove con il simulatore) |
| Auto Find IP | Sì: se il Twinkly non risponde lo cerca in rete (subito, poi dopo 5, 15, 30, 60 min, poi si ferma) e aggiorna l'IP. Dopo 2 ore senza alcuna risposta il driver sospende anche la riconnessione automatica, finché non premi Find Twinkly (vedi sopra) |
| Poll Interval | Secondi tra due letture dello stato (3–300) |
| Ramp Emulation | Rampe emulate a passi per i tempi ≥ 1 s |
| Turn On Behavior | *Restore Last State* (riprende ciò che faceva) oppure *Apply Control4 On Color* |
| Color Fallback | Solo per firmware < 2.7.1 (non verificato su hardware) |
| Effect / Show Built-in Effects | Lista dei movies ed effetti; opzione per mostrare solo i movies |
| Movie On Turn On | *Keep Current*, *Next Saved Movie*, *Random Saved Movie* |
| Log Level / Log Mode | Diagnostica (il token è sempre oscurato) |

Proprietà di sola lettura: Connection Status, Device Name, Model, Firmware, Generation, LED Count, LED Profile, Device Timer,
Discovered Devices, Driver Version.

### Programming

Comandi: *Select Effect*, *Select Effect By ID*, *Next/Previous/Random Movie*, *Next/Previous Effect*, *Set Mode*
(Off/Color/Effect/Movie/Playlist/Demo), *RAMP_BRIGHTNESS*, *Refresh Effects*, *Disable Device Timer*.
Azioni (scheda Actions): *Refresh Status*, *Reconnect*, *Find Twinkly*, *Dump State To Log*, *Refresh Effects*, *Resend Extras*,
*Dump Extras To Log*, *Next Effect*, *Previous Effect*.

Esempio — a ogni accensione un movie diverso tra i tuoi preferiti: proprietà *Movie On Turn On* = *Next Saved Movie*, senza
programmare nulla.

### Limiti noti

- L'API locale di Twinkly non è documentata ufficialmente: nuovi firmware potrebbero richiedere aggiornamenti.
- Gli effetti di fabbrica non hanno nome nell'API (*Effect 1…N*).
- Con l'app Twinkly aperta il token del driver viene invalidato di continuo (*Contention*): chiudi l'app quando non serve.
- Annullare la finestra colori dopo aver trascinato il colore lascia l'albero in modalità Colore (la prima scelta è stata applicata).
- Le scene usano il supporto Advanced Lighting *ridotto*: luminosità e colore, senza scene a più elementi né flash.
- Nessuna temperatura di colore (CCT) né slider di saturazione. Il fallback colore per fw < 2.7.1 non è verificato su hardware.
- Scansione di rete solo per reti /24.

### Prova senza un Twinkly

`python tools/sim/twinkly_sim.py --port 8080 -v` avvia un Twinkly simulato (profili: `--list`). Nel driver imposta
**IP Address** = IP del PC e **Port** = 8080.

### Sviluppo

`./tools/run_tests.ps1` (LuaJIT + Python 3) e `./tools/build.ps1` per costruire il `.c4z`. Architettura in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), regole in [CONTRIBUTING.md](CONTRIBUTING.md).

---

## English

DriverWorks driver (`control4_twinkly`) exposing a Twinkly as a **Control4 light** (`light_v2` proxy), talking directly to
the device on the local network: no cloud, no account, **unencrypted** Lua. One driver instance = one device. Tested on an
RGBW 500-LED Twinkly (firmware 2.11.0) with Control4 OS 3.4.3.

### Features

- **On, off and brightness** from Navigators, Programming, Scenes and **Advanced Lighting**. Turning on resumes what the
  tree was doing (movie, playlist, effect, colour).
- **Full colour** (colour wheel, Twinkly firmware ≥ 2.7.1). A colour chosen while the light is off does not turn it on: it is
  applied on the next turn on. Cancelling the colour page does not change what is playing.
- **Emulated brightness ramp** (*Ramp Emulation*): the Twinkly has no ramp, so transitions of 1 s or more are stepped by the
  driver. Programming command *RAMP_BRIGHTNESS* with a duration in seconds.
- **Movies and effects**: the *Effect* property lists the movies saved on the Twinkly (with the names they have in the app)
  and the built-in effects (*Effect N*: the API gives no names). Pick one from the property, from the Navigator **Extras**
  tab or with programming commands.
- **Your movies only**: *Next Movie*, *Previous Movie* and *Random Movie* cycle only the saved movies. The **Movie On Turn
  On** property plays the next (or a random) saved movie at every turn on, with a single write. An On command while the
  light is already on ("turn on all the lights") changes nothing.
- **Navigator Extras**: a *Mode* section (Movie / Playlist / Color) and an *Effects* section (list, Previous, Next,
  Refresh), plus a *Connection* section with a **Find Twinkly** button (always there, even with the tree offline). In the Control4 app, **long-press the light bulb icon** to open it.
- **Events** *Effect Changed*, *Device Online*, *Device Offline*; variables `ONLINE`, `LED_MODE`, `NUMBER_OF_LEDS`,
  `FIRMWARE`, `CURRENT_EFFECT_NAME`, `CURRENT_EFFECT_ID`.
- **Finds the Twinkly again if its address changes**: it remembers the MAC and, when the tree stops answering, looks for it
  on the network (UDP discovery, then a /24 scan, read-only) and updates **IP Address**. The *Find Twinkly* action does it on
  demand or fills in the address the first time. No DHCP reservation needed. If you put the tree away for months the driver goes quiet by itself: the search stops after five fruitless attempts and, after 2 hours without any answer, it stops reconnecting too (no network traffic at all). Light commands (even "Alexa, turn on all the lights", scenes, routines) do not wake it: it resumes only with the **Find Twinkly** button in the Extras tab (or the action), with Reconnect, Refresh Status, or when IP Address changes.
- **Real state**: polling (3–300 s) mirrors what you do with the Twinkly app; online/offline detection with automatic
  reconnection; protection against the token "ping-pong" with the Twinkly app (*Contention* status). The token is **never logged**.
- **Probed capabilities**, not inferred from the firmware: works with undocumented firmware.

### Requirements

Control4 OS ≥ 3.3.0 (tested on 3.4.3) and Composer Pro; a Twinkly on the controller's network (a different VLAN cannot be
found automatically: enter the IP by hand). Windows PowerShell only if you want to build the driver yourself.

### Install

1. Download `control4_twinkly.c4z` from the [Releases](https://github.com/DidyMond/Control4-Twinkly/releases) page.
2. Copy it to `Documents\Control4\Drivers` and add the *Twinkly* driver in Composer Pro (it shows up among the lights).
3. Set **IP Address** — or leave it empty and run the **Find Twinkly** action. *Connection Status* must turn **Online**. Then
   *Refresh Navigators*.

Tip: **disable the Twinkly app's timer** (the *Device Timer* property warns you when it is active) and use Composer
programming: a single source of truth. The *Disable Device Timer* programming command turns it off for you.

### Properties

| Property | Purpose |
|---|---|
| IP Address / Port | The Twinkly's address (port 80 unless testing with the simulator) |
| Auto Find IP | Yes: when the Twinkly stops answering it looks for it on the network (now, then after 5, 15, 30, 60 min, then it stops) and updates the IP. After 2 hours without any answer it also suspends the automatic reconnection until you press Find Twinkly (see above) |
| Poll Interval | Seconds between state reads (3–300) |
| Ramp Emulation | Stepped ramps for transitions of 1 s or more |
| Turn On Behavior | *Restore Last State* (resumes what it was doing) or *Apply Control4 On Color* |
| Color Fallback | Only for firmware < 2.7.1 (not verified on hardware) |
| Effect / Show Built-in Effects | Movie and effect list; option to list only the movies |
| Movie On Turn On | *Keep Current*, *Next Saved Movie*, *Random Saved Movie* |
| Log Level / Log Mode | Diagnostics (the token is always masked) |

Read-only: Connection Status, Device Name, Model, Firmware, Generation, LED Count, LED Profile, Device Timer, Discovered
Devices, Driver Version.

### Programming

Commands: *Select Effect*, *Select Effect By ID*, *Next/Previous/Random Movie*, *Next/Previous Effect*, *Set Mode*
(Off/Color/Effect/Movie/Playlist/Demo), *RAMP_BRIGHTNESS*, *Refresh Effects*, *Disable Device Timer*.
Actions (Actions tab): *Refresh Status*, *Reconnect*, *Find Twinkly*, *Dump State To Log*, *Refresh Effects*, *Resend Extras*,
*Dump Extras To Log*, *Next Effect*, *Previous Effect*.

Example — a different saved movie at every turn on: set *Movie On Turn On* = *Next Saved Movie*, no programming needed.

### Known limits

- The Twinkly local API is not officially documented: new firmware may need driver updates.
- Built-in effects have no name in the API (*Effect 1…N*).
- With the Twinkly app open the driver's token is invalidated continuously (*Contention*): close the app when not needed.
- Cancelling the colour page after dragging the colour leaves the tree in Colour mode (the first pick was applied).
- Scenes use the *reduced* Advanced Lighting support: brightness and colour, no multi-element scenes or flash.
- No colour temperature (CCT) and no saturation slider. The colour fallback for firmware < 2.7.1 is not verified on hardware.
- Network scanning works on /24 networks only.

### Try it without a Twinkly

`python tools/sim/twinkly_sim.py --port 8080 -v` starts a simulated Twinkly (profiles: `--list`). In the driver set
**IP Address** = your PC's IP and **Port** = 8080.

### Development

`./tools/run_tests.ps1` (LuaJIT + Python 3) and `./tools/build.ps1` to build the `.c4z`. Architecture in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), rules in [CONTRIBUTING.md](CONTRIBUTING.md).

---

## Credits / License

[MIT](LICENSE). Twinkly protocol knowledge from **xled** and **xled-docs** (MIT, Pavol Babinčák) — see
[NOTICE.md](NOTICE.md).
