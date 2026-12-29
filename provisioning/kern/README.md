# Kern

Eigener Dienst (Node 24, TypeScript ohne Übersetzungsschritt) für Agenten, Schreib-Werkzeuge mit Bestätigungs-Karte und Zeitpläne. Er läuft als Dienst `kern` im Verbund neben n8n (`provisioning/lib/install_kern.sh`). Was er übernimmt, steht in `compose.yml`: `KERN_AGENTS` und `KERN_CRONS` nennen die Agenten und Zeitpläne der umgezogenen Pakete (Manifest `"runtime": "kern"`). `KERN_INGRESS` ist `on`: Der Dienst holt die Telegram-Nachrichten selbst ab und verteilt sie.

## Aufbau

| Ort | Inhalt |
|---|---|
| `src/types.ts` | Typen und Definitions-Helfer; das Einzige, was ein Paket von hier einbindet |
| `src/main.ts` | Zusammenbau (`assemble`), Start und Stopp |
| `src/ingress/`, `src/media/` | Eingang: Abruf bei Telegram, Schlange (`agent.tg_updates`), feste Wege für Nachrichten und Knöpfe, Menüs, Sprachnachrichten, Verteiler und Antwort. Nur mit `KERN_INGRESS=on`; `OWNER_CHAT_ID` darf dann leer sein, bis der Owner mit `/start <Code>` gekoppelt ist. Fehlt ein Agent, den ein installiertes Paket anbietet, holt der Dienst nichts ab und nennt ihn in `GET /health` (`ingress.agents_missing`) |
| `src/config.ts` | alle Einstellungen aus der Umgebung |
| `package-lock.json`, `THIRD_PARTY_LICENSES` | feste Fassungen der npm-Pakete und ihre Lizenztexte, siehe „npm-Pakete“ |
| `test/` | Tests, dazu Muster-Pakete und Muster-Fälle unter `test/fixtures/` |
| `packages/<pkg>/kern/{agents,tools,crons,services}` | was ein Paket beiträgt; der Dateiname ist der Schlüssel, `lib/` wird nicht geladen |
| `packages/core/kern/lib/` | gemeinsame Hilfsdateien; die einzigen, die auch ein anderes Paket einbinden darf |
| `packages/core/db/agent.runs_init.sql` | Zustand und Protokoll der Läufe |

Regeln, die Tests durchsetzen: Geschrieben wird nur über `fn_*`, die Identität kommt nie vom Modell, Karten-Texte stehen im Textkatalog, jedes Schreib-Werkzeug, jeder Agent und jeder Zeitplan steht im Manifest (`test/coverage.test.ts`). Der Stand eines wartenden Laufs liegt nur in der Datenbank (`test/restart.test.ts`).

## Neues Werkzeug

Vorbild: `packages/career/kern/` (Lesen, Schreiben, Zeitplan) und `test/fixtures/packages/demo/kern/` (Verteiler, Fach-Agent, alle Karten-Stufen).

1. `packages/<pkg>/kern/tools/<name>.ts` mit genau einem `export default`. Beim ersten Mal dazu `packages/<pkg>/kern/package.json` wie in `career`.
2. Form wählen: `defineReadTool` liest; `defineWriteTool` schreibt nach einer Karte; `defineActionTool` schreibt sofort und nennt in `noCard` den Grund; `defineSendTool` sendet nach einer Karte und speichert nichts; `defineSendNowTool` sendet sofort, nennt in `noCard` den Grund und gibt das Ergebnis des Sendens ans Modell. Liefert `card()` bei `defineWriteTool` `null`, wird ohne Karte geschrieben: nur, wenn es für den Nutzer nichts zu bestätigen gibt. Muss vorher eine Frage mit Knöpfen hinaus, liefert `params` `instead(run)`: `run` sendet, die Karte entfällt, gespeichert wird nichts.
3. `write.fn` nennt die `fn_*`, `write.role` die Rolle, unter der sie läuft (im Zweifel `host`). Gerechnet wird nur dort. `params` baut die Werte einmal; Probelauf, Karte und Schreibvorgang benutzen dasselbe Objekt. Was nur auf der Karte stehen soll, kommt mit `withCard` dazu und wird nie gespeichert. Liest das Werkzeug Auszug, Export oder Dokument, bekommt es `confidential: true`: Im Lauf-Protokoll stehen dann nur `ok` und `code`.
4. Titel und Zeilen der Karte sind Schlüssel aus `packages/<pkg>/locales/`. Die Stufe steht in der `approval_matrix` des Manifests.
5. In `tools` des Agenten eintragen (`use: '<pkg>:<name>'`) und einen Test schreiben, Vorbild `test/career.test.ts`. Solange das Paket noch in n8n läuft, braucht jede neue Datei eine Zeile in `test/fixtures/source_state.json` (Kopf von `test/source_drift.test.ts`).

