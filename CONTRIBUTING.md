# Contribuire a Control4-Twinkly

Grazie dell'interesse. Il progetto è open source (MIT): un driver Control4 per le luci Twinkly, in locale,
senza cloud e senza driver cifrati.

## Prima di iniziare

1. Leggi [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): moduli, API Twinkly usate, comportamenti voluti, cosa non è verificato.
2. Apri una issue prima di una modifica grande o di una nuova feature, per concordarla. Per un bug usa il modello *Bug report*.
3. Lingua: **italiano tecnico** per i commenti nel codice; documenti in italiano o inglese; **inglese** per tutto ciò che Control4 vede
   (proprietà, comandi, azioni, eventi), per i messaggi di log, il codice e gli identificatori.

## Regole clean-room (obbligatorie)

`drivers-common-public` (Snap One), la libreria *Light V2 Extras Interface*, i driver cifrati e il driver
commerciale di terzi per Twinkly sono proprietari: il loro codice non si può ridistribuire con licenza MIT.

- **Non** copiare, incollare né "riscrivere a somiglianza" codice di quei materiali.
- **Non** decifrare, aprire o analizzare Lua cifrato.
- Sono ammessi solo materiali pubblici: documentazione DriverWorks / proxy Control4, `xled` e `xled-docs`
  (MIT, con attribuzione in [NOTICE.md](NOTICE.md)) e le tue osservazioni su un dispositivo.
- Non inventare nomi di API Control4 né endpoint Twinkly: controllane l'esistenza nella documentazione o
  con una lettura su un dispositivo reale, e scrivi in `docs/ARCHITECTURE.md` come l'hai verificato.

## Sviluppo

- Test: `./tools/run_tests.ps1` (sintassi, lint dei moduli puri, test Lua e test d'integrazione Python con il
  simulatore; opzioni `-Filter`, `-Quiet`, `-NoIntegration`). Serve **LuaJIT** (Lua 5.1, come DriverWorks);
  su Windows `winget install --id DEVCOM.LuaJIT -e`. Python 3 per l'integrazione. Deve essere verde prima di
  ogni PR.
- Build: `./tools/build.ps1` (Windows PowerShell 5.1) → `releases/control4_twinkly.c4z`, ignorato da git. Il
  `<version>` (`YYMMDDNNN`) si incrementa a ogni build; `-NoBump` per non incrementarla.
- Prova senza un Twinkly: `python tools/sim/twinkly_sim.py --port 8080 -v` e nel driver `IP Address` = IP del
  PC, `Port` = 8080. `--list` elenca i profili (dispositivo reale, Gen I, famiglie D/F/G).

### Lua
- `driver.lua` è solo entrypoint; la logica sta in `lib/` e `twinkly/`.
- Moduli **puri** (`lib/util`, `lib/json`, `lib/queue`, `twinkly/protocol`, `color`, `ramp`, `gallery`, `extras`, `discovery`): Lua 5.1 puro, nessun `C4`, niente
  `//`, `goto`, operatori bit a bit, `table.unpack`; lo verifica il lint di `run_tests.ps1`.
- Ogni callback chiamata da Director passa da `safe()`; niente `sleep`, solo `lib/timer`.
- Il token Twinkly **non si logga mai** (`lib/log` lo oscura, ma non costruire messaggi che lo contengano).
- Ogni modulo ha un test; un bug corretto si accompagna a un test che lo riproduce.
- Le capacità del dispositivo si **sondano**, non si deducono dalla lettera della famiglia firmware.

### `driver.xml`
- Proprietà in inglese, Title Case; azioni e comandi in `UPPER_SNAKE_CASE`. `tests/test_driver_xml.lua`
  controlla coerenza di versione, proprietà e handler delle azioni.

## Pull request

Una PR = un obiettivo. Indica cosa hai provato e su quale hardware (modello Twinkly, firmware, Control4 OS,
Composer Pro). La CI lancia `tools/run_tests.ps1` su ogni push e PR. Aggiorna `CHANGELOG.md` e la
documentazione toccata.
