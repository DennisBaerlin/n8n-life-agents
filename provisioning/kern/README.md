# provisioning/kern – Durchstich „Laufzeit ohne n8n“

Prototyp, nicht ausgeliefert und nicht im Verbund. Er belegt an genau einem Pfad, dass Nachricht → Router → Spezialist → Werkzeug → Bestätigungs-Karte → `fn_*` → Antwort ohne n8n läuft, gegen dieselbe Test-Datenbank und dieselben Attrappen wie die n8n-Suiten.

## Pfad

`handleUpdate(update)` in `src/kern.mjs`:

1. Nachricht im Privatchat → `agent.fn_resolve_sender` (unbekannt: kein Modell-Aufruf, keine Antwort).
2. Router-Schleife: ein Werkzeug `Call_agent_<name>_` je Agent; der Spezialist bekommt die Nutzer-Nachricht wörtlich.
3. Spezialist `career_advisor` mit `tool_record_job_match` (`src/tools/career/record_job_match.mjs`).
4. `src/write_tool.mjs`: Karte öffnen und senden (`src/hitl.mjs`), auf den Tipp warten, `career.fn_record_job_match` aufrufen.
5. Knopf-Tipp `hitl:<token>:<wahl>` → `agent.fn_tap_hitl_card` entscheidet, der Kern weckt nur die wartende Schleife.
6. Antwort des Spezialisten geht wörtlich an den Nutzer.

Die Datenbank bleibt das Gesetz: Token, Empfänger, Ablauf, erster Tipp und die Wahl liegen in `agent.hitl_cards`; der Kern schreibt nur nach `agent.fn_close_hitl_card` mit Ausgang `approved`.

## Test

```powershell
$env:DBTEST_CONTAINER='<name>'; $env:DBTEST_PG_PORT='<port>'; .\scripts\bootstrap_test_db.ps1; .\provisioning\kern\test.ps1
```

`test.ps1` startet einen Wegwerf-Container `node:24-alpine` im Netz der Test-Datenbank. Der Test startet `tests/mock_llm/server.js` und `tests/mock_telegram/server.js` unverändert und räumt seine Zeilen am Ende wieder ab.

## Nicht enthalten

Telegram abholen, Gesprächs-Gedächtnis, Eingangs-Bündelung, Befehle, Koppeln, andere Knopf-Präfixe, Bild-Karte, Vier-Augen-Stufen, Wiederhol- und Karte-offen-Sperre, Zeitpläne, Lauf-Protokoll als Tabelle, Modell aus `core.config`, Instruktionen aus `agent.core_contexts`, Paket-Rollen (`<pkg>_rw`). Der Prototyp verbindet sich als Test-Superuser.