Ein Fehler in einer Definition schaltet nur dieses Teil ab; `GET /health` zählt ihn unter `problems`, das Protokoll nennt ihn als `definition_problem`, und der Owner bekommt beim Start eine Meldung.

## npm-Pakete

`package.json` nennt genaue Fassungen, installiert wird nur mit `npm ci --ignore-scripts`. Zur Laufzeit ist kein Paket erlaubt, das es je Plattform anders gibt. Nach jeder Änderung an der Sperrdatei die Lizenz-Hinweise neu erzeugen, `test/supply_chain.test.ts` prüft beides:

```powershell
docker run --rm -v "${PWD}/provisioning/kern:/kern" -w /tmp node:24-bookworm-slim sh -c 'cp /kern/package*.json . && npm ci --ignore-scripts --omit=dev && node /kern/licenses.mjs . /kern/THIRD_PARTY_LICENSES'
```

## Testen

Node ist auf dem Rechner nicht nötig, alles läuft in einem Wegwerf-Container neben der Test-Datenbank:

```powershell
$env:DBTEST_CONTAINER = '<name>'
.\provisioning\kern\test.ps1                 # Typprüfung und alle Tests
.\provisioning\kern\test.ps1 -Check          # nur Typprüfung
.\provisioning\kern\test.ps1 -Only cases     # nur passende Test-Dateien
.\provisioning\kern\test.ps1 -Part 1/4       # Typprüfung und ein Viertel der Test-Dateien
```

- `test/helpers.ts`: `freshDb()` klont die Test-Datenbank, `household()` legt den erfundenen Haushalt an, `mocks()` startet die Attrappen für Claude und Telegram, `kern()` startet den Dienst.
- `test/tool_bench.ts`: `toolBench('<pkg>', '<agent>')` führt ein Werkzeug bis zur Karte und nach dem Ja aus. `sameCard`, `sameRefusal` und `sameAgent` vergleichen Karte, Ablehnung und Agent mit dem gebauten n8n-Ablauf, bei einem umgezogenen Paket mit den aufgezeichneten Werten seines letzten (`{ shipped: '<name>' }`, `test/fixtures/shipped/`). Ohne Werkbank liefert `coreValues('<name>')` diese Werte für die Abläufe des Kerns; `group('<was>')` fasst viele Vergleiche zu einem Sollwert zusammen, `end()` schließt ihn ab.
- `test/cron_bench.ts`: `cronBench({ db, admin }, mocks)` führt mit `run('<pkg>.<Datei>')` einen fälligen Zeitplan aus; `shipped`, `runCode` und `shippedSend` rechnen die Nachricht mit den Knoten des gebauten Ablaufs, `evaluate` aus `tool_bench.ts` einen einzelnen Ausdruck.
- `test/case_runner.ts` spielt die Fall-Dateien aus `tests/agent/` für jeden Agenten, den der Kern schon lädt. Ein Fall ohne Szenario zählt nie als grün.
- `test/e2e_runner.ts` spielt die Schreib-Fälle (`*_e2e_cases*.json`): Ja auf jeder Karte (bei `adjust` zuerst „Anpassen“ mit dem Text des Falls), `verify_sql` gegen `expect`, danach muss die Datenbank wieder wie vorher sein. Fehlende Szenarien stehen in `test/fixtures/cases/e2e_scenarios.json`. Ein Fall kann mit `outcome` auch Nein oder Ablauf der Karte spielen; `result` nennt das Ergebnis je Aufruf, `sent` alle Nachrichten im Wortlaut (Pflicht bei Paketen mit `runtime: kern`).
- `test/recorder.ts`: `startRecorder()` schreibt jede Anfrage ganz mit, vor dem Modell oder als Bild-Maler; `startJobBoards()` lenkt die drei Job-Börsen auf `tests/mock_jobs/server.js`.
- `test/twin_compare.ts` vergleicht zwei mitgeschriebene Durchgänge (n8n und Kern). Erlaubte Unterschiede stehen dort einzeln mit Grund. `test/twin_report.ts` liest die Dateien eines Laufs und druckt das Ergebnis.
- `test/twin_coverage.test.ts` berichtet je Paket, welche Werkzeuge, Karten-Ausgänge, Zeitpläne und Knöpfe kein Fall prüft; rot wird es erst bei `"runtime": "kern"` im Manifest.
